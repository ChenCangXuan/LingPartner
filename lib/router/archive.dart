/// 会话归档（契约 `04` §4.7.1、§4.7.2；`02` §2.15.2、§2.15.3；M12、RW-15）。
///
/// 三件事各管一段，不许互相越界：
/// - [ArchiveTrigger]：只判「该不该归档」。阈值 90%，但**比较对象是扣掉输出预留
///   与 headroom 之后的有效窗口**——直接拿原始窗口比会让 90% 挤爆真实可用空间
///   （§4.7.1 明示的失败模式）。
/// - [SessionArchive]：归档文档的强类型与两种渲染形态（可读文档 / episode
///   front-matter）。它是**引用节点，不是对话副本**（§2.15.3 末段）。
/// - [Archiver]：写入记忆体系 + 失败语义。失败不结束会话、继续累积、下一轮重试，
///   连续 3 次（待标定）才强制结束并记审计（§4.7.1 末段）。
///
/// 为什么归档不存逐轮原文（§4.7.2）：原文在引擎会话日志里，`session/page` 随时可
/// 回读；记忆层要的是可引用的结论。存第二份日志既撑爆窗口又让检索变模糊。
/// 这条纪律由 [SessionArchive.containsRawTranscript] 与体积上限双重强制，
/// 不靠「写的时候注意点」。
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_store.dart';
import 'recall.dart';

/// 稳定 ID 的生成口径。这里只管**记忆对象 ID**（`04` §4.1.3：26 位 Crockford
/// Base32 时间序 ID，引用链的稳定键）；归档**编号**是另一个东西，走
/// [SessionArchive.makeId]（`02` §2.15.3：时间戳前缀 + 序号，给人读、可 grep、
/// 可排序）。两者服务不同消费者，不是同一个字段的两种写法。
///
/// **与 ULID 的一处有意偏离**（lead 裁定 1，2026-11-02）：后 16 位不是纯随机段，
/// 而是「**单调序号 4 位 + 进程启动随机盐 12 位**」的混合。两半各解决一半问题：
/// - 纯序号（本函数的初版写法）：进程重启后序号归零，同毫秒同序号**必然撞 ID**；
/// - 纯随机（ULID）：同一次运行内两次生成同一逻辑对象会得到不同 ID，
///   「归档 ID 可从输入复现」这条断言物理上不成立。
/// 混合形态下 ID 是 `(时刻, 序号, 盐)` 的纯函数：同进程同输入可复现，
/// 跨进程因盐不同而不撞。盐可由 [timeSorted] 的 `salt:` 显式注入（测试与
/// 可携恢复用），省略时取 [processSalt]。
abstract final class StampedId {
  /// Crockford Base32：去掉 `I L O U`（避免 1/l/0/o 混淆与校验位歧义）。
  static const String alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  /// 时间段位数（48 bit 毫秒 → 10 位 base32，与 ULID 同形）。
  static const int timeDigits = 10;

  /// 序号段位数（20 bit：单进程内同一毫秒最多 1,048,575 个对象）。
  static const int sequenceDigits = 4;

  /// 进程盐段位数（60 bit）。
  static const int saltDigits = 12;

  /// 后段总位数（序号 + 盐），保持 §4.1.3 要求的 26 位形态。
  static const int tailDigits = sequenceDigits + saltDigits;

  /// 盐段可编码上界。
  static const int maxSalt = (1 << 60) - 1;

  /// 进程启动随机盐。它是**身份判别量**而不是判据输入：本文件所有阈值判定
  /// 仍只认显式入参（见 [ArchiveTrigger.evaluate]），不掺随机也不掺时钟。
  ///
  /// 取「随机源 ^ 进程启动微秒」两段混合：随机源负责跨进程差异，微秒兜住
  /// 随机数发生器退化时的下限。
  static final int processSalt = _deriveProcessSalt();

  /// episode 对象 ID（`ep-` + 26 位时间序）。
  static String episode(DateTime at, int sequence, {int? salt}) =>
      'ep-${timeSorted(at, sequence, salt: salt)}';

  /// 伙伴会话 ID（`ses-` + 26 位时间序）。
  static String session(DateTime at, int sequence, {int? salt}) =>
      'ses-${timeSorted(at, sequence, salt: salt)}';

  /// Worker 会话引用 ID（Worker 侧另有 id 空间，这里只做归一化前缀）。
  static String workerSession(DateTime at, int sequence, {int? salt}) =>
      'wks-${timeSorted(at, sequence, salt: salt)}';

  /// 26 位时间序 ID：前 10 位时刻（毫秒）、中 4 位序号、后 12 位进程盐。
  ///
  /// 三段任一溢出都**抛错而不是截断**：截断会让两个不同输入得到同一 ID，
  /// 而「ID 不复用」正是 §4.1.3 的第二条硬规则。
  static String timeSorted(DateTime at, int sequence, {int? salt}) {
    final int ms = at.toUtc().millisecondsSinceEpoch;
    final int s = salt ?? processSalt;
    if (ms < 0) {
      throw ArgumentError.value(at, 'at', 'epoch 之前无法编码时间段');
    }
    if (sequence < 0) {
      throw ArgumentError.value(sequence, 'sequence', '序号不得为负');
    }
    if (s < 0 || s > maxSalt) {
      throw ArgumentError.value(s, 'salt', '超出 $saltDigits 位盐段范围');
    }
    return _encode(ms, timeDigits) +
        _encode(sequence, sequenceDigits) +
        _encode(s, saltDigits);
  }

  /// 解析 [timeSorted] 的时刻段（用于校验「ID 里就带时间」这条可定位性）。
  static DateTime? timeOf(String id) {
    final int dash = id.lastIndexOf('-');
    if (dash < 0) return null;
    final String tail = id.substring(dash + 1);
    if (tail.length != timeDigits + tailDigits) return null;
    final int? ms = _decode(tail.substring(0, timeDigits));
    if (ms == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }

  /// 解析 ID 的序号段（[timeOf] 的孪生判据：ID 自带「第几号」）。
  static int? sequenceOf(String id) {
    final int? ms = _tailMs(id);
    if (ms == null) return null;
    return _decode(_tailOf(id)!.substring(timeDigits, timeDigits + sequenceDigits));
  }

  /// 解析 ID 的盐段（跨进程唯一性可核查的那一半）。
  static int? saltOf(String id) {
    if (_tailMs(id) == null) return null;
    return _decode(_tailOf(id)!.substring(timeDigits + sequenceDigits));
  }

  static String? _tailOf(String id) {
    final int dash = id.lastIndexOf('-');
    if (dash < 0) return null;
    final String tail = id.substring(dash + 1);
    return tail.length == timeDigits + tailDigits ? tail : null;
  }

  static int? _tailMs(String id) {
    final String? tail = _tailOf(id);
    if (tail == null) return null;
    return _decode(tail.substring(0, timeDigits));
  }

  static int _deriveProcessSalt() {
    final int noise = Random().nextInt(1 << 30);
    final int clock = DateTime.now().microsecondsSinceEpoch & maxSalt;
    return (noise ^ (clock << 6)) & maxSalt;
  }

  static String _encode(int value, int width) {
    final List<String> digits = <String>[];
    int v = value;
    for (int i = 0; i < width; i++) {
      digits.add(alphabet[v & 0x1F]);
      v >>= 5;
    }
    if (v != 0) {
      // 超出位数：高位溢出会让 ID 不再单调，宁可拒绝生成。
      throw ArgumentError.value(value, 'value', '超出 $width 位 base32');
    }
    return digits.reversed.join();
  }

  static int? _decode(String text) {
    int value = 0;
    for (final String ch in text.split('')) {
      final int index = alphabet.indexOf(ch.toUpperCase());
      if (index < 0) return null;
      value = value * 32 + index;
    }
    return value;
  }

  static String _pad(int value, int width) =>
      value.toString().padLeft(width, '0');
}

/// 时间的 ISO 8601 形态（§4.2.5 第 3 条：一律带时区，不写「昨天」「刚才」）。
abstract final class ArchiveTime {
  /// UTC 输出 `...Z`；本地时间输出 `+HH:mm` 偏移。
  ///
  /// 刻意不保留毫秒：归档文档里的时间是「事件边界」而不是「测量值」，
  /// 毫秒会让同一逻辑时刻在不同运行里渲染成不同字节。
  static String iso8601(DateTime at) {
    if (at.isUtc) {
      return '${at.toIso8601String().substring(0, 19)}Z';
    }
    final Duration offset = at.timeZoneOffset;
    final String sign = offset.isNegative ? '-' : '+';
    final Duration abs = offset.abs();
    final String base = at.toIso8601String().substring(0, 19);
    return '$base$sign${_two(abs.inHours)}:${_two(abs.inMinutes % 60)}';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}

/// 触发测量的输入（§4.7.1：上一轮 provider 返回的 usage 加本轮装填预算估算）。
///
/// 为什么做成一个对象而不是两个参数：这两个数**必须成对出现**。只带 provider usage
/// 会在本轮装填很大时漏判，只带估算会在上一轮已经很大时漏判，两者都是撑爆窗口。
class ContextMeasurement {
  const ContextMeasurement({
    required this.lastProviderUsageTokens,
    required this.thisRoundEstimatedTokens,
  });

  /// 上一轮 provider 返回的 usage（含 system prompt 与历史）。
  final int lastProviderUsageTokens;

  /// 本轮装填预算估算（常驻 + 召回 + 请求文本；口径见 `budget.dart`）。
  final int thisRoundEstimatedTokens;

  int get usedTokens => lastProviderUsageTokens + thisRoundEstimatedTokens;

  Map<String, Object?> toJson() => <String, Object?>{
    'lastProviderUsageTokens': lastProviderUsageTokens,
    'thisRoundEstimatedTokens': thisRoundEstimatedTokens,
    'usedTokens': usedTokens,
  };
}

/// 归档判定的参数集（阈值 / 预留 / headroom / 连续失败上限）。
///
/// 为什么做成一个 const 值对象而不是散落的四个入参：这四个数**必须成组换版**。
/// 标定阶段改阈值却忘了改 headroom，判据就会既不是 90% 也不是「扣完再比」，
/// 而这种错误在调用点上看不出来。集成层（`router_service.dart`）按
/// `const ArchivePolicy()` 消费本类。
class ArchivePolicy {
  const ArchivePolicy({
    this.thresholdRatio = ArchiveTrigger.defaultThresholdRatio,
    this.outputReserve = ArchiveTrigger.defaultOutputReserve,
    this.headroom = ArchiveTrigger.defaultHeadroom,
    this.maxConsecutiveFailures = ArchiveTrigger.defaultMaxConsecutiveFailures,
  });

  /// 触发阈值比例（§4.7.1 的 90%）。
  final double thresholdRatio;

  /// 输出预留 token（与 `ContractDefaults.outputReserve` 同值）。
  final int outputReserve;

  /// headroom token（与 `ContractDefaults.headroom` 同值）。
  final int headroom;

  /// 连续失败上限（§4.7.1「3 次，待标定」）。
  final int maxConsecutiveFailures;

  bool get isValid =>
      thresholdRatio > 0 &&
      thresholdRatio <= 1 &&
      maxConsecutiveFailures > 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'thresholdRatio': thresholdRatio,
    'outputReserve': outputReserve,
    'headroom': headroom,
    'maxConsecutiveFailures': maxConsecutiveFailures,
  };
}

/// 一次触发判定的完整结果（M12 的「触发日志」就是它的 [logLine]）。
class ArchiveDecision {
  const ArchiveDecision({
    required this.shouldArchive,
    required this.usedTokens,
    required this.contextWindow,
    required this.outputReserve,
    required this.headroom,
    required this.effectiveWindow,
    required this.thresholdTokens,
    required this.thresholdRatio,
    required this.rawRatio,
    required this.effectiveRatio,
    required this.reasonCode,
  });

  final bool shouldArchive;
  final int usedTokens;
  final int contextWindow;

  /// 显式入参：输出预留与 headroom。0 也是合法值，但必须由调用方写明。
  final int outputReserve;
  final int headroom;

  /// 有效窗口 = contextWindow − outputReserve − headroom。
  final int effectiveWindow;

  /// 触发阈值（有效窗口 × thresholdRatio，四舍五入）。
  final int thresholdTokens;
  final double thresholdRatio;

  /// 未扣预留的占用比（只用于对照，**不参与判定**）。
  final double rawRatio;

  /// 扣预留后的占用比（日志与审计用）。
  final double effectiveRatio;

  /// 稳定原因码：`triggered` / `below_threshold` / `no_effective_window` /
  /// `invalid_window`。
  final String reasonCode;

  /// 判定可核查：所有输入都可从日志反推。
  bool get isMeasured =>
      reasonCode != 'invalid_window' && reasonCode != 'no_effective_window';

  Map<String, Object?> toJson() => <String, Object?>{
    'shouldArchive': shouldArchive,
    'usedTokens': usedTokens,
    'contextWindow': contextWindow,
    'outputReserve': outputReserve,
    'headroom': headroom,
    'effectiveWindow': effectiveWindow,
    'thresholdTokens': thresholdTokens,
    'thresholdRatio': thresholdRatio,
    'rawRatio': _round(rawRatio),
    'effectiveRatio': _round(effectiveRatio),
    'reason': reasonCode,
  };

  /// 一行可 grep 的触发日志（不含任何对话正文——日志纪律 L1）。
  String logLine() =>
      'archive_trigger should=$shouldArchive used=$usedTokens '
      'window=$contextWindow reserve=$outputReserve headroom=$headroom '
      'effective=$effectiveWindow ratio=${_round(effectiveRatio)} '
      'threshold=${_round(thresholdRatio)} reason=$reasonCode';

  static double _round(double value) => (value * 10000).roundToDouble() / 10000;
}

/// 归档触发判定。**纯静态**：不读时钟、不持状态，一切来自入参。
///
/// 为什么是静态而不是实例：判据不携带任何配置（配置在 [ArchivePolicy] 里），
/// 造一个只为存配置的对象会让「同一个阈值被两个实例持有」成为可能。
abstract final class ArchiveTrigger {
  /// 契约阈值 90%（§4.7.1、§2.15.2）。写成常量而不是硬编码在比较里，
  /// 是因为标定阶段要能改一个数就改对全部判据。
  static const double defaultThresholdRatio = 0.9;

  /// 默认输出预留 token。数值与集成层 `ContractDefaults.outputReserve` 一致
  /// （`04` §4.7.1 要求先扣它）。**不 import 那个文件**：判据层反向依赖
  /// 装配层会让两者互相牵住，重复一个常数比牵住更好。
  static const int defaultOutputReserve = 8192;

  /// 默认 headroom token（同上，与 `ContractDefaults.headroom` 一致）。
  static const int defaultHeadroom = 4096;

  /// 连续失败上限（§4.7.1「3 次，待标定」）。
  static const int defaultMaxConsecutiveFailures = 3;

  /// 判定：**先扣预留与 headroom，再比阈值**。
  ///
  /// 若先用原始窗口比，`outputReserve` 与 `headroom` 就成了装饰性参数——
  /// 而真实事故正是 90% 原始占用把输出挤没（§4.7.1 括号里点名的失败模式）。
  ///
  /// [outputReserve] / [headroom] 省略时取 [ArchivePolicy] 里的值
  /// （默认即 [defaultOutputReserve] / [defaultHeadroom]）。这里刻意用
  /// 「可空 + 回落 policy」而不是两个字面默认值：否则调过 policy 预留的调用方
  /// 省略入参时会被静默忽略，判据就不是它声称的那条了。
  static ArchiveDecision evaluate({
    required ArchivePolicy policy,
    required int usedTokens,
    required int contextWindow,
    int? outputReserve,
    int? headroom,
  }) {
    final int reserve = outputReserve ?? policy.outputReserve;
    final int slack = headroom ?? policy.headroom;
    final int effective = contextWindow - reserve - slack;
    final double rawRatio = contextWindow <= 0 ? 0 : usedTokens / contextWindow;
    final double thresholdRatio = policy.thresholdRatio;

    // 窗口本身不可用：配置错误，**不因此结束会话**（那会让一个坏配置毁掉对话）。
    if (contextWindow <= 0) {
      return ArchiveDecision(
        shouldArchive: false,
        usedTokens: usedTokens,
        contextWindow: contextWindow,
        outputReserve: reserve,
        headroom: slack,
        effectiveWindow: effective,
        thresholdTokens: 0,
        thresholdRatio: thresholdRatio,
        rawRatio: rawRatio,
        effectiveRatio: 0,
        reasonCode: 'invalid_window',
      );
    }

    // 预留吃满整个窗口：没有任何装填空间，任何用量都算溢出。
    if (effective <= 0) {
      return ArchiveDecision(
        shouldArchive: usedTokens > 0,
        usedTokens: usedTokens,
        contextWindow: contextWindow,
        outputReserve: reserve,
        headroom: slack,
        effectiveWindow: effective,
        thresholdTokens: 0,
        thresholdRatio: thresholdRatio,
        rawRatio: rawRatio,
        effectiveRatio: usedTokens > 0 ? 1 : 0,
        reasonCode: 'no_effective_window',
      );
    }

    final int threshold = (effective * thresholdRatio).round();
    final bool should = usedTokens >= threshold;
    return ArchiveDecision(
      shouldArchive: should,
      usedTokens: usedTokens,
      contextWindow: contextWindow,
      outputReserve: reserve,
      headroom: slack,
      effectiveWindow: effective,
      thresholdTokens: threshold,
      thresholdRatio: thresholdRatio,
      rawRatio: rawRatio,
      effectiveRatio: usedTokens / effective,
      reasonCode: should ? 'triggered' : 'below_threshold',
    );
  }

  /// 按 §4.7.1 的测量口径判定（上一轮 provider usage + 本轮装填估算成对给出）。
  static ArchiveDecision evaluateMeasurement({
    required ArchivePolicy policy,
    required ContextMeasurement measurement,
    required int contextWindow,
    int? outputReserve,
    int? headroom,
  }) => evaluate(
    policy: policy,
    usedTokens: measurement.usedTokens,
    contextWindow: contextWindow,
    outputReserve: outputReserve,
    headroom: headroom,
  );
}

/// 「本轮做了什么」的一条：一次 Worker 派发与其结果（§2.15.3 第 3 行）。
class ArchiveWorkEntry {
  const ArchiveWorkEntry({
    required this.workerSessionId,
    required this.assigned,
    required this.outcome,
    this.detail = '',
    this.artifactIds = const <String>[],
  });

  /// Worker 会话 ID（同时是「关联 id」的一员，供链式召回逐跳展开）。
  final String workerSessionId;

  /// 派了什么（一句话，不是对话原文）。
  final String assigned;

  /// 结果如何。闭集见 [ArchiveWorkOutcome]。
  final ArchiveWorkOutcome outcome;

  /// 结论性描述（可为空）。上限 [noteLimit]。
  final String detail;

  /// 产物引用：文件 / 任务 / 记录 / 计划的 ID（§4.7.1「产物引用」）。
  final List<String> artifactIds;

  /// 单条文字上限（待标定）。超限说明条目正在退化成逐轮记录，由
  /// [SessionArchive.contentDefects] 拒绝。
  static const int noteLimit = 200;

  bool get isUnfinished => outcome == ArchiveWorkOutcome.running;

  String render() {
    final StringBuffer out = StringBuffer()
      ..write('- [`$workerSessionId`] 派单：$assigned')
      ..write('；结果：${outcome.wire}');
    if (detail.isNotEmpty) out.write('；结论：$detail');
    if (artifactIds.isNotEmpty) {
      out.write('；产物：${artifactIds.map((String id) => '`$id`').join('、')}');
    }
    return out.toString();
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'workerSessionId': workerSessionId,
    'assigned': assigned,
    'outcome': outcome.wire,
    if (detail.isNotEmpty) 'detail': detail,
    'artifactIds': artifactIds,
  };
}

/// Worker 派发结果的闭集（§2.15.3「结果如何」）。
enum ArchiveWorkOutcome {
  done('done'),
  failed('failed'),
  running('running'),
  canceled('canceled');

  const ArchiveWorkOutcome(this.wire);

  final String wire;

  static ArchiveWorkOutcome? tryParse(Object? value) {
    if (value is! String) return null;
    for (final ArchiveWorkOutcome o in values) {
      if (o.wire == value) return o;
    }
    return null;
  }
}

/// 「未结事项」的一条（§2.15.3 第 4 行：open ask / 在跑的 Worker / 没答的话）。
class ArchiveOpenItem {
  const ArchiveOpenItem({
    required this.kind,
    required this.detail,
    this.relatedId,
  });

  final ArchiveOpenKind kind;
  final String detail;

  /// 关联 ID（可空）。有 ID 才谈得上「未来召回到它还能展开」。
  final String? relatedId;

  static const int noteLimit = 200;

  String render() {
    final String id = relatedId == null ? '' : '（关联：`$relatedId`）';
    return '- ${kind.wire}：$detail$id';
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.wire,
    'detail': detail,
    if (relatedId != null) 'relatedId': relatedId,
  };
}

/// 未结事项的形态闭集。B4 的「有未结事项」判据与此同源。
enum ArchiveOpenKind {
  openAsk('open-ask'),
  runningWorker('running-worker'),
  unreadReport('unread-report'),
  unansweredTurn('unanswered-turn');

  const ArchiveOpenKind(this.wire);

  final String wire;

  static ArchiveOpenKind? tryParse(Object? value) {
    if (value is! String) return null;
    for (final ArchiveOpenKind k in values) {
      if (k.wire == value) return k;
    }
    return null;
  }
}

/// 一份会话归档文档（§2.15.3 的最小结构 + §4.7.1 的 episode 产物）。
///
/// **它是引用节点，不是副本**：正文只有「做了什么 + 结论 + 产物引用」，
/// 每个条目都带可解析 ID；要全文按 `sources` / `relatedIds` 逐跳读。
class SessionArchive {
  const SessionArchive({
    required this.id,
    required this.episodeId,
    required this.personaKey,
    required this.generation,
    required this.startedAt,
    required this.endedAt,
    required this.summary,
    required this.conclusion,
    required this.salience,
    required this.sourceMemoryIds,
    this.didWhat = const <ArchiveWorkEntry>[],
    this.openItems = const <ArchiveOpenItem>[],
    this.relatedIds = const <String>[],
    this.trigger,
  });

  /// 归档编号（时间戳前缀 + 序号，由 [SessionArchive.makeId] 生成）。
  final String id;

  /// 记忆对象 ID（`ep-` 前缀，§4.1.3 形态）。编号与对象 ID 分开是因为
  /// 编号给人看、对象 ID 给引用链用，两者生命周期不同。
  final String episodeId;

  final String personaKey;

  /// 被结束的会话代际。
  final int generation;

  final DateTime startedAt;
  final DateTime endedAt;

  /// episode 摘要。上限 [summaryLimit]（= §4.2.3 第 3 项的 200 字符）。
  final String summary;

  /// 结论（一句话）。§4.7.2 要求摘要自带定位信息，结论是其中「结论」那一半。
  final String conclusion;

  /// 显著度 0..1（episode 必填，§4.2.2）。
  final double salience;

  /// `sources`（即 sourceMemoryIds）：本归档依赖的记忆对象 / 会话 / 事件 ID。
  final List<String> sourceMemoryIds;

  final List<ArchiveWorkEntry> didWhat;
  final List<ArchiveOpenItem> openItems;

  /// 关联 ID（Worker session id、任务/记录/文件引用等），供链式召回展开。
  final List<String> relatedIds;

  /// 触发判定快照（可空）。带上它，「为什么这时归档」在半年后仍可复核。
  final ArchiveDecision? trigger;

  /// 归档编号：时间戳前缀 + 序号（§2.15.3「编号」行的字面实现）。
  ///
  /// 形态 `<prefix>-<yyyyMMddHHmmss>-<序号 4 位>`，例如 `arch-20261102171903-0001`。
  /// 三点保证「稳定可引用」：
  /// - 纯函数，同一 `(now, sequence, prefix)` 永远得到同一个串（可复现）；
  /// - 含时刻，可 grep 也可按时间排序；
  /// - 序号补齐宽度，字符串序与数值序一致。
  static String makeId({
    required DateTime now,
    required int sequence,
    String prefix = 'arch',
  }) {
    if (prefix.isEmpty) {
      throw ArgumentError.value(prefix, 'prefix', '不得为空');
    }
    if (sequence < 0) {
      throw ArgumentError.value(sequence, 'sequence', '不得为负');
    }
    final String stamp = <String>[
      StampedId._pad(now.year, 4),
      StampedId._pad(now.month, 2),
      StampedId._pad(now.day, 2),
      StampedId._pad(now.hour, 2),
      StampedId._pad(now.minute, 2),
      StampedId._pad(now.second, 2),
    ].join();
    return '$prefix-$stamp-${StampedId._pad(sequence, 4)}';
  }

  /// episode `summary` 上限（§4.2.2）。
  static const int summaryLimit = 200;

  /// 归档正文上限（字符，待标定）。
  ///
  /// 这条是「不存完整对话原文」的**体积侧**约束：逐轮原文一定长，
  /// 引用节点一定短。形态判据 [containsRawTranscript] 抓不住的漏网由这里兜住。
  static const int maxBodyChars = 4000;

  /// episode 默认落盘路径（相对 persona 根，jail 白名单内两层）。
  String get episodePath => 'episodes/$episodeId.md';

  /// 全部内联 ID（链式召回的第二构件：内联关联 ID）。
  List<String> get inlineIds => <String>[
    ...sourceMemoryIds,
    ...relatedIds,
    for (final ArchiveWorkEntry e in didWhat) e.workerSessionId,
    for (final ArchiveWorkEntry e in didWhat) ...e.artifactIds,
    for (final ArchiveOpenItem i in openItems)
      if (i.relatedId != null) i.relatedId!,
  ];

  /// 去重后的内联 ID（保持首次出现顺序，确定性）。
  List<String> get uniqueInlineIds {
    final List<String> out = <String>[];
    for (final String id in inlineIds) {
      if (id.isEmpty) continue;
      if (!out.contains(id)) out.add(id);
    }
    return out;
  }

  bool get hasUnfinishedWork =>
      openItems.isNotEmpty || didWhat.any((ArchiveWorkEntry e) => e.isUnfinished);

  // ---------------------------------------------------------------------------
  // 内容纪律的可执行判据
  // ---------------------------------------------------------------------------

  /// 逐轮对话原文的形态判据（§4.7.2 的构造约束）。
  ///
  /// 三条任一命中即判「含原文」：
  /// 1. 出现 >= 2 行**行首角色前缀**（`用户:` / `助手:` / `user:` / `worker:` …）；
  /// 2. 出现 >= 2 行**轮次编号**（`第 3 轮` / `round 2` / `turn 7` / `[轮次 5]`）；
  /// 3. 角色前缀与轮次编号各至少一行——这是逐轮转录的确证形态。
  ///
  /// 为什么取 2 而不是 1：归档正文里引用一句「用户：把第 4 章写完」是合法的
  /// 结论表述；只有成片的轮次才说明它在复制对话。
  static bool containsRawTranscript(String text) {
    if (text.isEmpty) return false;
    int roleHits = 0;
    int roundHits = 0;
    for (final String line in text.split('\n')) {
      if (_roleLinePattern.hasMatch(line)) roleHits++;
      if (_roundLinePattern.hasMatch(line)) roundHits++;
    }
    return roleHits >= 2 || roundHits >= 2 || (roleHits >= 1 && roundHits >= 1);
  }

  static final RegExp _roleLinePattern = RegExp(
    r'^\s*(用户|助手|人类|伙伴|人工|user|human|assistant|router|worker)\s*[:：]',
    caseSensitive: false,
  );

  static final RegExp _roundLinePattern = RegExp(
    r'^\s*[\[(（]?\s*(第\s*\d+\s*轮|轮次\s*\d+|turn\s*\d+|round\s*\d+)',
    caseSensitive: false,
  );

  /// 内容缺陷清单（稳定码）。空列表 = 可写。
  ///
  /// 为什么返回清单而不抛异常：调用方（[Archiver] 与测试）需要断言
  /// 「是哪一条拒的」，抛异常只能拿到第一条且不可枚举。
  List<String> contentDefects() {
    final List<String> defects = <String>[];
    if (id.isEmpty) defects.add('id_empty');
    if (episodeId.isEmpty) defects.add('episode_id_empty');
    if (personaKey.isEmpty) defects.add('persona_key_empty');
    if (summary.trim().isEmpty) {
      defects.add('summary_empty');
    } else if (summary.length > summaryLimit) {
      defects.add('summary_too_long:${summary.length}');
    }
    if (conclusion.trim().isEmpty) defects.add('conclusion_empty');
    if (salience < 0 || salience > 1) {
      defects.add('salience_range:$salience');
    }
    if (endedAt.isBefore(startedAt)) defects.add('time_range_reversed');
    if (sourceMemoryIds.isEmpty) defects.add('sources_empty');

    // §4.7.2 的定位信息：摘要必须带时间锚点与至少一个对象 ID。
    if (!_hasTimeAnchor(summary)) defects.add('summary_missing_time_anchor');
    if (!_referencesAnyId(summary, <String>[episodeId, ...uniqueInlineIds])) {
      defects.add('summary_missing_object_ref');
    }

    for (int i = 0; i < didWhat.length; i++) {
      final ArchiveWorkEntry e = didWhat[i];
      if (e.workerSessionId.isEmpty) defects.add('work_missing_session_id:$i');
      if (e.assigned.trim().isEmpty) defects.add('work_assigned_empty:$i');
      if (e.assigned.length > ArchiveWorkEntry.noteLimit) {
        defects.add('work_assigned_over_limit:$i');
      }
      if (e.detail.length > ArchiveWorkEntry.noteLimit) {
        defects.add('work_detail_over_limit:$i');
      }
    }
    for (int i = 0; i < openItems.length; i++) {
      final ArchiveOpenItem item = openItems[i];
      if (item.detail.trim().isEmpty) defects.add('open_detail_empty:$i');
      if (item.detail.length > ArchiveOpenItem.noteLimit) {
        defects.add('open_detail_over_limit:$i');
      }
    }

    final String body = toMarkdown();
    if (containsRawTranscript(body)) defects.add('raw_transcript');
    if (body.length > maxBodyChars) defects.add('body_over_limit:${body.length}');
    return defects;
  }

  bool get isWritable => contentDefects().isEmpty;

  static bool _hasTimeAnchor(String text) => RegExp(
    r'(19|20)\d{2}[-/]\d{1,2}|\d{1,2}:\d{2}',
  ).hasMatch(text);

  static bool _referencesAnyId(String text, List<String> ids) {
    for (final String id in ids) {
      if (id.isNotEmpty && text.contains(id)) return true;
    }
    return false;
  }

  // ---------------------------------------------------------------------------
  // 渲染
  // ---------------------------------------------------------------------------

  /// 归档文档正文（§2.15.3 的四段结构）。
  ///
  /// 段落顺序固定：`做了什么 + 结论` 在最前，因为 §4.2.5 第 1 条要求
  /// 「展开时先读第一段，且第一段不能是过程叙述」。
  String toMarkdown() {
    final StringBuffer out = StringBuffer('# 会话归档 $id\n\n');
    out
      ..writeln('- 编号：$id')
      ..writeln('- 记忆对象：$episodeId')
      ..writeln('- persona：$personaKey')
      ..writeln('- 代际：$generation')
      ..writeln(
        '- 时间范围：${ArchiveTime.iso8601(startedAt)} → '
        '${ArchiveTime.iso8601(endedAt)}',
      );
    final ArchiveDecision? t = trigger;
    if (t != null) {
      out.writeln(
        '- 触发：有效窗口占用 ${(t.effectiveRatio * 100).toStringAsFixed(1)}%'
        '（阈值 ${(t.thresholdRatio * 100).toStringAsFixed(0)}%，'
        'used=${t.usedTokens} effective=${t.effectiveWindow}）',
      );
    }

    out.writeln('\n## 做了什么与结论\n');
    if (didWhat.isEmpty) {
      out.writeln('- （本轮无 Worker 派发）');
    } else {
      for (final ArchiveWorkEntry entry in didWhat) {
        out.writeln(entry.render());
      }
    }
    out.writeln('\n结论：$conclusion');

    out.writeln('\n## 未结事项\n');
    if (openItems.isEmpty) {
      out.writeln('- （无未结事项）');
    } else {
      for (final ArchiveOpenItem item in openItems) {
        out.writeln(item.render());
      }
    }

    out.writeln('\n## 关联 id\n');
    final List<String> ids = uniqueInlineIds;
    if (ids.isEmpty) {
      out.writeln('- （无）');
    } else {
      for (final String id in ids) {
        out.writeln('- $id');
      }
    }
    out.writeln(
      '\n> 本文档是引用节点，不是对话副本：逐轮原文不在记忆层，'
      '按上述 id 经 `session/page` 与心智对象读取逐跳展开。',
    );
    return out.toString();
  }

  /// episode front-matter 的**内容字段**（§4.7.1 要求的五个字段 + §4.2.2 闭集）。
  ///
  /// 不含 `revision` / `updated_at` / `persona_key`——那三个是写入时才定的
  /// （revision 取决于磁盘当前值）。分开是为了让「内容」与「写入态」可各自断言。
  Map<String, Object?> toEpisodeFrontMatter() => <String, Object?>{
    'id': episodeId,
    'type': 'episode',
    'summary': summary,
    'sources': List<String>.unmodifiable(uniqueInlineIds.isEmpty
        ? sourceMemoryIds
        : <String>[...sourceMemoryIds, ..._nonObjectRefs]),
    'confidence': null,
    'status': 'active',
    'backing_mode': 'retiring',
    'occurred_at': ArchiveTime.iso8601(endedAt),
    'salience': salience,
  };

  /// 写入形态：内容字段 + 身份/审计字段。[revision] 必须等于磁盘当前 + 1。
  Map<String, Object?> episodeFrontMatterForWrite({
    required int revision,
    required DateTime updatedAt,
  }) => <String, Object?>{
    ...toEpisodeFrontMatter(),
    'persona_key': personaKey,
    'revision': revision,
    'updated_at': ArchiveTime.iso8601(updatedAt),
  };

  /// `sources` 里除心智对象 ID 之外的**带前缀引用**（`session:` / `task:` …）。
  ///
  /// 单独抽出来是因为校验器按前缀分流解析（§4.2.3 第 5 项），
  /// 而 relatedIds 中的纯 ID 已经在 sourceMemoryIds 里出现过，不重复列。
  List<String> get _nonObjectRefs {
    final List<String> out = <String>[];
    for (final String id in relatedIds) {
      if (id.contains(':') && !out.contains(id)) out.add(id);
    }
    for (final ArchiveWorkEntry e in didWhat) {
      for (final String a in e.artifactIds) {
        if (a.contains(':') && !out.contains(a)) out.add(a);
      }
    }
    return out;
  }

  /// 转成召回候选（M12 的「归档可被链式召回引用」由此直接可测）。
  ///
  /// 默认 [withBody] = false：归档进召回的是「ID + summary」的 stub 形态，
  /// 正文只在被提升或按 id 展开时进入（§4.7.3）。
  RecallCandidate toRecallCandidate({
    required double relevance,
    DateTime? updatedAt,
    bool withBody = false,
  }) => RecallCandidate(
    id: episodeId,
    summary: summary,
    relevance: relevance,
    updatedAt: updatedAt ?? endedAt,
    salience: salience,
    kind: 'episode',
    occurredAt: endedAt,
    sources: uniqueInlineIds,
    fullText: withBody ? toMarkdown() : null,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'episodeId': episodeId,
    'personaKey': personaKey,
    'generation': generation,
    'startedAt': ArchiveTime.iso8601(startedAt),
    'endedAt': ArchiveTime.iso8601(endedAt),
    'summary': summary,
    'conclusion': conclusion,
    'salience': salience,
    'sources': sourceMemoryIds,
    'didWhat': didWhat.map((ArchiveWorkEntry e) => e.toJson()).toList(),
    'openItems': openItems.map((ArchiveOpenItem i) => i.toJson()).toList(),
    'relatedIds': relatedIds,
    if (trigger != null) 'trigger': trigger!.toJson(),
  };

  /// 由内容字段算出的短摘要（供「同一内容两次渲染逐字节相同」断言）。
  String contentDigest() =>
      sha256.convert(utf8.encode(toMarkdown())).toString().substring(0, 16);
}

/// 归档 salience 的确定性默认算法。
///
/// 契约把「salience 由模型给还是确定性算」列为待标定（`04` §开放项），
/// 但没给它「可以先不产生」的选项——一个从不被赋值的加权字段会变成装饰。
/// 这里给一个可解释、可测的下界：未结事项最重（它影响下一轮行为），
/// 其次是产物与派发的 Worker 数。模型可以在标定后覆写。
abstract final class ArchiveSalience {
  static const double base = 0.4;
  static const double perOpenItem = 0.1;
  static const double perWorker = 0.05;
  static const double perArtifact = 0.05;

  static double estimate({
    int openItemCount = 0,
    int workerCount = 0,
    int artifactCount = 0,
  }) {
    final double raw = base +
        perOpenItem * openItemCount +
        perWorker * workerCount +
        perArtifact * artifactCount;
    final double clamped = raw.clamp(0.0, 1.0);
    return (clamped * 100).roundToDouble() / 100;
  }
}

/// 一条归档审计记录（§4.7.1 末段「记审计」；§4.9.2 的字段子集）。
///
/// 只记稳定标识：episode ID、错误码、失败计数。**不记正文、不记路径细节**
/// （`09` 证据纪律：日志里不得出现用户正文）。
class ArchiveAuditRecord {
  const ArchiveAuditRecord({
    required this.at,
    required this.code,
    required this.episodeId,
    required this.consecutiveFailures,
    this.errorWire,
    this.detail = '',
    this.path,
    this.revision,
  });

  final DateTime at;

  /// `archived` / `write_failed` / `forced_end` / `content_rejected`。
  final String code;
  final String episodeId;
  final int consecutiveFailures;

  /// 记忆层的拒绝码 wire 形态（`memory-invalid` 等）；内容拒写时为空。
  final String? errorWire;

  /// 稳定短标识（如 `raw_transcript`、`baseline_stale`）。
  final String detail;
  final String? path;
  final int? revision;

  Map<String, Object?> toJson() => <String, Object?>{
    'at': ArchiveTime.iso8601(at),
    'code': code,
    'episodeId': episodeId,
    'failures': consecutiveFailures,
    if (errorWire != null) 'error': errorWire,
    if (detail.isNotEmpty) 'detail': detail,
    if (path != null) 'path': path,
    if (revision != null) 'revision': revision,
  };

  String toLine() =>
      '${ArchiveTime.iso8601(at)} | $code | ep=$episodeId | '
      'failures=$consecutiveFailures'
      '${errorWire == null ? '' : ' | error=$errorWire'}'
      '${detail.isEmpty ? '' : ' | detail=$detail'}'
      '${path == null ? '' : ' | path=$path'}'
      '${revision == null ? '' : ' | rev=$revision'}';
}

/// 一次归档写入的结果（§4.7.1 三条路径的判定输出）。
class ArchiveWriteOutcome {
  const ArchiveWriteOutcome({
    required this.archived,
    required this.endSession,
    required this.reasonCode,
    required this.consecutiveFailures,
    required this.episodeId,
    this.defects = const <String>[],
    this.errorWire,
    this.path,
    this.revision,
    this.write,
  });

  /// 归档文档是否已写入记忆体系。
  final bool archived;

  /// **是否结束当前会话代际**。这是契约的关键分歧点：
  /// 成功 → 结束；失败且未到上限 → 不结束、继续累积；达上限 → 强制结束。
  final bool endSession;

  /// 稳定原因码：`archived` / `deferred:<wire>` / `forced_end:<wire>` /
  /// `content_rejected:<defect>`。
  final String reasonCode;

  final int consecutiveFailures;
  final String episodeId;

  /// 内容缺陷（仅 `content_rejected` 时非空）。
  final List<String> defects;

  /// 记忆层拒绝码（仅写失败时非空）。
  final String? errorWire;
  final String? path;
  final int? revision;
  final MemoryWriteResult? write;

  bool get failed => !archived;

  Map<String, Object?> toJson() => <String, Object?>{
    'archived': archived,
    'endSession': endSession,
    'reason': reasonCode,
    'failures': consecutiveFailures,
    'episodeId': episodeId,
    if (defects.isNotEmpty) 'defects': defects,
    if (errorWire != null) 'error': errorWire,
    if (path != null) 'path': path,
    if (revision != null) 'revision': revision,
  };
}

/// 归档写入器：把 [SessionArchive] 作为 episode 写进记忆体系。
///
/// 三条失败语义（§4.7.1 末段）逐条落地：
/// 1. 写失败 → **不结束会话**（[ArchiveWriteOutcome.endSession] = false），
///    计数 +1，下一轮由调用方重试；
/// 2. 连续 [maxConsecutiveFailures] 次 → 强制结束并记审计（避免无限重试撑爆窗口）；
/// 3. 成功 → 计数归零、结束会话。
///
/// 内容不合规（含原文 / 摘要过长 / 缺定位信息）**不消耗记忆层写入**：
/// 它在落盘前就被拒，返回 `content_rejected` 且同样计入失败次数——
/// 否则一个永久不合规的归档会让会话无限累积。
class Archiver {
  Archiver({
    required this.store,
    required this.personaKey,
    this.policy = const ArchivePolicy(),
    this.actorKind = 'system',
    this.contextResolver = _defaultContextResolver,
    this.auditSink,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       assert(
         policy.maxConsecutiveFailures > 0,
         '强制结束阈值必须为正',
       );

  final MemoryStore store;
  final String personaKey;

  /// 判定与重试参数（阈值、预留、headroom、连续失败上限）单点来源。
  final ArchivePolicy policy;

  /// 连续失败上限（取自 [policy]；§4.7.1「3 次，待标定」）。
  int get maxConsecutiveFailures => policy.maxConsecutiveFailures;

  /// journal 的 actor（§4.9.2 闭集：归档是系统写入）。
  final String actorKind;

  /// `sources` 可解析性的声明来源（校验器第 5 项要求「已知」而不是「像样」）。
  ///
  /// 默认返回空集 = 任何 sources 都解析不到 → 拒写。这是刻意的 fail-closed：
  /// 「归档写进去了」不等于「引用链成立」，必须由调用方声明哪些对象存在。
  final MemoryValidationContextExtra Function(SessionArchive archive)
  contextResolver;

  /// 审计出口（由壳侧接到 journal/观察层；不接时只留内存清单）。
  final void Function(ArchiveAuditRecord record)? auditSink;

  final DateTime Function() _clock;

  int _consecutiveFailures = 0;
  final List<ArchiveAuditRecord> _audit = <ArchiveAuditRecord>[];

  int get consecutiveFailures => _consecutiveFailures;

  /// 本次运行内的审计清单（测试断言用；生产走 [auditSink]）。
  List<ArchiveAuditRecord> get auditTrail =>
      List<ArchiveAuditRecord>.unmodifiable(_audit);

  bool get reachedFailureLimit => _consecutiveFailures >= maxConsecutiveFailures;

  /// 归档成功后的重置由调用方显式做（会话已经结束，计数器本该归零）。
  void resetFailures() => _consecutiveFailures = 0;

  static MemoryValidationContextExtra _defaultContextResolver(
    SessionArchive archive,
  ) => const MemoryValidationContextExtra();

  /// 写一份归档。不抛异常：失败以 [ArchiveWriteOutcome] 返回，由 Router 循环处置。
  Future<ArchiveWriteOutcome> archive(SessionArchive document) async {
    if (document.personaKey != personaKey) {
      // persona 串了会写到别人的目录树里——jail 也会拒，但这里先给出更准的原因。
      return _fail(
        document,
        reason: 'content_rejected:persona_mismatch',
        detail: 'persona_mismatch',
      );
    }

    final List<String> defects = document.contentDefects();
    if (defects.isNotEmpty) {
      return _fail(
        document,
        reason: 'content_rejected:${defects.first}',
        detail: defects.first,
        defects: defects,
      );
    }

    final String path = document.episodePath;
    final int diskRevision = await _diskRevision(path);
    final Map<String, Object?> frontMatter = document.episodeFrontMatterForWrite(
      revision: diskRevision + 1,
      updatedAt: _clock(),
    );

    try {
      final MemoryWriteResult result = await store.write(
        personaKey: personaKey,
        relativePath: path,
        frontMatter: frontMatter,
        body: document.toMarkdown(),
        existingRevision: diskRevision,
        extra: contextResolver(document),
        actorKind: actorKind,
        // note 只放稳定标识：会话正文与路径细节都不进 journal（日志纪律 L1）。
        note: 'session_archive gen=${document.generation}',
      );
      _consecutiveFailures = 0;
      final ArchiveAuditRecord record = ArchiveAuditRecord(
        at: _clock(),
        code: 'archived',
        episodeId: document.episodeId,
        consecutiveFailures: 0,
        path: result.path,
        revision: result.revision,
      );
      _emit(record);
      return ArchiveWriteOutcome(
        archived: true,
        endSession: true,
        reasonCode: 'archived',
        consecutiveFailures: 0,
        episodeId: document.episodeId,
        path: result.path,
        revision: result.revision,
        write: result,
      );
    } on MemoryWriteException catch (error) {
      return _writeFailure(document, error);
    } catch (error) {
      // 非契约异常（文件系统被外部破坏等）按 unavailable 处置：可重试，不结束会话。
      return _writeFailure(
        document,
        MemoryWriteException(
          MemoryErrorCode.unavailable,
          detail: 'unexpected_${error.runtimeType}',
        ),
      );
    }
  }

  ArchiveWriteOutcome _writeFailure(
    SessionArchive document,
    MemoryWriteException error,
  ) {
    _consecutiveFailures++;
    final bool forced = _consecutiveFailures >= maxConsecutiveFailures;
    final ArchiveAuditRecord record = ArchiveAuditRecord(
      at: _clock(),
      code: forced ? 'forced_end' : 'write_failed',
      episodeId: document.episodeId,
      consecutiveFailures: _consecutiveFailures,
      errorWire: error.code.wire,
      detail: error.detail,
      path: document.episodePath,
    );
    _emit(record);
    return ArchiveWriteOutcome(
      archived: false,
      // 契约的分歧点：失败不结束会话，只有连续失败到上限才强制结束。
      endSession: forced,
      reasonCode: forced
          ? 'forced_end:${error.code.wire}'
          : 'deferred:${error.code.wire}',
      consecutiveFailures: _consecutiveFailures,
      episodeId: document.episodeId,
      errorWire: error.code.wire,
      path: document.episodePath,
    );
  }

  ArchiveWriteOutcome _fail(
    SessionArchive document, {
    required String reason,
    required String detail,
    List<String> defects = const <String>[],
  }) {
    _consecutiveFailures++;
    final bool forced = _consecutiveFailures >= maxConsecutiveFailures;
    _emit(
      ArchiveAuditRecord(
        at: _clock(),
        code: 'content_rejected',
        episodeId: document.episodeId,
        consecutiveFailures: _consecutiveFailures,
        detail: detail,
        path: document.episodePath,
      ),
    );
    return ArchiveWriteOutcome(
      archived: false,
      // 内容缺陷同样受「连续 3 次强制结束」保护：不合规的归档不该让会话一直滚。
      endSession: forced,
      reasonCode: forced ? 'forced_end:$detail' : reason,
      consecutiveFailures: _consecutiveFailures,
      episodeId: document.episodeId,
      defects: defects,
      path: document.episodePath,
    );
  }

  void _emit(ArchiveAuditRecord record) {
    _audit.add(record);
    auditSink?.call(record);
  }

  /// 磁盘当前 revision：不存在 0，存在但读不懂 -1（让 store 按冲突拒写）。
  Future<int> _diskRevision(String path) async {
    final String? raw = await store.readRaw(personaKey, path);
    if (raw == null) return 0;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    return doc?.revision ?? -1;
  }
}
