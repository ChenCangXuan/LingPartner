/// 宿主配套包三态探针的**真实实现**（契约 00 §0.4 三态取值、06 §6.2.9 归口段）。
///
/// ## 为什么实现放在 lib/worker/ 而不在 lib/router/tools/
///
/// 工具面（lib/router/tools/）不许 import package:dsh_client/（00 §0.4.2 分层纪律，
/// scripts/check_layering.py 会红），所以读端点的真实调用只能落在 Worker 侧，
/// 由装配层（lib/worker/assignment_assembly.dart）注入端口。
///
/// ## 三态的取值只来自两读端点
///
/// 1. `pluginManager/listBundles`：装了没 / 启用了没 / 进了 Loader 没 / 版本；
/// 2. `settings/describe` 的配套包段：插件自报的 `pluginActive`、`reportTool`
///    与 `reportToolState`。
///
/// **不许本地推断**（00 §0.4）。v1.1 起专有 Worker 模式下线、不再读 agent preset
/// （docs/spec/10 §10.10.1、docs/decisions/2026-11-19-全会话平等与三态控制权协同.md 裁定 1）。
library;

import 'package:dsh_client/dsh_client.dart';

import '../core/logging/app_logger.dart';
import '../router/tools/host_kit_probe.dart';
import 'report_tool.dart'
    show
        kProgressReportToolName,
        kProgressReportToolNames,
        legacyReportToOrchestratorToolName;

/// 判定用的 App 版本：注入优先、未注入回落编译期常量（D74）。
///
/// 单独抽成函数是为了让「注入优先于常量」这条判据能被单测直接钉住——
/// 它是产品代码走的那一行，不是测试另写一份等价逻辑。
String resolveAppVersion(String Function()? appVersion) =>
    appVersion?.call() ?? kHostKitAppVersion;

/// 真实 DSH 宿主上的配套包探针。
class DshHostKitProbe implements HostKitProbePort {
  const DshHostKitProbe(this.client, {this.appVersion, this.isCurrent});

  final DshClient client;

  /// App 版本的取值入口（D74）。
  ///
  /// 装配层传 `runtimeAppVersion`（启动期从 `PackageInfo` primed 进来的运行态
  /// 版本），未传时回落编译期常量 [kHostKitAppVersion]——常量只作兜底，
  /// 不再是判定真源：装的是哪版 App，判定就得用哪版，否则用户升级了 App
  /// 而编译期常量没跟上的那段窗口里，配套包会被判成永远不配套。
  final String Function()? appVersion;

  /// Optional owner witness for source-scoped reads. Check synchronously at every
  /// RPC boundary: a carried client may reconnect between two awaits. A failed
  /// witness stops subsequent reads; it cannot cancel a request already issued.
  final bool Function()? isCurrent;

  bool get _canRead => isCurrent?.call() ?? true;

  /// 读一次三态。
  ///
  /// ## 判定顺序（每一步的契约依据写在注释里）
  ///
  /// 1. listBundles 抛错 / 超时 → 链路类失败，返回 null（**不是「未装」**）。
  /// 2. 列表里没有配套包，或标了未安装 / 未启用 → 未装。
  /// 3. 装了但没有任何一行进 Loader（rows 为空或 entryId 为空）→ 装了未生效，
  ///    提示重启宿主。
  /// 4. 读设置段：段缺失 → 装了未生效（`namespace_missing`）。
  /// 5. 插件自报未激活 → 装了未生效（`plugin_inactive`）。
  /// 6. **版本配套**：只判「App 不低于宿主自报的下界」，低于才判不配套；
  ///    宿主没自报或形状不认识 → 放行并在 message 标注缺省（无任何兜底判据）
  ///    （**判据在 failureCode 里**）。
  /// 7. 没自报报告工具名 → 装了未生效（`report_tool_absent`）。
  /// 7a. 设置段里没有 `reportToolState` → 装了未生效（`report_tool_state_absent`）。
  /// 7b. `reportToolState` 不是 `mounted` → 装了未生效（`report_tool_not_mounted`）。
  /// 8. 全过 → 装好，并回填 reportTool / reportToolState / pluginActive / namespace。
  ///
  /// ## 版本判定为什么必须排在读设置段之后（V1.1-W6 / D157）
  ///
  /// 判 App 与宿主是否配套的**唯一权威依据**是宿主插件自报的 `appCompat` 下界，
  /// 而它只出现在 `settings/describe` 的配套包段里。旧顺序在读段之前就拿 kit 的
  /// npm 包 `version` 比 App `versionName` 的 major.minor——两者从 V1.1-W2 起
  /// 就不同号（包是 2.x、App 是 1.8.x），这条比较恒不相等，于是无论包本身
  /// 多配套都会全线误拒（D157 的真实现场）。读段之后判定，才拿得到真依据。
  ///
  /// V1.1-W9 起上界整条废除（契约 07 §7.10.1、裁定 1）：旧包的 `>=1.8.1 <1.9.0`
  /// 只取前段，` <` 之后丢弃并记 `ignoredUpperBound`；**没有 major.minor 兜底**。
  ///
  /// `pluginActive` 仍排在版本判定之前：「插件没激活」比「版本不配套」更有信息量，
  /// 也更能指导用户下一步该做什么（去宿主上看插件，而不是去换包）。
  @override
  Future<HostKitSnapshot?> read() async {
    if (!_canRead) return null;
    // ---- 第 1 步：读 bundle 列表（pluginManager/listBundles）----
    // 链路类失败（RPC 抛错 / 超时 / 解析不出）一律返回 null：
    // **null 不是「未装」**，调用方必须放行，让既有的 unreachable 路径处置
    // （00 §0.5 I9：不可达照常建账，不许伪装成别的失败）。
    final List<PluginBundle> bundles;
    try {
      bundles = await client.listBundles();
    } catch (error) {
      AppLogger.instance.w(
        '宿主配套包探针 listBundles 失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      );
      return null;
    }

    if (!_canRead) return null;

    // ---- 第 2 步：找配套包本身 ----
    PluginBundle? kit;
    for (final PluginBundle bundle in bundles) {
      if (bundle.name == kHostKitBundleName) {
        kit = bundle;
        break;
      }
    }
    // installed/enabled 为假同样是「没装上」，与「列表里没有」共用一条失败码：
    // 对用户而言这两种情形要做的动作一致（去宿主上装/启用配套包）。
    if (kit == null || !kit.installed || !kit.enabled) {
      return _reject(
        const HostKitSnapshot(
          state: HostKitState.notInstalled,
          failureCode: 'host_kit_missing',
          message: '宿主未安装配套包',
        ),
      );
    }

    // ---- 第 3 步：装上了但没进 Loader ----
    // rows 为空或任一行没有 entryId：包在位、插件没注册 ——
    // **重启 DSH 桌面版**才能让它进 Loader（07 §7.10.6 的「装了未生效」）。
    if (kit.rows.isEmpty ||
        kit.rows.any((PluginBundleRow row) => row.entryId == null)) {
      return _reject(
        const HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: 'host_kit_restart_required',
          message: '配套包已安装但未生效，请重启 DSH 桌面版',
        ),
      );
    }

    // ---- 第 4 步：读插件自报的健康段（settings/describe 的配套包段）----
    // 读段本身抛错属于链路类失败，返回 null 交回 unreachable 路径。
    final SettingsSection? section;
    try {
      section = await _sectionOf();
    } catch (error) {
      AppLogger.instance.w(
        '宿主配套包探针 settings/describe 失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      );
      return null;
    }
    if (!_canRead) return null;
    if (section == null) {
      // 段缺失说明插件没把 health 挂出来（未激活 / 未进 Loader）。
      // namespace 记的是尝试过的精确段名，便于按它去宿主侧对数。
      return _reject(
        const HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: 'host_kit_broken:namespace_missing',
          namespace: kHostKitBundleName,
          message: '宿主未暴露配套包的设置段（插件未激活）',
        ),
      );
    }
    // 诊断两键（只作展示，不参与任何放行判定，契约 07 §7.10.2）：
    // hostApi 读不到（缺失 / 非整数 / 非正数）当没有，不猜成 1（裁定 3、裁定 4）。
    final int? hostApi = _hostApiOf(section.value['hostApi']);
    if (section.value['pluginActive'] != true) {
      return _reject(
        HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: 'host_kit_broken:plugin_inactive',
          namespace: section.ns,
          hostApi: hostApi,
          message: '配套包插件未自报激活（pluginActive 非真）',
        ),
      );
    }

    // ---- 第 6 步：版本配套（只判下界；读不到一律放行）----
    // 单边判据：App 的 versionName 不低于宿主自报的下界就放行（契约 07 §7.10.1）。
    // **没有第二条路**：上界已废除、major.minor 兜底已删（D157 的根因）；
    // 宿主没自报可解析的 appCompat 时直接放行并标注缺省（裁定 4）。
    // **版本不配套不改变三态的判定来源**：state 仍是「装了未生效」，
    // 真正的原因（下界原文 + App 版本）在 failureCode / requiredRange / foundVersion。
    final String appVersionNow = resolveAppVersion(appVersion);
    final Object? rawCompat = section.value['appCompat'];
    final String? appCompat = rawCompat is String ? rawCompat : null;
    final HostKitAppCompat? compat = parseHostKitAppCompat(appCompat);
    final String? incompatible = hostKitAppCompatCode(
      appVersion: appVersionNow,
      appCompat: appCompat,
    );
    if (incompatible != null) {
      return _reject(
        HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: incompatible,
          // 下界原文（旧包只取 `>=1.8.1`，上界不进这个字段）；found 是 App 版本，
          // 不再是 kit 的 npm 包版本。
          requiredRange: compat?.lowerLiteral,
          foundVersion: appVersionNow.trim(),
          namespace: section.ns,
          hostApi: hostApi,
          ignoredUpperBound: compat?.ignoredUpperBound,
          message: 'App 版本低于宿主配套包要求的版本下界',
        ),
      );
    }

    final String? reportTool = _reportToolOf(section.value['reportTool']);
    if (reportTool == null) {
      return _reject(
        HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: 'host_kit_broken:report_tool_absent',
          namespace: section.ns,
          hostApi: hostApi,
          ignoredUpperBound: compat?.ignoredUpperBound,
          message: '配套包未自报报告工具名（reportTool 为空）',
        ),
      );
    }

    // ---- 第 7a 步：reportToolState 缺键 → 拦 ----
    final String? reportToolState =
        _reportToolStateOf(section.value['reportToolState']);
    if (reportToolState == null) {
      return _reject(
        HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: 'host_kit_broken:report_tool_state_absent',
          namespace: section.ns,
          hostApi: hostApi,
          ignoredUpperBound: compat?.ignoredUpperBound,
          message: '电脑端套件版本太旧，没上报报告工具挂载状态',
        ),
      );
    }

    // ---- 第 7b 步：reportToolState 不是 mounted → 拦 ----
    if (reportToolState != 'mounted') {
      return _reject(
        HostKitSnapshot(
          state: HostKitState.installedNotActive,
          failureCode: 'host_kit_broken:report_tool_not_mounted',
          namespace: section.ns,
          hostApi: hostApi,
          ignoredUpperBound: compat?.ignoredUpperBound,
          message: '电脑端报告工具没有挂上（插件装配失败）',
        ),
      );
    }

    // ---- 第 8 步：全过 ----
    // 读不到可解析的 appCompat 时如实标注缺省：这是「放行」的原因，不是隐去没判。
    return HostKitSnapshot(
      state: HostKitState.ready,
      reportTool: reportTool,
      reportToolState: reportToolState,
      pluginActive: true,
      namespace: section.ns,
      hostApi: hostApi,
      ignoredUpperBound: compat?.ignoredUpperBound,
      message: compat == null
          ? '配套包已装且生效（宿主未自报可解析的 appCompat，按缺省放行）'
          : '配套包已装且生效',
    );
  }

  static HostKitSnapshot _reject(HostKitSnapshot snap) {
    AppLogger.instance.w(
      '宿主配套包探针未就绪 code=${snap.failureCode ?? 'unknown'} '
      'state=${snap.state.wire} ns=${snap.namespace ?? '-'} '
      'required=${snap.requiredRange ?? '-'} found=${snap.foundVersion ?? '-'}',
      tag: LogTag.worker,
    );
    return snap;
  }

  /// 取配套包的设置段：精确段名优先，未命中按前缀回退取第一条。
  ///
  /// ## 值空间
  ///
  /// 命中则返回该段（`ns` / `value` / `revision` 均为宿主原值）；两条路径都未命中返回 null。
  /// 抛错不吞，由 [read] 统一转成链路类失败。
  ///
  /// ## 为什么必须留前缀回退
  ///
  /// 宿主侧的段名由 `resolveNamespace` 按「包名 + fiber」反查挂载行得出
  /// （assets/host_kit/lib/control_settings.mjs::mountSettings），实际值可能带后缀；
  /// 而 features_api.dart::settingsSection 只做段名精确匹配。精确命中失败后
  /// 必须用 engine_settings_api.dart::describeSettings 的全量结果按前缀再找第一条，
  /// 否则宿主稍一改挂载名，探针就会误判成「段缺失」。
  Future<SettingsSection?> _sectionOf() async {
    if (!_canRead) return null;
    final SettingsSection? exact = await client.settingsSection(kHostKitBundleName);
    if (!_canRead) return null;
    if (exact != null) return exact;
    final SettingsDescription description = await client.describeSettings();
    if (!_canRead) return null;
    for (final SettingsNamespaceView view in description.namespaces.values) {
      if (view.ns.startsWith(kHostKitBundleName)) return view.section;
    }
    return null;
  }

  /// 把宿主自报的 `reportTool` 规整成可用值。
  ///
  /// 值空间：兼容集合内的工具名（新旧均可），或 null。null 覆盖三种情况——
  /// 键不存在、值不是字符串、值是空串，以及宿主自报了集合外的工具名；
  /// 这些都不能当成可调用报告工具，共用失败码 `host_kit_broken:report_tool_absent`。
  ///
  /// 健康快照原样保留宿主自报的新名；兼容旧名只用于历史事件回读，不在这里
  /// 改写宿主事实。未来新名扩展时只改 [kProgressReportToolNames]。
  static String? _reportToolOf(Object? raw) {
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    if (!kProgressReportToolNames.contains(trimmed)) return null;
    return trimmed == legacyReportToOrchestratorToolName
        ? legacyReportToOrchestratorToolName
        : kProgressReportToolName;
  }

  /// 把宿主自报的 `reportToolState` 规整成可用值。
  ///
  /// 值空间：去空白后的非空字符串（期望为 `mounted` / `unavailable` / `unknown`），
  /// 或 null（键不存在、非字符串或空串）。
  static String? _reportToolStateOf(Object? raw) {
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// 把宿主自报的 `hostApi` 规整成正整数，读不到返回 null。
  ///
  /// **只作诊断**（契约 07 §7.10.2、裁定 3）：缺失 / 非整数 / 0 / 负数一律当没有，
  /// 不猜成 1，也不因此拒绝派活。JSON 数字在 Dart 侧可能是 int 或整值 double，
  /// 两种都接受。
  static int? _hostApiOf(Object? raw) {
    if (raw is int && raw > 0) return raw;
    if (raw is double && raw > 0 && raw == raw.truncateToDouble()) {
      return raw.toInt();
    }
    return null;
  }
}