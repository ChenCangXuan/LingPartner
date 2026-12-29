/// 时间序 ID 生成（契约 `04` §4.1.4）。
///
/// ## 为什么在 data 层另写一份
///
/// 契约指定的生成器是 `lib/router/archive.dart::StampedId`，但 `lib/data/**`
/// 目前零 import `lib/router/**`，而分层纪律要求数据层不反向依赖路由层
/// （`docs/spec/00-总纲.md` §0.4.2 的方向限制）。episode 与人物表都由数据层
/// 自己落盘，所以这里复刻同一套编码：同样的字母表、同样的位宽（10 + 4 + 12 = 26），
/// 保证两处产出的 ID 在形态上不可区分。
///
/// 差异只有一处：本类不提供 `timeOf` / `saltOf` 这类反解，因为数据层没有
/// 反解需求；需要反解的地方仍在 `lib/router/archive.dart`。
///
/// ## 前缀口径
///
/// 契约 §4.1.4 写 `<前缀>-<26 位>`，§4.6.1 写 `person: 前缀 + 26 位`——两处
/// 分隔符不一致。实现统一取 `-`（与既有 `ep-` / `ses-` / `wks-` 一致），
/// 理由与登记见 `AgentTasks/2026/1112_M3_施工/契约缺口清单.md` 的 G2。
library;

import 'dart:math';

abstract final class StampedIds {
  /// Crockford Base32：去掉 I / L / O / U，避免手抄时与 1 / 0 混淆。
  static const String alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  static const int timeDigits = 10; // 48 位毫秒，约到公元 10889 年
  static const int sequenceDigits = 4; // 20 位序列
  static const int saltDigits = 12; // 60 位进程盐
  static const int _maxSalt = (1 << 60) - 1;

  static final int _processSalt = _deriveProcessSalt();

  /// 同毫秒内自增序列。
  ///
  /// 只靠进程盐不够：盐在进程内是常量，同一毫秒里连写两条（同一天两个人名、
  /// 或 episode 与其引到的人）就会产出**完全相同**的 ID，第二次插入撞主键。
  /// 盐负责跨进程分开，序列负责进程内同毫秒分开，两者缺一不可。
  static int _lastMs = -1;
  static int _sequence = 0;

  static int _nextSequence(int ms) {
    if (ms == _lastMs) {
      _sequence++;
    } else {
      _lastMs = ms;
      _sequence = 0;
    }
    return _sequence;
  }

  /// episode ID：`ep-` + 26 位时间序。
  ///
  /// **确定性**：同一时刻 + 同一盐必得同一个 ID。episode 的幂等键是
  /// `(personaKey, period.start)`，ID 必须能由日期反推，所以这里不吃自增序列。
  static String episode(DateTime at, {int sequence = 0, int? salt}) =>
      'ep-${timeSorted(at, sequence, salt: salt)}';

  /// 由人格键稳定推导的盐（60 位掩码内的非负整数）。
  ///
  /// **算法不可改**：这是 FNV-1a 32 位取低 30 位掩码，episode 的存量编号
  /// 全由它决定——改一个字节，同一天同一个人的 episode 就会算出新 ID，
  /// 旧文件变成孤儿、幂等键失效。要换算法必须同时迁移存量文件。
  ///
  /// 由 `EpisodeStore` 的私有实现原样上移，行为逐位一致。
  static int saltForPersona(String personaKey) {
    int hash = 0x811c9dc5;
    for (final int unit in personaKey.codeUnits) {
      hash = (hash ^ unit) * 0x01000193 & 0x3fffffff;
    }
    return hash;
  }

  /// episode ID（按人格盐）：`ep-` + 26 位时间序。
  ///
  /// 序列固定为 0：episode 的幂等键是 `(personaKey, period.start)`，
  /// 编号必须能由「人格 + 日期」反推，所以这里**不吃自增序列**。
  /// 等价于 `episode(at, salt: saltForPersona(personaKey))`。
  static String episodeForPersona(String personaKey, DateTime at) =>
      'ep-${timeSorted(at, 0, salt: saltForPersona(personaKey))}';

  /// 人物表 ID：`person-` + 26 位时间序（分隔符口径见文件头 G2）。
  ///
  /// **非确定性**：同一毫秒内连写两个人物必须拿到两个不同 ID，所以序列由
  /// 生成器自增；人物行没有「由时间反推 ID」的需求。
  static String person(DateTime at, {int sequence = 0, int? salt}) =>
      'person-${timeSorted(at, sequence == 0 ? _nextSequence(at.millisecondsSinceEpoch) : sequence, salt: salt)}';

  /// 三段拼接：时间 + 序列 + 盐。任一段越界**抛错不截断**——
  /// 截断会静默产出重复 ID，而 ID 一旦重复，引用图就再也修不回来。
  static String timeSorted(DateTime at, int sequence, {int? salt}) {
    final int ms = at.millisecondsSinceEpoch;
    // 本方法保持纯函数：序列由调用方（如 person）决定，便于按日期反推 ID。
    final int seq = sequence;
    final int s = salt ?? _processSalt;
    if (ms < 0) {
      throw ArgumentError.value(ms, 'at', '时间不能早于 1970-01-01');
    }
    if (seq < 0) {
      throw ArgumentError.value(seq, 'sequence', '序列号不能为负');
    }
    if (s < 0 || s > _maxSalt) {
      throw ArgumentError.value(s, 'salt', '盐超出 60 位');
    }
    return _encode(ms, timeDigits) +
        _encode(seq, sequenceDigits) +
        _encode(s, saltDigits);
  }

  static String _encode(int value, int width) {
    int rest = value;
    final List<int> digits = List<int>.filled(width, 0);
    for (int i = width - 1; i >= 0; i--) {
      digits[i] = rest & 0x1F;
      rest = rest >> 5;
    }
    if (rest != 0) {
      throw ArgumentError.value(value, 'value', '超出 $width 位 base32');
    }
    final StringBuffer out = StringBuffer();
    for (final int d in digits) {
      out.write(alphabet[d]);
    }
    return out.toString();
  }

  /// 进程盐：同一毫秒内的两次写入靠它分开。
  ///
  /// 不用时间做种子是刻意的——同一毫秒内取两次时间会拿到同一个值，
  /// 那样序列相同的两条 ID 就撞在一起。
  static int _deriveProcessSalt() {
    final Random random = Random();
    final int micros = DateTime.now().microsecondsSinceEpoch & 0x3FFFFFFF;
    return ((random.nextInt(1 << 30) << 6) ^ micros) & _maxSalt;
  }
}
