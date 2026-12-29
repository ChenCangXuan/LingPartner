/// 日历时间轴并发分列。
///
/// 同一列里时间重叠的任务块必须并排分列，否则后画的整块压住先画的块，
/// 标题与时间行互相叠字。只给开始时间的块按 [defaultMinDurationHours]
/// 参与重叠判定。
///
/// 规则：按开始时间升序（同时开始则结束晚的在前）排序；相邻重叠的块聚成
/// 一个簇（簇尾取簇内最大结束时间）；簇内贪心分列——找第一根「列尾不晚于
/// 本块开始」的列放进去，找不到就新开一列。簇内所有块统一按簇列数收窄。
class CalendarOverlapSlot {
  const CalendarOverlapSlot({
    required this.columnIndex,
    required this.columnCount,
  });

  /// 单列独占（无并发）时的默认值。
  static const CalendarOverlapSlot full = CalendarOverlapSlot(
    columnIndex: 0,
    columnCount: 1,
  );

  /// 簇内第几列（从 0 起）。
  final int columnIndex;

  /// 该簇一共分了几列。
  final int columnCount;

  /// 是否独占整列。
  bool get isFull => columnCount <= 1;
}

/// 并发分列计算入口。
class CalendarOverlapLayout {
  const CalendarOverlapLayout._();

  /// 最小占位时长（小时）：只有开始时间的块按此长度参与重叠判定。
  static const double defaultMinDurationHours = 0.34;

  /// 单项及两项保留拖拽和缩放。三日视图默认最多并排两项，
  /// 日视图按实际宽度传入 [maxColumns]，只汇总超过可读列数的时段。
  /// 真区间采用左闭右开，只有共同重叠的区间才合并，长任务不串联相邻会议。
  /// 无时长的点则按原卡片实际占位：密集的连续点合成同一入口。
  static List<
    ({List<int> members, double? start, double? end, CalendarOverlapSlot slot})
  >
  compact({
    required List<double?> starts,
    required List<double?> ends,
    required double minDurationHours,
    int maxColumns = 2,
  }) {
    assert(starts.length == ends.length);
    // 按原始分列判断每一段是否拥挤，避免一处密集让整天都折叠。
    final original = maxColumns > 2
        ? assign(starts: starts, ends: ends, minDurationHours: minDurationHours)
        : null;
    if (original != null &&
        original.every((slot) => slot.columnCount <= maxColumns)) {
      return [
        for (int i = 0; i < starts.length; i++)
          (members: [i], start: starts[i], end: ends[i], slot: original[i]),
      ];
    }
    final order = List.generate(starts.length, (i) => i)
      ..sort((a, b) {
        final byTime = (starts[a] ?? double.infinity).compareTo(
          starts[b] ?? double.infinity,
        );
        return byTime == 0 ? a.compareTo(b) : byTime;
      });
    bool point(int i) => ends[i] == null || ends[i]! <= starts[i]!;
    double edge(int i) => point(i) ? starts[i]! + minDurationHours : ends[i]!;
    final groups = <List<int>>[];
    final from = <double?>[];
    final until = <double?>[];
    for (int k = 0; k < order.length;) {
      final first = order[k];
      final start = starts[first];
      int j = k + 1;
      double? end = ends[first];
      if (start != null &&
          k + 2 < order.length &&
          (original == null || original[first].columnCount > maxColumns)) {
        var commonEnd = edge(first);
        var last = commonEnd;
        bool onlyPoints = point(first);
        while (j < order.length) {
          final i = order[j];
          final next = starts[i];
          if (next == null) break;
          // 先要求至少三项共同占位，后续点任务必须仍与前两项共同占位。
          final chain = onlyPoints && point(i) && j - k >= 3;
          if (next >= (chain ? edge(order[j - 2]) : commonEnd)) break;
          final e = edge(i);
          if (e < commonEnd) commonEnd = e;
          if (e > last) last = e;
          onlyPoints = onlyPoints && point(i);
          j++;
        }
        if (j - k < 3) {
          j = k + 1;
        } else {
          end = last < start + minDurationHours
              ? start + minDurationHours
              : last;
        }
      }
      groups.add(order.sublist(k, j));
      from.add(start);
      until.add(end);
      k = j;
    }
    final slots = assign(
      starts: from,
      ends: until,
      minDurationHours: minDurationHours,
    );
    return [
      for (int k = 0; k < groups.length; k++)
        (members: groups[k], start: from[k], end: until[k], slot: slots[k]),
    ];
  }

  /// 给一批块分配列位，返回与入参等长、同序的槽位列表。
  ///
  /// [starts] 为 null 的块不参与分列，直接拿独占整列。
  static List<CalendarOverlapSlot> assign({
    required List<double?> starts,
    required List<double?> ends,
    double minDurationHours = defaultMinDurationHours,
  }) {
    assert(starts.length == ends.length);
    final slots = List<CalendarOverlapSlot>.filled(
      starts.length,
      CalendarOverlapSlot.full,
    );
    final entries = <_SlotEntry>[];
    for (var i = 0; i < starts.length; i++) {
      final start = starts[i];
      if (start == null) continue;
      final rawEnd = ends[i];
      final end = (rawEnd == null || rawEnd <= start)
          ? start + minDurationHours
          : rawEnd;
      entries.add(_SlotEntry(index: i, start: start, end: end));
    }
    entries.sort((a, b) {
      final byStart = a.start.compareTo(b.start);
      if (byStart != 0) return byStart;
      return b.end.compareTo(a.end);
    });

    var cursor = 0;
    while (cursor < entries.length) {
      var clusterEnd = entries[cursor].end;
      var next = cursor + 1;
      while (next < entries.length && entries[next].start < clusterEnd) {
        if (entries[next].end > clusterEnd) clusterEnd = entries[next].end;
        next++;
      }
      final cluster = entries.sublist(cursor, next);
      final columnEnds = <double>[];
      final assigned = <int>[];
      for (final entry in cluster) {
        var column = columnEnds.indexWhere((tail) => tail <= entry.start);
        if (column < 0) {
          columnEnds.add(entry.end);
          column = columnEnds.length - 1;
        } else {
          columnEnds[column] = entry.end;
        }
        assigned.add(column);
      }
      final columnCount = columnEnds.length;
      for (var k = 0; k < cluster.length; k++) {
        slots[cluster[k].index] = CalendarOverlapSlot(
          columnIndex: assigned[k],
          columnCount: columnCount,
        );
      }
      cursor = next;
    }
    return slots;
  }
}

class _SlotEntry {
  const _SlotEntry({
    required this.index,
    required this.start,
    required this.end,
  });

  final int index;
  final double start;
  final double end;
}
