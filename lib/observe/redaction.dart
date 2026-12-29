/// 写库前脱敏（契约 `08` §8.7；V27、V28）。
///
/// ## 为什么必须在采集侧做（§8.7.1 表）
///
/// | 层 | 有等价能力吗 | 结论 |
/// |---|---|---|
/// | 节点文本层 | 有（`isPassword` / `getInputType` / `isAccessibilityDataSensitive`） | 遍历节点时丢弃 |
/// | 像素层 | **没有** | 图像层无法可靠判定「这块像素是密码」 |
/// | 模型层 | 不能 | 模型看到就已经看到了，事后补标不减少暴露 |
///
/// `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD` 变体在像素里就是明文；
/// 只有节点层能提前判断并丢弃。
///
/// ## 判定表达式（§8.7.2 原文）
///
/// ```
/// 丢弃文本 = node.isPassword()
///         || (node.getInputType() & InputType.TYPE_MASK_VARIATION) 命中
///            { TYPE_TEXT_VARIATION_PASSWORD,
///              TYPE_TEXT_VARIATION_WEB_PASSWORD,
///              TYPE_NUMBER_VARIATION_PASSWORD }
///         || node.isAccessibilityDataSensitive()
/// ```
///
/// ## 为什么不能只信 `isPassword()`（§8.7.3）
///
/// `isPassword()` 是 **App 自己设的标记**，平台不据此删文本。三个已知例外：
/// 1. `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`：不套 `PasswordTransformationMethod`
///    → 无障碍可读**明文**；
/// 2. 自绘密码框：平台不会因为「看起来像密码」就抹掉；
/// 3. 标准 `TextView` 密码框确实只暴露圆点串，但这是 TextView 的行为，
///    **不是平台保证**。
///
/// 所以三个 API 都要参与判定（V28「三个 API 都参与判定」）。
///
/// ## 被丢弃节点不留任何内容痕迹（§8.7.4）
///
/// > 任何列都不存被丢弃节点的文本，**包括摘要、hash、长度**——
/// > 短密码的 hash 可被字典攻击反推，`textDigest` 也算内容。
///
/// 这一条决定了下述接口**不返回任何关于被丢弃文本的派生值**：
/// 没有 digest、没有长度、没有字符数。只有位掩码与计数。
library;

/// `InputType` 的变体掩码与三个密码变体常量（§8.7.2 表）。
///
/// 这些值来自 Android 公开常量，可以写死：
/// `TYPE_MASK_VARIATION = 0x00000ff0`，
/// `TYPE_TEXT_VARIATION_PASSWORD = 0x00000080`，
/// `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD = 0x00000090`，
/// `TYPE_TEXT_VARIATION_WEB_PASSWORD = 0x000000e0`，
/// `TYPE_NUMBER_VARIATION_PASSWORD = 0x00000010`。
abstract final class InputTypeVariation {
  /// `InputType.TYPE_MASK_VARIATION`。
  static const int maskVariation = 0x00000ff0;

  /// `TYPE_TEXT_VARIATION_PASSWORD`（普通文本密码）。
  static const int textPassword = 0x00000080;

  /// `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`（**明文**变体）。
  ///
  /// ## 为什么它必须被拦（2026-11-04 修）
  ///
  /// 契约 §8.7.2 的判定表达式只列了三个变体，而 §8.7.3 把这一条列为
  /// 「为什么不能只信 `isPassword()`」的**第一个例外**，并给出结论：
  ///
  /// > 读到的内容一律按敏感处理，遇到 `isPassword()==true` 直接丢弃，
  /// > **不假设「密码框读不到明文」**。
  ///
  /// 这个变体走 `isVisiblePasswordInputType` 分支，**不套**
  /// `PasswordTransformationMethod`，所以无障碍节点里是**明文**，
  /// 而且连圆点串都没有——只信 `isPassword()` 会直接漏掉它。
  ///
  /// 首版依据「§8.7.2 的命中集恰好三个」把它排除在外，
  /// 于是 `Redactor.judge(visiblePassword).mustDropText == false`：
  /// 密码明文会被当成普通文本入库并进模型上下文。
  ///
  /// 按 §8.7.3 的立论（「这恰恰是必须读 getInputType 的最强理由」）
  /// 与「宁可多丢不可漏丢」的安全方向，这里**纳入命中集**。
  static const int textVisiblePassword = 0x00000090;

  /// `TYPE_TEXT_VARIATION_WEB_PASSWORD`（网页表单密码）。
  static const int textWebPassword = 0x000000e0;

  /// `TYPE_NUMBER_VARIATION_PASSWORD`（数字密码，如 PIN）。
  static const int numberPassword = 0x00000010;

  /// 命中集（§8.7.2 的三值 + §8.7.3 点名的 `VISIBLE_PASSWORD` 例外）。
  ///
  /// **四值而不是三值**：见 [textVisiblePassword] 的说明。
  /// 漏判的后果是密码明文进库与进模型上下文；误判的后果是多丢一个字段。
  /// 两者代价不对称，所以取四值。
  ///
  /// 门禁 `scripts/check_observe_consts.py` 与 Kotlin 侧
  /// `PartnerAccessibilityService.isPasswordVariation` 必须同步为四值，
  /// 否则两侧判定会分叉（一处丢、一处不丢）。
  static const Set<int> passwordVariations = <int>{
    textPassword,
    textVisiblePassword,
    textWebPassword,
    numberPassword,
  };

  /// 取 `inputType` 的变体位。
  static int variationOf(int inputType) => inputType & maskVariation;

  /// 变体位是否命中三个密码变体之一。
  static bool isPasswordVariation(int inputType) =>
      passwordVariations.contains(variationOf(inputType));
}

/// `redactionFlags` 位掩码（§8.7.4）。
///
/// 四值闭集，**每一位对应一个丢弃原因**。用位掩码而不是布尔：
/// 一个节点可能同时命中多个原因（例如一个既 `isPassword` 又是
/// `TYPE_TEXT_VARIATION_WEB_PASSWORD` 的输入框），
/// 记成单一原因会丢掉「另一个原因也命中了」这条诊断信息。
abstract final class RedactionFlag {
  /// `isPassword()` 命中。
  static const int isPassword = 1;

  /// `inputType` 的变体位命中三个密码变体之一。
  static const int inputTypePassword = 2;

  /// `isAccessibilityDataSensitive()` 命中。
  static const int dataSensitive = 4;

  /// 用户排除（包名/时段）导致的丢弃。
  static const int userExcluded = 8;

  /// 四值闭集（供单测穷举与文档对照）。
  static const List<int> all = <int>[
    isPassword,
    inputTypePassword,
    dataSensitive,
    userExcluded,
  ];

  /// 位掩码是否只由闭集内的位组成。
  static bool isValidMask(int mask) {
    int known = 0;
    for (final int bit in all) {
      known |= bit;
    }
    return (mask & ~known) == 0;
  }

  /// 把掩码拆成可读原因列表（**顺序固定**，便于日志与测试比对）。
  static List<String> decode(int mask) => <String>[
    if ((mask & isPassword) != 0) 'isPassword',
    if ((mask & inputTypePassword) != 0) 'inputTypePassword',
    if ((mask & dataSensitive) != 0) 'dataSensitive',
    if ((mask & userExcluded) != 0) 'userExcluded',
  ];
}

/// 一个无障碍节点的脱敏相关属性（§8.7.2 的三个 API + 一个辅助判定）。
///
/// **这个类刻意不含节点文本本身**：判定发生在拿到文本之后、写库之前，
/// 但判定函数只需要这四个属性。把文本排除在入参之外，
/// 就让「误把文本写进日志」在类型层面不容易发生。
class NodeSensitivity {
  const NodeSensitivity({
    required this.isPassword,
    required this.inputType,
    required this.isDataSensitive,
    this.isEditable = false,
  });

  /// `AccessibilityNodeInfo.isPassword()`（API 14+）。
  final bool isPassword;

  /// `AccessibilityNodeInfo.getInputType()`（API 19+）。0 表示未设置。
  final int inputType;

  /// `isAccessibilityDataSensitive()`（API 34+；低版本恒 false）。
  ///
  /// 它是 **App 的拒绝开关**：设了 `YES` 的视图只允许
  /// `isAccessibilityTool=true` 的服务交互。伙伴类应用不满足该条件会被直接拒——
  /// 这反而是一个**可靠的过滤信号**（§8.7.3 末段）。
  final bool isDataSensitive;

  /// `isEditable()`（API 19+，辅助判定）。
  ///
  /// **它不参与丢弃判定**（§8.7.2 的表达式里没有它）。它只用于区分
  /// 「可编辑输入框」与「只读文本」——两者在排除策略与事件记录上不同。
  final bool isEditable;

  /// 一个不含任何敏感标记的普通节点。
  static const NodeSensitivity plain = NodeSensitivity(
    isPassword: false,
    inputType: 0,
    isDataSensitive: false,
  );
}

/// 单个节点的判定结果。
class NodeRedaction {
  const NodeRedaction({required this.mask, required this.mustDropText});

  /// 命中的位掩码（0 表示不敏感）。
  final int mask;

  /// 是否必须丢弃该节点的文本。
  final bool mustDropText;

  /// 命中原因（可读列表）。
  List<String> get reasons => RedactionFlag.decode(mask);

  /// 不敏感节点的判定。
  static const NodeRedaction keep = NodeRedaction(mask: 0, mustDropText: false);
}

/// 脱敏判定器（V27、V28）。
abstract final class Redactor {
  /// 判定一个节点（§8.7.2 的表达式，逐字）。
  ///
  /// **三个 API 全部参与**（V28「三个 API 都参与判定」）：
  /// 任一命中即丢弃。不是「优先用 isPassword，取不到再看 inputType」——
  /// 那种写法会让「isPassword=true 但 inputType 也命中」的节点
  /// 只记一个原因，丢掉另一条诊断。
  static NodeRedaction judge(NodeSensitivity node) {
    int mask = 0;
    if (node.isPassword) {
      mask |= RedactionFlag.isPassword;
    }
    if (InputTypeVariation.isPasswordVariation(node.inputType)) {
      mask |= RedactionFlag.inputTypePassword;
    }
    if (node.isDataSensitive) {
      mask |= RedactionFlag.dataSensitive;
    }
    return NodeRedaction(mask: mask, mustDropText: mask != 0);
  }

  /// 判定一个节点是否敏感（只需要布尔时的便捷入口）。
  static bool isSensitive(NodeSensitivity node) => judge(node).mustDropText;
}

/// 一帧的脱敏汇总（写 `obs_frames.redactionFlags` / `redactedNodeCount`）。
class FrameRedaction {
  const FrameRedaction({
    required this.aggregateMask,
    required this.redactedNodeCount,
    required this.keptTextDigests,
  });

  /// 本帧全部被丢弃原因的**并集**位掩码。
  ///
  /// 用并集而不是「最后一个节点的原因」：一帧里可能既有密码框又有
  /// 敏感节点，记录成单一原因会让「这一帧为什么脱敏」不完整。
  final int aggregateMask;

  /// 本帧被丢弃的节点数（§8.7.4）。
  final int redactedNodeCount;

  /// 保留下来的节点文本摘要（**只含未命中任何规则的节点**）。
  ///
  /// 每条是 `{digest, nodeRef}` 形状的纯数据；被丢弃节点
  /// **不产生任何 digest**（§8.7.4 明令「包括摘要、hash、长度」）。
  final List<KeptNodeText> keptTextDigests;

  /// 是否有任何节点被丢弃。
  bool get hasRedaction => redactedNodeCount > 0;

  /// 本帧是否可安全入库（总为 true——脱敏是「丢弃」不是「拒绝入库」）。
  ///
  /// 这条属性存在的理由：**脱敏失败不得升级成「这一帧不入库」**。
  /// 不入库的后果是时间轴出现空白，而空白恰好是「有敏感内容」的强信号。
  /// 正确的做法是把敏感节点剔掉，其余照常入库。
  bool get canPersist => true;
}

/// 一条保留下来的节点文本摘要。
///
/// **不含原文**：`digest` 是调用方算好的摘要（sha256 前若干位），
/// `nodeRef` 是稳定节点引用（用于「这条摘要来自哪个节点」的回溯）。
class KeptNodeText {
  const KeptNodeText({required this.digest, required this.nodeRef});

  final String digest;

  /// 稳定节点引用（不含文本）。
  final String nodeRef;
}

/// 逐节点累积的脱敏器。
///
/// 遍历节点树时逐个 `offer`，结束后取 [result]。
///
/// **为什么不接受「整棵树的文本」**：那样会先拼出含敏感内容的字符串，
/// 再在上面跑规则——中间态里就存在明文，一个异常就把它带进日志。
/// 逐节点处理让明文只在单个节点的栈帧里短暂存在。
class RedactionAccumulator {
  RedactionAccumulator();

  int _mask = 0;
  int _dropped = 0;
  final List<KeptNodeText> _kept = <KeptNodeText>[];

  /// 当前并集掩码（供中途诊断）。
  int get mask => _mask;

  /// 当前已丢弃节点数。
  int get droppedCount => _dropped;

  /// 提供一个节点的判定结果与（仅在保留时的）摘要。
  ///
  /// [digest] 为 null 时**不产生摘要条目**——即使节点不敏感，
  /// 调用方也可能选择只记引用不记摘要（例如纯布局节点）。
  void offer(NodeRedaction redaction, {String? digest, String? nodeRef}) {
    if (redaction.mustDropText) {
      _mask |= redaction.mask;
      _dropped++;
      // **刻意不接收 digest**：被丢弃节点不产生任何派生值。
      return;
    }
    if (digest != null && nodeRef != null) {
      _kept.add(KeptNodeText(digest: digest, nodeRef: nodeRef));
    }
  }

  /// 标记一个因用户排除而丢弃的节点（§8.7.4 的 `userExcluded` 位）。
  void offerUserExcluded({String? nodeRef}) {
    _mask |= RedactionFlag.userExcluded;
    _dropped++;
  }

  FrameRedaction get result => FrameRedaction(
    aggregateMask: _mask,
    redactedNodeCount: _dropped,
    keptTextDigests: List<KeptNodeText>.unmodifiable(_kept),
  );

  void reset() {
    _mask = 0;
    _dropped = 0;
    _kept.clear();
  }
}

/// 排除侧不采（§8.7.4 表；V29）。
///
/// 用户排除的 App 与时段在**截图之前**就跳过，不是「采了再过滤」。
///
/// | 排除对象 | 检查点 | 效果 |
/// |---|---|---|
/// | App（包名） | 前台包名解析后、截图前 | 不截图、不读节点、不落任何行 |
/// | 时段 | 周期触发时 | 同上 |
/// | 临时屏蔽（「接下来 1 小时别看我」） | 同上 | 同上 |
///
/// 排除是**用户意图**，不是程序层的语义判断，所以属于 C7 允许的确定性条件。
/// 它与「包名黑名单」的区别就在来源：这份表由用户填，不是我们硬编码的。
class TemporaryMute {
  const TemporaryMute({required this.until});

  /// 屏蔽到期时刻。
  final DateTime until;

  /// 在 [now] 时刻是否仍在屏蔽。
  bool isActiveAt(DateTime now) => now.isBefore(until);
}

/// 排除判定的结果。
class ExclusionVerdict {
  const ExclusionVerdict({required this.excluded, this.reason});

  final bool excluded;

  /// `package` / `time-window` / `temporary-mute`。
  final String? reason;

  /// 未排除。
  static const ExclusionVerdict notExcluded = ExclusionVerdict(excluded: false);

  /// **排除时必须零动作**：不截图、不读节点、不落行（V29）。
  ///
  /// 这条属性是「排除」与「过滤」的分界：过滤是先采后弃（成本已付），
  /// 排除是根本不采。混用会让「排除期间零截图」这条判据失效。
  bool get mustSkipCapture => excluded;
}

/// 排除判定器（V29）。
///
/// 顺序（§8.7.4）：包名 → 时段 → 临时屏蔽。三者任一命中即跳过。
abstract final class ExclusionGate {
  /// 判定这一刻是否应跳过采集。
  ///
  /// **全部是用户设置的确定性比对**，不含任何语义判断。
  static ExclusionVerdict evaluate({
    required String packageName,
    required DateTime now,
    required Set<String> excludedPackages,
    required List<ExcludedTimeWindow> excludedWindows,
    TemporaryMute? temporaryMute,
  }) {
    if (excludedPackages.contains(packageName)) {
      return const ExclusionVerdict(excluded: true, reason: 'package');
    }
    for (final ExcludedTimeWindow w in excludedWindows) {
      if (w.contains(now)) {
        return const ExclusionVerdict(excluded: true, reason: 'time-window');
      }
    }
    if (temporaryMute != null && temporaryMute.isActiveAt(now)) {
      return const ExclusionVerdict(
        excluded: true,
        reason: 'temporary-mute',
      );
    }
    return ExclusionVerdict.notExcluded;
  }
}

/// 一个用户排除时段（当日分钟数，支持跨零点）。
///
/// 与 `two_level_filter.dart` 的 `ExcludedWindow` 同义，但这里独立定义的理由是
/// 本文件不 import 那个模块——脱敏层要能被单独测试，不依赖过滤层的实现细节。
class ExcludedTimeWindow {
  const ExcludedTimeWindow({
    required this.startMinutesOfDay,
    required this.endMinutesOfDay,
  });

  final int startMinutesOfDay;
  final int endMinutesOfDay;

  bool contains(DateTime time) {
    final int m = time.hour * 60 + time.minute;
    if (startMinutesOfDay <= endMinutesOfDay) {
      return m >= startMinutesOfDay && m < endMinutesOfDay;
    }
    // 跨零点（如 22:00–08:00）。
    return m >= startMinutesOfDay || m < endMinutesOfDay;
  }

  /// 形态校验：两个边界都必须在 `[0, 1439]`，且不能是空窗口。
  bool get isValid {
    if (startMinutesOfDay < 0 || startMinutesOfDay > 1439) return false;
    if (endMinutesOfDay < 0 || endMinutesOfDay > 1439) return false;
    return startMinutesOfDay != endMinutesOfDay;
  }
}
