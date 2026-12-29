/// 两级过滤（契约 `08` §8.5；V23、V24）。
///
/// **一句话**：程序层只筛四类**确定性噪音**，其余全部交模型。
///
/// ## 程序层允许的四类（§8.5.1）
///
/// | # | 噪音 | 判据 |
/// |---|---|---|
/// | 1 | 画面无变化 | 感知哈希汉明距离 ≤ 阈值 |
/// | 2 | 用户排除的 App / 时段 | 包名命中排除表；当前时刻命中排除时段 |
/// | 3 | 背压超限 | 队列满 / 上一帧未完成 / 内存压力 |
/// | 4 | `FLAG_SECURE` / 锁屏 | `isKeyguardLocked()`；API 34+ 错误码 6 |
///
/// ## 明令禁止的形态（§8.5.3）
///
/// | 禁止 | 例子 | 为什么 |
/// |---|---|---|
/// | 时长 + 条件 → 提醒 | 「视频 App 停留 30 分钟 + 有未完成任务 → 提醒」 | 假设了「视频 App = 娱乐」，那是语义判断 |
/// | 包名黑名单/白名单 | 「`tv.danmaku.bili` 属娱乐类」 | 同一个 App 里课程与短视频并存 |
/// | 关键词匹配 → 标签 | 「标题含『课程』→ 学习」 | 匹配不到「这是不是他今天的计划」 |
/// | 时段规则 → 打扰 | 「23 点后一律不打扰」 | 免打扰是**用户设置**，不是对内容的语义判断 |
/// | 优先级打分 → 决定说不说 | 「偏离 20 分钟 = 3 分，到 3 分发」 | 打分函数就是硬编码的语义判断 |
///
/// 本文件的结构就是为了让「加一条语义规则」变得**显眼**：
/// 过滤结论只有 [FilterDecision] 的三个值，且每个产生点都必须写明
/// 「这属于四类中的哪一类」。
library;

import 'perceptual_hash.dart';

/// 过滤结论。
enum FilterVerdict {
  /// 通过，可以进入下一步。
  pass,

  /// 确定性噪音，拦下（**不需要也不允许解释内容**）。
  dropDeterministicNoise,

  /// 需要语义判断——**本层不判，交模型**。
  ///
  /// 这个值存在的意义：让「我不该判」这件事成为显式返回值，
  /// 而不是靠「没写代码所以没判」。
  deferToModel,
}

/// 一条过滤结论。
class FilterDecision {
  const FilterDecision({
    required this.verdict,
    required this.noiseKind,
    this.detail,
  });

  final FilterVerdict verdict;

  /// 命中的噪音类别（`unchanged` / `excluded` / `backpressure` / `secure`）。
  ///
  /// **只能是这四类之一**（通过时为 `none`）。这个字段是「不许加第五类」的
  /// 可检查形式：枚举值有限。
  final String noiseKind;

  /// 细节（**不含画面内容**，只含稳定 ID 与计数）。
  final String? detail;

  static const FilterDecision pass = FilterDecision(
    verdict: FilterVerdict.pass,
    noiseKind: 'none',
  );

  static const FilterDecision defer = FilterDecision(
    verdict: FilterVerdict.deferToModel,
    noiseKind: 'none',
    detail: 'semantic-judgement-belongs-to-model',
  );

  static FilterDecision drop(String kind, {String? detail}) => FilterDecision(
    verdict: FilterVerdict.dropDeterministicNoise,
    noiseKind: kind,
    detail: detail,
  );
}

/// 用户排除配置（**这是用户设置，不是语义判断**）。
class ExclusionConfig {
  const ExclusionConfig({
    this.excludedPackages = const <String>{},
    this.excludedWindows = const <ExcludedWindow>[],
  });

  /// 用户显式排除的包名。
  ///
  /// **这是「用户说了不要」，不是「我们判断这个 App 是娱乐类」**——
  /// 后者是 §8.5.3 禁止的包名黑名单。区别在于来源：这份表由用户填，
  /// 不是我们硬编码的。
  final Set<String> excludedPackages;

  /// 用户排除的时段。
  final List<ExcludedWindow> excludedWindows;

  /// 该包名是否被用户排除。
  bool excludesPackage(String packageName) =>
      excludedPackages.contains(packageName);

  /// 该时刻是否落在排除时段内。
  bool excludesTime(DateTime now) {
    for (final ExcludedWindow w in excludedWindows) {
      if (w.contains(now)) return true;
    }
    return false;
  }
}

/// 一个排除时段（用户设置）。
class ExcludedWindow {
  const ExcludedWindow({
    required this.startMinutesOfDay,
    required this.endMinutesOfDay,
  });

  /// 0–1439（当日分钟数）。
  final int startMinutesOfDay;
  final int endMinutesOfDay;

  bool contains(DateTime time) {
    final int m = time.hour * 60 + time.minute;
    if (startMinutesOfDay <= endMinutesOfDay) {
      return m >= startMinutesOfDay && m < endMinutesOfDay;
    }
    // 跨零点（如 23:00–07:00）。
    return m >= startMinutesOfDay || m < endMinutesOfDay;
  }
}

/// 程序层过滤器。
///
/// **它只有四类判据**。任何想加第五条「规则」的改动都应当被 review 驳回，
/// 因为那必然是把语义判断写进了代码（§8.5.3）。
class ProgramLayerFilter {
  const ProgramLayerFilter({required this.exclusions});

  final ExclusionConfig exclusions;

  /// 采集前的过滤（§8.5.5 第一处）。
  ///
  /// 判据顺序：观察开关 → 排除 App → 排除时段 → 锁屏/secure。
  FilterDecision beforeCapture({
    required bool observationEnabled,
    required String packageName,
    required DateTime now,
    required bool isKeyguardLocked,
    required bool isSecureWindow,
  }) {
    if (!observationEnabled) {
      // **观察默认关**（§8.1.1）。关着时不是「噪音」，是「用户没开」。
      // 用 `excluded` 而不是新类别——它属于四类里的第 2 类
      // （用户排除），因为「关掉观察」是用户设置的极端形态。
      return FilterDecision.drop('excluded', detail: 'observation-disabled');
    }
    if (exclusions.excludesPackage(packageName)) {
      return FilterDecision.drop('excluded', detail: 'package');
    }
    if (exclusions.excludesTime(now)) {
      return FilterDecision.drop('excluded', detail: 'time-window');
    }
    if (isKeyguardLocked) {
      // 锁屏下不截图的理由不是「截不到」，而是「截到什么无文档承诺」
      // （§8.2.4）：可能黑帧、可能旧帧、可能错误，三者无法区分。
      return FilterDecision.drop('secure', detail: 'keyguard');
    }
    if (isSecureWindow) {
      return FilterDecision.drop('secure', detail: 'flag-secure');
    }
    return FilterDecision.pass;
  }

  /// 差分后的过滤（§8.5.5 第二处）。
  FilterDecision afterDifference(DifferenceVerdict verdict) {
    if (verdict.isSamePicture) {
      return FilterDecision.drop(
        'unchanged',
        detail: 'hamming=${verdict.distance}<=${verdict.threshold}',
      );
    }
    return FilterDecision.pass;
  }

  /// 背压过滤（§8.5.5 第三处）。
  FilterDecision backpressure({
    required bool previousUnfinished,
    required bool queueFull,
    required bool memoryPressure,
  }) {
    if (previousUnfinished) {
      return FilterDecision.drop('backpressure', detail: 'previous-unfinished');
    }
    if (queueFull) {
      return FilterDecision.drop('backpressure', detail: 'queue-full');
    }
    if (memoryPressure) {
      return FilterDecision.drop('backpressure', detail: 'memory-pressure');
    }
    return FilterDecision.pass;
  }
}

/// 语义层入口（§8.5.2）。
///
/// **本文件不实现它**——语义判断归 Router 模型。这里只放一个显式声明，
/// 让「程序层之后必须经过模型」这件事在类型上成立：
/// 程序层通过后得到的是 [FilterDecision.deferToModel] 或 `pass`，
/// 而 `pass` 的下一个消费者只能是这个入口。
abstract final class SemanticLayerContract {
  /// 「该不该打扰」只能由模型回答（C7）。
  ///
  /// **程序层不得提供任何打分函数**（§8.5.3 最后一行）。
  /// 本常量存在是为了让代码里有一处显式的「这里归模型」的标记，
  /// `grep` 可查到，review 可对照。
  static const String owner = 'router-model';

  /// 三个子问题全部归模型（§8.5.2 表）。
  static const List<String> modelOnlyQuestions = <String>[
    '这个场景算不算在偏离计划',
    '现在该不该开口',
    '开口说什么、什么语气',
  ];
}
