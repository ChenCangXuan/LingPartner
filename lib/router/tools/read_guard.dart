/// 读过才许改（契约 `12` §12.15；验收 T17、T18）。
///
/// 契约把实现落点写成本文件（§12.15.5「实现 `lib/router/tools/read_guard.dart`
/// （已读集合 + 校验，待建）」）。
///
/// ## 四条规则（§12.15.1 表原文）
///
/// | # | 规则 | 违反时的返回 |
/// |---|---|---|
/// | **W1** | **修改前必须读过该记录的全文。**「读过」= 本次会话调用过 `read(id)` 或 `query(full: true)` 且命中该 id。**读过一次即长期有效**，同一会话内不必重复读 | `must-read-first` |
/// | **W2** | **批量修改逐条校验。** 目标集合里每一条都必须在已读集合内；有一条没读过，**整个操作拒绝，不部分执行** | `must-read-first` + 未读 id 列表 |
/// | **W3** | **摘要不算读过。** `query` 默认返回摘要，**摘要不进已读集合**；只有 `read(id)` 或 `query(full: true)` 才进 | — |
/// | **W4** | **新增不校验。** `create` 没有「当前状态」可看，不需要先读 | — |
///
/// ## 为什么摘要不够改（§12.15.2 的依据）
///
/// 改一条任务要看清这些字段，而它们**全部不在摘要里**：
/// `parentTaskId`（挂到错的父）、`listId`/`listGroupId`（挪到错清单）、
/// `siblingOrder`（兄弟顺序错）、`recurrence`（循环规则被清掉）、
/// `plannedStart`/`plannedEnd`（时间语义错）、`checklist`（步骤丢失）、
/// `content`（正文被覆盖）。
///
/// > **只凭 id + 标题 + 摘要就动手改，改出来必然是错的。**
/// > 这不是保守，是字段数决定的。
///
/// ## 会话边界（§12.15.3）
///
/// 用户裁定原话：长会话里前面说范围时已经读过那批任务，
/// 改的时候可以不用再读一遍。落成 W1 的括号：
/// **已读集合按会话维护，跨轮次有效**。
///
/// > **会话结束清空已读集合。** 理由：跨会话的「我记得我读过」
/// > 是模型的错觉，不是事实。
///
/// ## 批量上限（§12.15.4）
///
/// **单次批量修改上限 100 条。** 理由不是性能，是**确认卡失效**：
/// 500 条的错误改法无法让用户在确认卡上审核（看不完），
/// 那确认这道闸门就等于没有。
library;

/// 读守卫的稳定错误码（§12.15.1 表）。
enum ReadGuardCode {
  /// 未读过就想改（W1）。
  mustReadFirst('must-read-first'),

  /// 批量超过上限（§12.15.4）。
  batchTooLarge('batch-too-large'),

  /// 通过。
  ok('ok');

  const ReadGuardCode(this.code);

  final String code;

  static const List<String> allCodes = <String>[
    'must-read-first',
    'batch-too-large',
    'ok',
  ];
}

/// 一次读守卫的裁决。
class ReadGuardVerdict {
  const ReadGuardVerdict({
    required this.code,
    this.unreadIds = const <String>[],
    this.wasBatch = false,
  });

  final ReadGuardCode code;

  /// 未读的 id 列表（**逐项列出**，供模型一次补齐）。
  final List<String> unreadIds;

  /// 这次裁决是否来自批量校验。
  ///
  /// **它是文案分叉的依据，不是装饰**：批量里只有 1 条未读时，
  /// 若复用单条文案「请先读取该记录后再修改」，用户看不出
  /// 「这是批量的 1 条、还是单条的那条」——而补齐动作是一样的，
  /// 但**回执形态**不同（批量必须列 id，单条不必）。
  final bool wasBatch;

  bool get allowed => code == ReadGuardCode.ok;

  /// 稳定的用户可见文案（§12.15.1 表的返回形态）。
  String get message {
    switch (code) {
      case ReadGuardCode.mustReadFirst:
        // **批量一律列 id**，即使只有 1 条未读（W2 原文：
        // 「附未读 id 列表」）。
        if (wasBatch) {
          return '目标中有 ${unreadIds.length} 条未读取'
              '（${unreadIds.join(', ')}），请先读取后再修改';
        }
        return '请先读取该记录后再修改';
      case ReadGuardCode.batchTooLarge:
        return '单次批量修改上限 100 条，请分批提交';
      case ReadGuardCode.ok:
        return '';
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code.code,
    if (unreadIds.isNotEmpty) 'unreadIds': unreadIds,
  };
}

/// 一次读操作的记录（**只有全文读才进已读集合**）。
class ReadReceipt {
  const ReadReceipt({
    required this.id,
    required this.isFull,
    required this.at,
  });

  final String id;

  /// 是否读的是全文（`read(id)` 或 `query(full: true)`）。
  ///
  /// **`false` 表示只拿到摘要——那不进已读集合**（W3）。
  final bool isFull;

  final DateTime at;
}

/// 读守卫（**按会话维护的已读集合**，§12.15）。
///
/// **它是写链之前的闸门**（§12.15.5）：
/// 先过 `must-read-first`，再进提案与确认。
/// 两条不冲突——写链管「要不要写、怎么确认」，
/// 读写纪律管「你知不知道自己改的是什么」。
class ReadGuard {
  ReadGuard({this.maxBatchSize = 100});

  /// 单次批量修改上限（§12.15.4 的 100）。
  ///
  /// **可配是为了测试**（把上限压到 3 而不是造 101 条）；
  /// 生产用默认值。改这个值必须同时改契约。
  final int maxBatchSize;

  /// 已读集合（**按会话维护，跨轮次有效**）。
  ///
  /// 只存**全文读过**的 id——摘要读的不进（W3）。
  final Set<String> _readIds = <String>{};

  /// 当前已读集合（只读快照）。
  Set<String> get readIds => Set<String>.unmodifiable(_readIds);

  /// 已读条数。
  int get readCount => _readIds.length;

  /// 记录一次读操作。
  ///
  /// **只有 [ReadReceipt.isFull] 为真才进已读集合**（W3 的可执行形式）。
  /// 摘要读被明确忽略——那正是「摘要不算读过」这条规则的落点。
  void recordRead(ReadReceipt receipt) {
    if (!receipt.isFull) return;
    _readIds.add(receipt.id);
  }

  /// 便捷入口：记一次 `read(id)`（全文）。
  void recordFullRead(String id) => _readIds.add(id);

  /// 便捷入口：记一次摘要查询（**不进已读集合**）。
  void recordSummaryQuery(Iterable<String> ids) {
    // **刻意的空操作**。它的存在是为了让调用方显式表达
    // 「我知道这是摘要读，不该进已读集合」，
    // 而不是「忘了 record」——后者与前者在代码里长得一样。
  }

  /// 该 id 是否已读。
  bool hasRead(String id) => _readIds.contains(id);

  /// 校验一次**单条修改**（W1）。
  ReadGuardVerdict checkSingle(String id) {
    if (_readIds.contains(id)) {
      return const ReadGuardVerdict(code: ReadGuardCode.ok);
    }
    return ReadGuardVerdict(
      code: ReadGuardCode.mustReadFirst,
      unreadIds: <String>[id],
    );
  }

  /// 校验一次**批量修改**（W2 + §12.15.4）。
  ///
  /// 顺序：**先查上限，再逐条查已读**。
  ///
  /// 顺序的理由：超限是「分批提交」的问题，未读是「先读再改」的问题。
  /// 若先报未读，用户补齐后还会撞上限——两次往返。
  /// 先报上限，用户分批后每批都能一次过。
  ///
  /// **有一条没读过就整批拒绝，不部分执行**（W2 原文）。
  ReadGuardVerdict checkBatch(List<String> ids) {
    if (ids.length > maxBatchSize) {
      return const ReadGuardVerdict(code: ReadGuardCode.batchTooLarge);
    }
    final List<String> unread = <String>[
      for (final String id in ids)
        if (!_readIds.contains(id)) id,
    ];
    if (unread.isEmpty) {
      return const ReadGuardVerdict(code: ReadGuardCode.ok);
    }
    return ReadGuardVerdict(
      code: ReadGuardCode.mustReadFirst,
      unreadIds: unread,
      wasBatch: true,
    );
  }

  /// 新增操作**不校验**（W4）。
  ///
  /// `create` 没有「当前状态」可看，不需要先读。
  /// 本方法恒返回 ok——它的存在是为了让「新增走另一条路径」
  /// 在代码里显式，而不是被调用方误用 [checkSingle] 拦下。
  ReadGuardVerdict checkCreate() =>
      const ReadGuardVerdict(code: ReadGuardCode.ok);

  /// 会话结束：**清空已读集合**（§12.15.3）。
  ///
  /// > 会话结束清空已读集合。理由：跨会话的「我记得我读过」
  /// > 是模型的错觉，不是事实。
  void endSession() => _readIds.clear();
}
