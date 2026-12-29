/// 手机端宿主配套包（host kit）的三态探针端口（契约 06 §6.2.9 归口段、00 §0.4 三态取值）。
///
/// ## 这一层为什么是「纯端口」
///
/// 本文件**不引任何外部依赖**（无 package:dsh_client/、无 dart:io）——
/// 工具面（lib/router/tools/）不许直接触达 wire（00 §0.4.2 的分层纪律，
/// scripts/check_layering.py 会红）。真实读端点的实现放在
/// lib/worker/host_kit_probe_impl.dart，由装配层注入。
///
/// ## 三态的取值只来自两读端点
///
/// 契约 00 §0.4 的三态取值**只来自**这两个读端点：
///
/// 1. `pluginManager/listBundles`：判「装了没 / 启用了没 / 进了 Loader 没 /
///    宿主上是哪个版本」；
/// 2. `settings/describe` 里的配套包段（段名以 `dsh-partner-host-kit` 为前缀）：
///    读插件**自报**的 `pluginActive`、`reportTool` 与 `reportToolState`。
///
/// 两项都只认宿主自报事实，**不许本地推断**（不许凭 App 版本猜、不许凭配置文件猜、
/// 不许凭界面状态猜）。
///
/// ## 为什么不再读 agent preset
///
/// v1.1 起专有 Worker 模式整体下线：远程宿主会话与用户手开的会话同用宿主默认模式
/// （`docs/spec/10` §10.10.1 的 V1.1-W3 行、
/// `docs/decisions/2026-11-19-全会话平等与三态控制权协同.md` 裁定 1）。
/// 既然没有专属 preset，「这份 preset 文档里有没有报告工具行」就不再承载任何产物语义；
/// 判定改为读插件自报的健康段，也就是上面第 2 个端点。
///
/// ## 版本判据：只比下界，上界已整条废除
///
/// 契约 07 §7.10.1 版本行 / §7.10.2 / §7.10.5 与
/// `docs/decisions/2026-11-21-版本配套只写下界与接口代号诊断化.md` 裁定 1/5：
///
/// - 宿主自报的 `appCompat` **只写形如 `>=1.8.1` 的下界**，不再写上界；
/// - 运行期唯一判据是「App 的 `versionName` **不低于**宿主自报的下界」；
/// - 旧包形态 `>=1.8.1 <1.9.0` 照常接受，但 ` <` 之后整段丢弃并记
///   `ignoredUpperBound`（只作诊断，不参与判定）；
/// - 宿主没自报 `appCompat`、或值认不出来（空串 / 乱码 / 从没产出过的写法）——
///   **一律放行**，不许退回任何「按 App 版本猜区间」的兜底，也没有 major.minor 兜底
///   （那是 D157 的根因，已连同 `hostKitIncompatibleCode` 一起删除）；
/// - 包 `version` 与 App `versionName` **各自独立演进互不约束**。
///
/// ## 接口代号（hostApi）只是诊断
///
/// 契约 07 §7.10.2 能力门槛段与裁定 3：`hostApi` 只用来在界面上说清「宿主比手机新 /
/// 比手机旧」，**不参与放行判定**；读不到（缺失 / 非整数 / 非正数）当没有。
/// 格式真不兼容由 RPC 层硬失败（METHOD_NOT_ALLOWED / 字段缺失 / 形状不符）暴露。
///
/// ## state 的三值闭集与任务书里六个「判据名」的关系（重要裁定）
///
/// [HostKitState] 保持三值（notInstalled / installedNotActive / ready），wire 串沿用
/// 既有常量不变。任务书 §4.2 出现的 ready / missing / restartRequired / incompatible /
/// broken / unknown 六个词是**判据名**，彼此互斥地描述失败成因，**并非 state 的取值**：
/// 成因码一律落在 [HostKitSnapshot.failureCode]。
///
/// 这样定的依据有两条：一是下游派活门控与界面按 state 判分支的既有断言全部依赖三值
/// （07 §7.10.6 只认「未装 / 装了未生效 / 装好」）；二是把成因抬成 state 会让同一件事
/// 的成因与生效度耦合，六值里任意两个都可能同时成立。
library;

/// 宿主配套包的三态（契约 00 §0.4）。
///
/// **严格三值，不许加第四值**：第四态会让「没装 / 装了没生效 / 装好」三件事
/// 混成一类假稳定，界面与派活门控都会开始说谎。
enum HostKitState {
  /// 未装（宿主上根本没有这套配套包，或清单里标了未安装 / 未启用）。
  notInstalled('notInstalled', '未装'),

  /// 装了但没生效（装了、版本对得上，但没进 Loader / 版本不配套 /
  /// 设置段读不到 / 插件自报未激活 / 没自报报告工具 / 未自报或未挂上报告工具）。
  ///
  /// 「装了未生效」与「装好」必须分开：契约 07 §7.10.6 明确**不许把
  /// 「装了未生效」显示成「装好」**。
  installedNotActive('installedNotActive', '装了未生效'),

  /// 装好（装上了、进了 Loader、版本配套、插件自报已激活且自报了报告工具名并已挂上）。
  ready('ready', '装好');

  const HostKitState(this.wire, this.label);

  /// 对外序列化用的稳定串。
  final String wire;

  /// 人读标签（界面用）。
  final String label;
}

/// 三态探针的一次读数结果。
///
/// **判据都在 failureCode 里，state 只承载「有没有生效」这一层**：
/// 「装了但版本不配套」在三态里仍然是「没生效」（installedNotActive），
/// 真正的原因（版本不配套 / 需要重启 / 设置段缺失 / 插件没激活 /
/// 报告工具缺失 / 未上报或未挂上报告工具）在 failureCode。
class HostKitSnapshot {
  const HostKitSnapshot({
    required this.state,
    this.failureCode,
    this.requiredRange,
    this.foundVersion,
    this.reportTool,
    this.reportToolState,
    this.pluginActive,
    this.namespace,
    this.hostApi,
    this.ignoredUpperBound,
    this.probeUnavailable = false,
    this.message = '',
  });

  /// 三态。
  final HostKitState state;

  /// 稳定失败码，取值只可能是下面八种（或 null）：
  ///
  /// - `host_kit_missing`：清单里没有这套包，或标了未安装 / 未启用；
  /// - `host_kit_restart_required`：装了但没有任何一行进了 Loader；
  /// - `host_kit_incompatible:<required>:<found>`：App 版本低于宿主自报的下界；
  /// - `host_kit_broken:namespace_missing`：宿主没暴露配套包的设置段；
  /// - `host_kit_broken:plugin_inactive`：插件自报 `pluginActive` 非真；
  /// - `host_kit_broken:report_tool_absent`：插件没自报非空的 `reportTool`；
  /// - `host_kit_broken:report_tool_state_absent`：设置段里没有 `reportToolState`
  ///   （老套件没上报报告工具挂载状态）；
  /// - `host_kit_broken:report_tool_not_mounted`：插件自报 `reportToolState`
  ///   不是 `mounted`（如 `unavailable` / `unknown`）。
  ///
  /// 其中 `report_tool_absent` 与新增两码的区别：`report_tool_absent`
  /// 是插件连非空工具名 `reportTool` 都没自报；`report_tool_state_absent`
  /// 是有工具名但设置段缺失 `reportToolState`（老套件）；
  /// `report_tool_not_mounted` 是自报了 `reportToolState` 但值不是 `mounted`。
  ///
  /// **为 null 表示没发现问题**（配套包已装且生效）。
  final String? failureCode;

  /// 兼容判定用的**下界原文**（仅 host_kit_incompatible 时有值，形如 `>=1.8.1`）。
  ///
  /// 按契约 07 §7.10.5 条目 5 ①，码里的 required 与这里的值一致；
  /// 旧包形态 `>=1.8.1 <1.9.0` 只取 `>=1.8.1`，上界整段不进这个字段。
  final String? requiredRange;

  /// 实际读到的 App 版本（仅 host_kit_incompatible 时有值）。
  ///
  /// 判的是「App 不低于下界」，所以这里放的是 App 的 `versionName`，
  /// **不是** kit 的 npm 包版本（两者不同号，见文件头）。
  final String? foundVersion;

  /// 插件自报的报告工具名（宿主设置段里的 `reportTool`）。
  ///
  /// 值空间：非空字符串，或 null。null 表示这次没读到（快照非 ready 时没有这项）。
  /// ready 快照必须带非空值，报告链按它认事件（06 §6.2 的报告工具名一处归口）。
  /// 宿主允许用户用 config 覆盖该名，故这里回填宿主的真值，不写死常量。
  final String? reportTool;

  /// 插件自报的报告工具挂载状态（宿主设置段里的 `reportToolState`）。
  ///
  /// 值空间：`mounted` / `unavailable` / `unknown`，或 `null`（老套件没这个键）。
  /// 与 [reportTool] 的分工：[reportTool] 是「工具叫什么名字」，
  /// [reportToolState] 是「工具到底挂上没有」。
  final String? reportToolState;

  /// 插件自报的「已激活」（宿主设置段里的 `pluginActive`）。
  ///
  /// 值空间：true / false / null。null 表示这次没读到；ready 快照恒为 true。
  /// 该键是宿主插件自报的权威信号（assets/host_kit/lib/control_settings.mjs
  /// 的 health()），比「Loader 里有行」更贴近运行时事实。
  final bool? pluginActive;

  /// 这次命中的设置段名；没命中段时为尝试过的精确段名。
  ///
  /// 段名由宿主按「包名 + fiber」反查挂载行生成，可能带后缀，
  /// 所以这里记实际命中的名字，排查时按它去宿主侧对数。
  final String? namespace;

  /// 宿主自报的接口代号（宿主设置段里的 `hostApi`）。
  ///
  /// **只作诊断，不参与放行判定**（契约 07 §7.10.2）。值空间：正整数，或 null。
  /// null 表示宿主没自报 / 自报的不是正整数——按裁定 4「认不出来的东西当没有」，
  /// 这时既不拒绝派活，也不猜成 1。
  final int? hostApi;

  /// 宿主自报的 `appCompat` 是否带着已被废除的上界。
  ///
  /// true 表示读到的是旧包形态（`>=1.8.1 <1.9.0`），` <` 之后整段已被丢弃，
  /// **只影响诊断展示，不影响放行判断**（契约 07 §7.10.1 / §7.10.5 条目 5 ③）。
  /// null 表示没有可解析的 appCompat（本来就没什么被丢弃）。
  final bool? ignoredUpperBound;

  /// 探针本身不可用（读端点缺失等）。**如实标，不许当成「没装」**。
  final bool probeUnavailable;

  /// 人读的原因（不含正文）。
  final String message;

  /// 只放非空键的 JSON 视图。
  Map<String, Object?> toJson() => <String, Object?>{
        'state': state.wire,
        if (failureCode != null) 'failureCode': failureCode,
        if (requiredRange != null) 'requiredRange': requiredRange,
        if (foundVersion != null) 'foundVersion': foundVersion,
        if (reportTool != null) 'reportTool': reportTool,
        if (reportToolState != null) 'reportToolState': reportToolState,
        if (pluginActive != null) 'pluginActive': pluginActive,
        if (namespace != null) 'namespace': namespace,
        if (hostApi != null) 'hostApi': hostApi,
        if (ignoredUpperBound != null) 'ignoredUpperBound': ignoredUpperBound,
        if (probeUnavailable) 'probeUnavailable': true,
        if (message.isNotEmpty) 'message': message,
      };
}

/// 三态探针端口。
abstract class HostKitProbePort {
  /// 读一次宿主配套包状态。
  ///
  /// **无参**：判定只取决于宿主自报事实，与「哪个模式 / 哪份 preset」无关
  /// （专有 Worker 模式已下线，每次读的都是同一套三态判据，
  /// 见文件头注释与 docs/spec/10 §10.10.1）。
  ///
  /// ## 返回 null 的语义（**很要紧**）
  ///
  /// **返回 null 表示链路类失败**（RPC 抛错 / 超时 / 解析不出），
  /// **不是「未装」**。调用方**不得据此判「未装」**：宿主不可达照常建账、
  /// 照常落既有失败码（契约 00 §0.5 I9：不可达照常建账，不许伪装）。
  /// 本层遇链路类失败一律返回 null，把处置交回既有的 unreachable 路径。
  Future<HostKitSnapshot?> read();
}

/// 宿主配套包的包名（宿主 plugin manager 里的 bundle 名，也是设置段名的前缀）。
const String kHostKitBundleName = 'dsh-partner-host-kit';

/// App 侧版本号真源（构建期用 --dart-define=DSH_APP_VERSION=... 覆盖）。
///
/// **与 pubspec 的 versionName 同号**（App 自己的版本），
/// **与 kit 的 npm semver 不同号**（那是宿主上装的那套配套包的版本）。
/// 两者**互不约束**（契约 07 §7.10.1 版本行）：版本判定只看 App 版本是否不低于
/// 宿主自报的下界，不再拿 kit 的 major.minor 与 App 比。
const String kHostKitAppVersion = String.fromEnvironment(
  'DSH_APP_VERSION',
  defaultValue: '1.8.1',
);

/// 本机识别的宿主接口代号（与 `scripts/pack_host_kit.py::HOST_API` 同源）。
///
/// **只用于把「宿主比手机新 / 旧」说成人话**，不参与任何放行判定
/// （契约 07 §7.10.2、裁定 3）。宿主真不兼容由 RPC 层硬失败暴露。
const int kHostKitHostApi = 1;

/// 宿主自报 `appCompat` 的解析结果：下界三元组 + 是否丢弃了上界。
///
/// 只承载「下界」是裁定 1 的直接结果：上界已整条废除，运行时只判 App 不低于下界。
class HostKitAppCompat {
  const HostKitAppCompat({
    required this.lowerLiteral,
    required this.lower,
    required this.ignoredUpperBound,
  });

  /// 下界原文（trim 后，形如 `>=1.8.1`），失败码里的 required 用它。
  final String lowerLiteral;

  /// 下界三段数字。
  final List<int> lower;

  /// 原文里是否带着被丢弃的上界（旧包形态 `>=1.8.1 <1.9.0` 为 true）。
  final bool ignoredUpperBound;
}

/// 解析宿主自报的 `appCompat` 下界；形状认不出来返回 null。
///
/// ## 只认这一种前缀
///
/// 宿主自报的这个值不是用户随手写的表达式，而是打包期由
/// `scripts/pack_host_kit.py::app_compat_range` 从 `pubspec.yaml` 的 `versionName`
/// 算出的唯一产出，形状恒为 `>=X.Y.Z`（旧包可能带 ` <A.B.C`）。
/// 既然只有一个生产者，这里就只认 `>=X.Y.Z` 开头：
///
/// - 尾部为空 → 正常下界，`ignoredUpperBound=false`；
/// - 尾部恰好是 `<A.B.C` → 旧包形态，整段丢弃，`ignoredUpperBound=true`；
/// - 其余（`^1.8.1` / `~=1.8.1` / 单版本号 / `||` 多段 / 空串 / 乱码）→ 返回 null，
///   调用方据此**放行**（裁定 4：认不出来的东西当没有）。
///
/// 猜错方向会把真不配套放行，但把「认不出来」一律当不兼容会让一台完全健康的宿主
/// 被永久拦死——契约 07 §7.10.2 明确后者更不可接受，所以选择放行并记缺省。
HostKitAppCompat? parseHostKitAppCompat(String? raw) {
  if (raw == null) return null;
  final String text = raw.trim();
  if (text.isEmpty) return null;
  final RegExpMatch? m =
      RegExp(r'^>=\s*(\d+)\.(\d+)\.(\d+)(.*)$').firstMatch(text);
  if (m == null) return null;
  final List<int> lower = <int>[
    int.parse(m.group(1)!),
    int.parse(m.group(2)!),
    int.parse(m.group(3)!),
  ];
  final String lowerLiteral =
      '>=${m.group(1)}.${m.group(2)}.${m.group(3)}';
  final String tail = m.group(4)!.trim();
  bool ignoredUpperBound = false;
  if (tail.isNotEmpty) {
    if (RegExp(r'^<\s*\d+\.\d+\.\d+$').hasMatch(tail)) {
      ignoredUpperBound = true;
    } else {
      return null;
    }
  }
  return HostKitAppCompat(
    lowerLiteral: lowerLiteral,
    lower: lower,
    ignoredUpperBound: ignoredUpperBound,
  );
}

/// 宿主自报的 `appCompat` 是否带本判据能用的下界（V1.1-W9 起只认下界）。
bool isHostKitAppCompatRange(String? appCompat) =>
    parseHostKitAppCompat(appCompat) != null;

/// 以宿主自报的下界判 App 版本是否配套（契约 07 §7.10.1 / §7.10.5 条目 5）。
///
/// ## 判定口径（单边）
///
/// 唯一判据是「App 的 `versionName` **不低于**宿主自报的下界」，**与 kit 的 npm 包
/// `version` 无关**（两者不同号）。上界已整条废除：旧包 `>=1.8.1 <1.9.0` 里
/// `<1.9.0` 整段丢弃，App 1.9.0 **照常放行**（D157 的根因正是拿 kit 的 major.minor
/// 与 App 比，也正是不许再有的兜底）。
///
/// ## 返回码形状
///
/// - 放行：null。包括 `appCompat` 为 null / 空串 / 乱码（认不出来当没有，裁定 4），
///   以及 App 版本本身解析不出（判不出低于下界，就不许拦）。
/// - 不配套：`host_kit_incompatible:<required>:<found>`，其中
///   `required` 是**下界原文**（如 `>=1.9.0`），`found` 是 **App 的 `versionName`**
///   （trim 后原文）。只在 App 低于下界时产生。
String? hostKitAppCompatCode({
  required String appVersion,
  required String? appCompat,
}) {
  final HostKitAppCompat? parsed = parseHostKitAppCompat(appCompat);
  if (parsed == null) return null;
  final String found = appVersion.trim();
  final List<int>? app = _parseTriplet(found);
  // App 版本自己都解析不出 → 判不出「低于下界」，按裁定 4 当没有，放行。
  if (app == null) return null;
  if (_compareSemver(app, parsed.lower) >= 0) return null;
  return 'host_kit_incompatible:${parsed.lowerLiteral}:$found';
}

/// 把宿主自报的接口代号翻译成一句人话（**只作展示，不参与拦截**）。
///
/// 契约 07 §7.10.2：`hostApi` 只用来诊断「宿主比手机新 / 旧」。读不到
/// （null / 0 / 负数）返回 null——当没有，不猜成 1（裁定 3、裁定 4）。
String? hostKitApiDiagnostic({required int? hostApi}) {
  if (hostApi == null || hostApi <= 0) return null;
  if (hostApi == kHostKitHostApi) {
    return '宿主接口代号 $hostApi，与本机识别一致';
  }
  final String relation = hostApi > kHostKitHostApi ? '宿主比本机新' : '宿主比本机旧';
  return '宿主接口代号 $hostApi，本机识别 $kHostKitHostApi（$relation）';
}

/// 解析 x.y.z 三段数字版本；不可解析返回 null。
List<int>? _parseTriplet(String value) {
  final RegExpMatch? m =
      RegExp(r'^(\d+)\.(\d+)\.(\d+)$').firstMatch(value);
  if (m == null) return null;
  return <int>[
    int.parse(m.group(1)!),
    int.parse(m.group(2)!),
    int.parse(m.group(3)!),
  ];
}

/// 三段版本按 major → minor → patch 逐段比：a<b 返 -1、相等返 0、a>b 返 1。
int _compareSemver(List<int> a, List<int> b) {
  for (int i = 0; i < 3; i++) {
    if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
  }
  return 0;
}
