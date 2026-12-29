/// 会话窗口与原地替换操作（契约 `04` §4.7.4；`07` 对外接口表 `SessionWindow.apply`）。
///
/// 窗口是**消息流的本地投影**：条目按 `seq` 升序排，`seq` 是本会话日志里的事件号。
/// 折叠不追加到末尾，而是**原地替换**它覆盖的那一段——位置关系即时间关系（`04` §4.7.4）。
library;

/// 保留窗口：最近 25 轮原文（契约 `04` §4.7.1 四条边界）。
const int kKeepWindowTurns = 25;

/// 保留窗口：最近 10,000 字符原文（契约 `04` §4.7.1），按字符截断，不按轮数硬切。
const int kKeepWindowChars = 10000;

/// 条目种类闭集（契约 `04` §4.7.1 流程 / §4.7.6 digest 不是 episode）。
///
/// `digest` 是折叠产物：它的 `text` 是七段卡片，`lineage` 指向被它替换掉的原事件。
///
/// `intermediate` 是**工具调用之前说出口的过程正文**（W4 问题 C）：一轮里模型
/// 先说一句「我看看」再要工具，那句话是真实发生过的对话，必须与终态结论一样
/// 落库、一样能在重启后回放；它不属于终态结论，所以单独成一种。
abstract final class SessionEntryKind {
  static const String user = 'user';
  static const String assistant = 'assistant';
  static const String toolCall = 'toolCall';
  static const String toolResult = 'toolResult';
  static const String digest = 'digest';
  static const String intermediate = 'intermediate';

  static const Set<String> all = <String>{
    user,
    assistant,
    toolCall,
    toolResult,
    digest,
    intermediate,
  };
}

/// 窗口里的一条事件。
///
/// [lineage] 只在 `kind == digest` 时有值：它是这条 digest 覆盖掉的原始事件 `seq` 列表，
/// 也就是契约 `04` §4.7.4 要求的「血统指针」中可落在条目上的那一部分。
class SessionEntry {
  const SessionEntry({
    required this.seq,
    required this.role,
    required this.text,
    required this.kind,
    this.lineage,
    this.shadowedTokenCount,
  });

  /// 会话日志里的事件号。
  final int seq;

  /// 这条消息原来的角色（`user` / `assistant` / `tool` …）。卡片里方括号抄的就是它。
  final String role;

  /// 正文全文。
  final String text;

  /// 见 [SessionEntryKind]。
  final String kind;

  /// 血统指针：被这条 digest 替换掉的原事件 `seq`（升序）。
  final List<int>? lineage;

  /// 第三个血统指针（契约 `04` §4.7.4）：这次折叠替换掉多少 token。
  ///
  /// 仅在 `kind == digest` 时有值，是 `04` §4.7.4 的第三个血统指针
  /// `shadowedTokenCount`；非 digest 条目为 null。字段落地前写入的历史
  /// digest 也为 null，由 `SegmentDigest.fold` 的兼容路径兜底。
  final int? shadowedTokenCount;

  @override
  String toString() => 'SessionEntry(seq: $seq, kind: $kind, chars: ${text.length})';
}

/// 对窗口的一次替换操作（契约 `04` §4.7.4：`{op: "replace", startSeq, endSeq}`）。
///
/// 只支持 `replace`：折叠没有 `append` 形态——追加会让模型看到「原文还在、摘要另起一段」。
class SurfaceOp {
  const SurfaceOp.replace({
    required this.startSeq,
    required this.endSeq,
    required this.payload,
  }) : kind = replaceKind;

  /// 操作种类（当前闭集只有 `replace`）。
  static const String replaceKind = 'replace';

  final String kind;

  /// 被替换区间的首事件号（含）。
  final int startSeq;

  /// 被替换区间的末事件号（含）。
  final int endSeq;

  /// 替换后占住这一段的那一条（折叠场景下是 `kind == digest` 的条目）。
  final SessionEntry payload;
}

/// 按 `seq` 升序排的会话窗口。
///
/// 不变式（构造时校验，违反即抛）：`seq` 严格升序、无重复。
class SessionWindow {
  SessionWindow({required List<SessionEntry> entries})
    : _entries = List<SessionEntry>.of(entries, growable: true) {
    _assertAscending(_entries);
  }

  final List<SessionEntry> _entries;

  /// 只读视图。`apply` 之后它跟着变（视图是活视图，不是快照）。
  List<SessionEntry> get entries => _entries;

  int get length => _entries.length;

  bool get isEmpty => _entries.isEmpty;

  /// 所有条目正文的字符数之和（不含分隔符）。
  int get totalChars {
    int sum = 0;
    for (final SessionEntry entry in _entries) {
      sum += entry.text.length;
    }
    return sum;
  }

  /// 按事件号取条目；没有则 `null`。
  SessionEntry? bySeq(int seq) {
    final int index = indexOfSeq(seq);
    return index < 0 ? null : _entries[index];
  }

  /// 按事件号取下标；没有则 `-1`。
  int indexOfSeq(int seq) {
    int low = 0;
    int high = _entries.length - 1;
    while (low <= high) {
      final int mid = (low + high) >> 1;
      final int value = _entries[mid].seq;
      if (value == seq) return mid;
      if (value < seq) {
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return -1;
  }

  /// 原地替换 `[op.startSeq, op.endSeq]` 为 `op.payload`（契约 `04` §4.7.4）。
  ///
  /// 位置不变：payload 插在被替换段**原来的位置**，区间外的条目 seq 与内容逐项不变。
  /// 非法输入一律抛 [ArgumentError]，不静默吞：
  /// - `op.kind` 不是 `replace`；
  /// - `startSeq > endSeq`；
  /// - 区间端点不在窗口内；
  /// - `payload.seq` 落在区间之外（那会让窗口的 `seq` 序不再是位置序）。
  void apply(SurfaceOp op) {
    if (op.kind != SurfaceOp.replaceKind) {
      throw ArgumentError.value(op.kind, 'op.kind', '只支持 replace 操作');
    }
    if (op.startSeq > op.endSeq) {
      throw ArgumentError('区间非法：startSeq(${op.startSeq}) > endSeq(${op.endSeq})');
    }
    final int startIndex = indexOfSeq(op.startSeq);
    final int endIndex = indexOfSeq(op.endSeq);
    if (startIndex < 0 || endIndex < 0) {
      throw ArgumentError(
        '区间不在窗口内：[${op.startSeq}, ${op.endSeq}] 端点缺失或顺序与窗口不一致',
      );
    }
    if (op.payload.seq < op.startSeq || op.payload.seq > op.endSeq) {
      throw ArgumentError.value(
        op.payload.seq,
        'op.payload.seq',
        '换进来的条目 seq 必须落在被替换区间 [${op.startSeq}, ${op.endSeq}] 内',
      );
    }
    final int before = _entries.length;
    final int removed = endIndex - startIndex + 1;
    _entries.removeRange(startIndex, endIndex + 1);
    _entries.insert(startIndex, op.payload);
    assert(
      _entries.length == before - removed + 1,
      '替换后长度应等于 原长 − (endSeq − startSeq) + 1',
    );
    _assertAscending(_entries);
  }

  static void _assertAscending(List<SessionEntry> entries) {
    for (int index = 1; index < entries.length; index++) {
      if (entries[index].seq <= entries[index - 1].seq) {
        throw ArgumentError(
          '条目必须按 seq 严格升序：index $index 的 seq=${entries[index].seq} '
          '不大于上一条的 seq=${entries[index - 1].seq}',
        );
      }
    }
  }
}
