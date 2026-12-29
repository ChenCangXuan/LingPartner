/// 视觉理解输出的引用校验（契约 `08` §8.3.4、§8.4.2；V13、V17）。
///
/// ## 硬规则（§8.3.4）
///
/// > 模型输出里每个 `frameIndex` 必须落在 `[1, N]`，每个 `timestamp` 必须能在
/// > `frameTimestamps[]` 里找到。引用不存在的帧或时间的输出**判无效**，
/// > 该条理解不入库。越界或时间不匹配 → 丢弃该条并记 `invalid_reference`；
/// > 整组全无效 → 本次送模记 `failed`，不重试同一拼图；
/// > 部分有效 → 有效部分入库、无效部分丢弃并计数。
///
/// ## 为什么必须校验
///
/// 模型会编造 `frameIndex` 和 `timestamp`。**而编造出来的东西与真实观察
/// 在数据库里长得一模一样**——都是合法的整数和 ISO 时间。不校验，就等于
/// 把幻觉当证据存下来，后续所有「他当时在干什么」的推断都建立在它上面。
///
/// ## 六字段（§8.4.2）
///
/// `activityLabel` 必须落在**闭集**内；六字段缺一项即无效。
library;

/// 活动标签闭集（§8.4.2）。
///
/// **这是「不依赖场景包名规则」的落地形式**（§8.4.1）：
/// 标签描述的是「在做什么」的粗粒度类别，不是「哪个 App」。
/// 用闭集而不是自由文本，是为了让下游能穷举处理。
enum ActivityLabel {
  /// 工作/学习（对齐计划的那类）。
  focusedWork('focused_work'),

  /// 娱乐消费（视频、游戏、社交媒体）。
  entertainment('entertainment'),

  /// 沟通（聊天、通话、邮件）。
  communication('communication'),

  /// 信息获取（阅读、搜索、浏览）。
  informationSeeking('information_seeking'),

  /// 事务处理（购物、支付、表单）。
  transactions('transactions'),

  /// 系统操作（设置、文件管理）。
  systemOps('system_ops'),

  /// 无法判断（画面不可读/被遮挡）。
  ///
  /// **这一项必须存在**：不给模型一个「我看不清」的合法出口，
  /// 它就会硬编一个标签（§8.6.3「全黑帧只记无可用像素」的精神）。
  unknown('unknown');

  const ActivityLabel(this.wire);

  final String wire;

  static ActivityLabel? tryParse(Object? value) {
    if (value is! String) return null;
    for (final ActivityLabel l in values) {
      if (l.wire == value) return l;
    }
    return null;
  }

  /// 闭集全部 wire 值。
  static const List<String> allWires = <String>[
    'focused_work',
    'entertainment',
    'communication',
    'information_seeking',
    'transactions',
    'system_ops',
    'unknown',
  ];
}

/// 一条逐帧理解（六字段）。
class FrameUnderstanding {
  const FrameUnderstanding({
    required this.frameIndex,
    required this.timestamp,
    required this.activityLabel,
    required this.confidence,
    required this.isInterleaved,
    required this.summary,
  });

  /// 帧序号（**必须落在 `[1, N]`**）。
  final int frameIndex;

  /// 该帧时间戳（**必须能在 `frameTimestamps[]` 里找到**）。
  final String timestamp;

  /// 活动标签（必须落在闭集内）。
  final ActivityLabel activityLabel;

  /// 置信度 0–1。
  final double confidence;

  /// 是否多任务交替。
  final bool isInterleaved;

  /// 一句话摘要。
  final String summary;

  /// 从 JSON 解析（缺字段返回 null，不猜）。
  static FrameUnderstanding? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? idx = json['frameIndex'];
    final Object? ts = json['timestamp'];
    final ActivityLabel? label = ActivityLabel.tryParse(json['activityLabel']);
    final Object? conf = json['confidence'];
    final Object? inter = json['interleaved'];
    final Object? sum = json['summary'];
    if (idx is! int || ts is! String || label == null) return null;
    if (conf is! num || inter is! bool || sum is! String) return null;
    return FrameUnderstanding(
      frameIndex: idx,
      timestamp: ts,
      activityLabel: label,
      confidence: conf.toDouble(),
      isInterleaved: inter,
      summary: sum,
    );
  }
}

/// 一条无效原因。
class InvalidReference {
  const InvalidReference({
    required this.frameIndex,
    required this.reason,
    this.detail,
  });

  final int frameIndex;

  /// `index-out-of-range` / `timestamp-not-found` / `label-not-in-closed-set` /
  /// `emotion-assertion` / `malformed`。
  ///
  /// `emotion-assertion` 是 §8.4.4（V19）那条：模型输出了对**用户情绪的事实断言**
  /// （「你很难过」），观察链路只允许出 wellbeing 风险信号。
  final String reason;

  final String? detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'frameIndex': frameIndex,
    'reason': reason,
    if (detail != null) 'detail': detail,
  };
}

/// 一次送模的校验结果。
class ValidationResult {
  const ValidationResult({
    required this.valid,
    required this.invalid,
    required this.outcome,
  });

  /// 通过校验、可以入库的条目。
  final List<FrameUnderstanding> valid;

  /// 被判无效的条目。
  final List<InvalidReference> invalid;

  /// `ok` / `partial` / `failed`（§8.3.4 的三种结局）。
  final String outcome;

  bool get isTotalFailure => outcome == 'failed';
}

/// wellbeing 边界（契约 `08` §8.4.4；V19）。
///
/// > 观察链路**不产出「你很难过」这类情绪事实断言**，只出 wellbeing 风险信号。
///
/// ## 为什么这是入库前的判据，不是提示词措辞要求
///
/// §8.4.4 的分界不是文风，是**证据类型**：情绪断言声称的是「你内心的状态」，
/// 而观察链路手上只有离散的画面采样点，从像素推不出内心。而一旦落库，
/// 「你在生气」与一条真实记录在表里长得一模一样——和本文件开头处理的
/// 「模型编造 `frameIndex`」是同构问题：**幻觉不会因为写得像事实就变成事实**。
/// 所以判定发生在入库之前，命中即整条无效。
///
/// ## 唯一允许的形态
///
/// 闭集风险信号 `wellbeing_risk: none|elevated|high`（对应
/// `activity_segments.wellbeing_flags` 列）。它的陈述对象是「迹象」，
/// 不是「你如何」；措辞上不可升格成断言，所以这里是**白名单 + 黑名单**
/// 两侧都判：`isAllowedSignal` 判白名单，`assertsUserEmotion` 判黑名单。
abstract final class WellbeingBoundary {
  /// 风险信号的三值闭集（`wellbeing_flags` 的取值）。
  static const List<String> signalLevels = <String>['none', 'elevated', 'high'];

  /// 信号前缀（落库形态：`wellbeing_risk:elevated`）。
  static const String signalPrefix = 'wellbeing_risk:';

  /// 是否是一个合法的 wellbeing 信号（**闭集比对，不猜、不猜近似值**）。
  ///
  /// 允许 `wellbeing_risk: elevated` 这种带空格的写法；不允许
  /// `wellbeing_risk: 有点难过`——那把信号列当成了情绪断言的容器。
  static bool isAllowedSignal(String? value) {
    if (value == null) return false;
    final String trimmed = value.trim();
    if (!trimmed.startsWith(signalPrefix)) return false;
    final String level = trimmed.substring(signalPrefix.length).trim();
    return signalLevels.contains(level);
  }

  /// 把信号文本解析成等级；不在闭集内返回 null（调用方不得回落到默认值）。
  static String? levelOf(String? value) {
    if (!isAllowedSignal(value)) return null;
    return value!.trim().substring(signalPrefix.length).trim();
  }

  /// 情绪事实断言的负面清单。
  ///
  /// **判据是「这句话在断言用户的情绪」而不是「这句话提到了情绪」**：
  /// 「这段画面里有一个哭出来的镜头」不该被拦，「你很难过」必须被拦。
  /// 所以三条模式都要求主语指向 `你/您`（英文 `you`）且紧跟情绪谓词。
  static final List<RegExp> emotionAssertions = <RegExp>[
    // 「你 + (副词，可叠加) + 情绪词」。
    //
    // **副词必须允许叠加**（2026-11-05 实测踩过）：只配一层副词时
    // 「你看起来焦虑」被拦，而「你看起来**很**焦虑」漏网——推测副词后面
    // 常跟程度副词，少一层就等于黑名单里最自然的一种说法没判住。
    // 每轮迭代都必须吃掉一个副词（交替项非空），不存在零宽重复的死循环。
    RegExp(
      '(?:你|您)(?:们)?'
      '(?:\\s*(?:很|太|好|真|真的|真是|挺|怪|蛮|似乎|好像|似乎是|看起来|看上去|'
      '看着|瞧着|是不是|不是|该不会|怕是|只怕|有点|有些|越来越|还在|在|又|老是|'
      '总是一味|总是|一贯|现在|此刻|眼下|如今|最近|近来|这段时间|这些天))*'
      '\\s*(?:难过|伤心|崩溃|沮丧|失落|低落|沉闷|郁闷|不开心|不高兴|憋屈|委屈|'
      '焦虑|着急|慌张|紧张|不安|心慌|烦躁|心烦|恼火|生气|生闷气|愤怒|火大|心态崩|'
      '有压力|压力(?:太大|很大|挺大|好大|特别大|很重|过重)|'
      '疲惫|疲倦|累了|劳累|孤独|孤单|寂寞|无助|绝望|害怕|恐惧|emo|EMO)',
    ),
    // 「你 + 情绪/心态 + 形容词」形态（「你情绪很低落」）。
    RegExp(
      '(?:你|您)(?:的)?\\s*(?:情绪|心情|心态|状态)\\s*'
      '(?:很|太|挺|真的|似乎|看起来|有点)?\\s*'
      '(?:不好|差|低落|波动|紧张|焦虑|崩|疲惫|糟糕)',
    ),
    // 英文侧。程度副词之后必须再接一个 `\\s*`：少了它，「you seem really
    // anxious」会因为 really 与 anxious 之间那个空格没人消费而漏判
    // （实测：只拦得住「you look upset」这一种最短形态）。
    RegExp(
      r'you\s+(?:are|re|look|sound|seem|appear|feel|have\s+been|ve\s+been|'
      r'clearly\s+are)\s+'
      r'(?:so|really|very|rather|pretty|kinda|kind\s+of|a\s+bit|a\s+little|'
      r'obviously|visibly)?\s*'
      r'(?:upset|sad|unhappy|depressed|down|angry|mad|anxious|stressed|'
      r'frustrated|overwhelmed|tired|exhausted|burnt\s*out|burned\s*out|'
      r'lonely|hopeless)',
      caseSensitive: false,
    ),
  ];

  /// 文本里是否含对用户情绪的断言（V19 的判据入口）。
  static bool assertsUserEmotion(String text) {
    if (text.isEmpty) return false;
    for (final RegExp p in emotionAssertions) {
      if (p.hasMatch(text)) return true;
    }
    return false;
  }
}

/// 引用校验器。
abstract final class UnderstandingValidator {
  /// 校验一组模型输出。
  ///
  /// [frameCount] 是本次拼图的帧数 N —— `frameIndex` 必须落在 `[1, N]`。
  /// [frameTimestamps] 是随图发出的时间戳数组（**真源**）。
  ///
  /// **不重试**：整组全无效时调用方应记 `failed` 且不重发同一拼图
  /// （§8.3.4「整组全无效 → 本次送模记 failed，不重试同一拼图」）。
  /// 重试同一张拼图会得到同样的幻觉，只是把失败拖长。
  static ValidationResult validate({
    required List<Object?> rawEntries,
    required int frameCount,
    required List<String> frameTimestamps,
  }) {
    final List<FrameUnderstanding> valid = <FrameUnderstanding>[];
    final List<InvalidReference> invalid = <InvalidReference>[];
    final Set<String> knownTimestamps = frameTimestamps.toSet();

    for (final Object? raw in rawEntries) {
      final FrameUnderstanding? entry = FrameUnderstanding.tryParse(raw);
      if (entry == null) {
        // 结构不对（缺字段或类型错）。frameIndex 尽量取出来用于定位。
        final Object? idx = raw is Map ? raw['frameIndex'] : null;
        invalid.add(
          InvalidReference(
            frameIndex: idx is int ? idx : -1,
            reason: 'malformed',
          ),
        );
        continue;
      }

      // 1. frameIndex 越界。
      if (entry.frameIndex < 1 || entry.frameIndex > frameCount) {
        invalid.add(
          InvalidReference(
            frameIndex: entry.frameIndex,
            reason: 'index-out-of-range',
            detail: 'valid=[1,$frameCount]',
          ),
        );
        continue;
      }

      // 2. timestamp 不在真源里（编造的时间）。
      if (!knownTimestamps.contains(entry.timestamp)) {
        invalid.add(
          InvalidReference(
            frameIndex: entry.frameIndex,
            reason: 'timestamp-not-found',
          ),
        );
        continue;
      }

      // 3. wellbeing 边界（§8.4.4；V19）：**对用户情绪的断言整条判无效**。
      //
      // 放在引用校验之后、入库之前——顺序有讲究：先确认「这条引用是真实的」，
      // 再确认「即便引用真实，它也不许断言情绪」。反过来会让一条编造出来的
      // 「你很难过」先因为引用不实而只记 `timestamp-not-found`，
      // 把越界结论混进「模型在瞎报时间」这一类里，事后查不出是哪一侧失守。
      //
      // 判无效而不是「改写措辞后入库」：改写等于由我们替模型下结论，
      // 而 §8.4.4 禁的是这条结论**成为事实记录**，不是禁它长得难看。
      if (WellbeingBoundary.assertsUserEmotion(entry.summary)) {
        invalid.add(
          InvalidReference(
            frameIndex: entry.frameIndex,
            reason: 'emotion-assertion',
            detail: 'summary-asserts-user-emotion',
          ),
        );
        continue;
      }

      valid.add(entry);
    }

    final String outcome;
    if (valid.isEmpty) {
      outcome = 'failed';
    } else if (invalid.isEmpty) {
      outcome = 'ok';
    } else {
      outcome = 'partial';
    }

    return ValidationResult(valid: valid, invalid: invalid, outcome: outcome);
  }
}

/// 时长结论拦截（§8.3.4 末段；V33）。
///
/// > **不得让模型输出「持续了 N 分钟」这类时长结论**；
/// > 时长只由 `activity_segments.startAt/endAt` 与 `obs_events` 计算得出。
///
/// 这条必须显式做，因为模型很自然会写「在 B 站刷了 25 分钟」——
/// 而拼图是**离散采样点**，六帧之间的空隙没有证据。
abstract final class DurationClaimGuard {
  /// 常见的时长表述模式（中文 + 英文）。
  ///
  /// **这是负面清单，不是语义判断**：它只回答「这段文本里有没有时长结论」，
  /// 不回答「这个时长对不对」。
  static final List<RegExp> patterns = <RegExp>[
    // 宽模式：**任何「数字 + 时间单位」**。
    //
    // 刻意宽松。宁可误判（把「2 小时后提醒我」这种正当表述也拦下），
    // 也不能漏掉真正的时长结论——漏掉的后果是「模型从 6 个离散采样点
    // 编出一段连续时长」，那会污染所有下游推断；误判的代价只是要求改述。
    RegExp(
      r'\d+\s*(分|分钟|秒|秒钟|小时|钟头|min|mins|minute|minutes|sec|secs|second|seconds|hr|hrs|hour|hours)',
      caseSensitive: false,
    ),
    // 「一直」形态（无数字也危险：「一直在刷」暗示了连续段）。
    RegExp(r'一直\s*(在|刷|看|玩)', caseSensitive: false),
    RegExp(r'\bstraight\b', caseSensitive: false),
  ];

  /// 摘要里是否含时长结论。
  static bool containsDurationClaim(String summary) {
    for (final RegExp p in patterns) {
      if (p.hasMatch(summary)) return true;
    }
    return false;
  }
}
