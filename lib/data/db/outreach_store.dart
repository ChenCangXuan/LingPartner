/// 触达两表的读写口（契约 `07` §7.7.2、§7.7.3；V41、V22）。
///
/// ## 这个文件补的是什么
///
/// `outreach` / `outreach_effects` 两张表在 `outreach_tables.dart` 里已经冻结，
/// 判据（五态闭集、三族闭集、`business_changed` 必须有回执引用）全部落在
/// `customConstraints`。但**表定义不等于读写口**：在那之前 `lib/` 里
/// 没有任何一行代码往这两张表写过东西，也没有任何一行读过——
/// 「待决意图」因此只存在于契约文字里。本文件是那唯一的读写口。
///
/// ## 三条纪律
///
/// 1. **写前校验，非法值抛稳定错，不静默丢**。
///    表的 `CHECK` 是最后一道墙，不是第一道：数据库报错的形态是
///    `SqliteException(2011)`，正文里带着被拒绝的值——把它透到日志
///    等于把用户正文写进日志（`09` 证据纪律）。所以三族闭集
///    **在 Dart 侧先拦一次**，抛 [OutreachValueFailure]，错误码稳定、不含正文。
/// 2. **`dismissed` 不是状态**。划掉只写 `outreach_effects.shown_receipt`，
///    **绝不碰 `outreach.state`**（§7.7.1：划掉不等于已读、同意或任务完成，
///    不删除待决项）。本类提供的 `markResolved` / `markCancelled` 只给
///    「意图本身不再有效」的调用方用，投递成功、被划掉都不算。
/// 3. **抑制不写状态**。被仲裁抑制的 item 保持 `pending`，
///    `expires_at` 原样不动（§7.13.3、`12` §12.5 的「挂起、结算后恢复」）。
///    所以本类**没有** `markSuppressed` 这种方法——不是漏了，是有这个方法
///    就等于允许把「晚几分钟」写成「处理过了」。
///
/// ## 一行效果记录 = 一次触达
///
/// `outreach_effects.id` 取 **`outreachId` 本身**（表注释：「一行是一次触达的
/// 完整效果记录」，三族各一列）。展示、回应、效果都更新同一行，
/// 于是「这条触达展示过没有」「用户回应了什么」「业务变没变」
/// 永远在一条记录上对齐，不需要 join、也不会出现两条互相矛盾的历史。
library;

import 'package:drift/drift.dart';

import '../outreach/outreach_values.dart';
import 'databases.dart';

/// 闭集值非法时的**稳定错误**（含码，不含正文）。
///
/// 为什么不复用 `DomainFailure`（`lib/router/tools/domain_ports.dart`）：
/// 那个类型属于 Router 工具面，数据层反向引用工具面会让依赖方向倒过来。
/// 形态一致（`code` + 可选 `detail`），归属各归各层。
final class OutreachValueFailure implements Exception {
  const OutreachValueFailure(this.code, [this.detail]);

  /// 稳定码，形如 `bad_shown_receipt`、`business_changed_needs_receipt_ref`。
  final String code;

  /// 机器可读补充。**不装用户正文**（值本身是闭集外的裸字符串，
  /// 长度截断后入码，日志里可复盘但不含文案）。
  final String? detail;

  @override
  String toString() => detail == null ? code : '$code:$detail';
}

/// `outreach.state` 的五态闭集（与表的 `CHECK` 逐字一致）。
abstract final class OutreachStates {
  static const String pending = 'pending';
  static const String snoozed = 'snoozed';
  static const String resolved = 'resolved';
  static const String expired = 'expired';
  static const String cancelled = 'cancelled';

  static const Set<String> all = <String>{
    pending,
    snoozed,
    resolved,
    expired,
    cancelled,
  };
}

/// 第一族：展示回执闭集（§7.7.2）。
abstract final class OutreachShownReceipts {
  static const String shown = 'shown';
  static const String expanded = 'expanded';

  /// **只写在这一族里**——它不是待决状态（§7.7.1）。
  static const String dismissed = 'dismissed';
  static const String unreadMarked = 'unread_marked';

  static const Set<String> all = <String>{
    shown,
    expanded,
    dismissed,
    unreadMarked,
  };
}

/// 第二族：用户回应闭集（§7.7.2）。
abstract final class OutreachUserResponses {
  static const String none = 'none';
  static const String replyText = 'reply_text';
  static const String snooze = 'snooze';
  static const String dismiss = 'dismiss';

  /// `action:<key>` 前缀形式：族只有五类，具体键由业务给。
  static const String actionPrefix = 'action:';

  static const Set<String> fixed = <String>{
    none,
    replyText,
    snooze,
    dismiss,
  };

  static bool isValid(String value) =>
      fixed.contains(value) ||
      (value.startsWith(actionPrefix) && value.length > actionPrefix.length);
}

/// 第三族：效果闭集（§7.7.2）。
abstract final class OutreachOutcomes {
  static const String businessChanged = 'business_changed';
  static const String noChange = 'no_change';

  /// 「不知道」有合法位置，实现才不会把不知道硬编成没变。
  static const String unknown = 'unknown';

  static const Set<String> all = <String>{
    businessChanged,
    noChange,
    unknown,
  };
}

/// 触达两表的仓储（**唯一写入口**，§7.7.3）。
class OutreachStore {
  OutreachStore({required this.db, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase db;
  final DateTime Function() _clock;

  DateTime get _now => _clock();

  // =======================================================================
  // 待决意图（`outreach`）
  // =======================================================================

  /// 落一条待决意图（状态 `pending`）。
  ///
  /// **幂等**：同一 `id` 重复插入不报错也不产生第二行——
  /// 调用方是 Router/观察窗口的补发路径，重放是同一条意图而不是新意图。
  /// 已存在时只更新文案与 `occurrence_at`，**不动 `state` 与 `first_pending_at`**
  /// （把已 `resolved` 的意图复活成 pending 是错的；寿命也不能被重写拉长）。
  Future<void> insertPending(OutreachItem item) {
    final DateTime now = _now;
    if (item.expiresAt != null &&
        item.expiresAt!.isBefore(item.firstPendingAt)) {
      throw const OutreachValueFailure(
        'expires_before_first_pending',
        'CHECK (expires_at >= first_pending_at) 会被拒',
      );
    }
    return db.transaction(() async {
      final OutreachData? existing = await (db.select(
        db.outreach,
      )..where((o) => o.id.equals(item.id))).getSingleOrNull();
      if (existing != null) {
        await (db.update(
          db.outreach,
        )..where((o) => o.id.equals(item.id))).write(
          OutreachCompanion(
            bodyText: Value<String>(item.text),
            occurrenceAt: Value<int>(
              item.occurrenceAt.millisecondsSinceEpoch,
            ),
            updatedAt: Value<int>(now.millisecondsSinceEpoch),
          ),
        );
        return;
      }
      await db.into(db.outreach).insert(
        OutreachCompanion.insert(
          id: item.id,
          kind: item.kind.wire,
          sourceId: item.sourceId,
          bodyText: Value<String>(item.text),
          state: OutreachStates.pending,
          occurrenceAt: item.occurrenceAt.millisecondsSinceEpoch,
          firstPendingAt: item.firstPendingAt.millisecondsSinceEpoch,
          expiresAt: Value<int?>(item.expiresAt?.millisecondsSinceEpoch),
          createdAt: now.millisecondsSinceEpoch,
          updatedAt: now.millisecondsSinceEpoch,
        ),
      );
    });
  }

  /// 取当前可参与仲裁的 pending item。
  ///
  /// 读之前先做**两次对账**（都在同一事务里，避免「读到刚过期的行」）：
  ///
  /// 1. `pending` 且 `expires_at <= now` → 置 `expired`（§8.10.2 闸门 4：
  ///    TTL 到点是**作废**，不是延后，所以要落状态）；
  /// 2. `snoozed` 且 `snoozed_until <= now` → 回 `pending`
  ///    （列注释「到点回到 pending 参与仲裁」，`12` §12.5 的「结算后恢复」）。
  ///
  /// **恢复时不碰 `expires_at`**：挂起不是重新计时，
  /// 否则一条永远过不了期的提醒会变成永久打扰。
  ///
  /// [onlyUnshown] 排除已有真实展示回执的条目，不改它们仍为 `pending` 的状态。
  Future<List<OutreachItem>> listPending({
    DateTime? now,
    bool onlyUnshown = false,
  }) async {
    final DateTime at = now ?? _now;
    final int millis = at.millisecondsSinceEpoch;
    await db.transaction(() async {
      // 1. TTL 到点作废（只动真过期的 pending 行）。
      await (db.update(
        db.outreach,
      )..where(
        (o) =>
            o.state.equals(OutreachStates.pending) &
            o.expiresAt.isSmallerOrEqualValue(millis),
      )).write(
        OutreachCompanion(
          state: const Value<String>(OutreachStates.expired),
          updatedAt: Value<int>(millis),
        ),
      );
      // 2. 挂起到点回到 pending（`expires_at` 原样保留，不重新计时）。
      await (db.update(
        db.outreach,
      )..where(
        (o) =>
            o.state.equals(OutreachStates.snoozed) &
            o.snoozedUntil.isSmallerOrEqualValue(millis),
      )).write(
        OutreachCompanion(
          state: const Value<String>(OutreachStates.pending),
          snoozedUntil: const Value<int?>(null),
          updatedAt: Value<int>(millis),
        ),
      );
    });
    final List<OutreachData> rows = await (db.select(
      db.outreach,
    )..where((o) => o.state.equals(OutreachStates.pending))).get();
    final Set<String> shown = <String>{};
    if (onlyUnshown && rows.isNotEmpty) {
      final effects =
          await (db.select(db.outreachEffects)..where(
                (e) =>
                    e.id.isIn(rows.map((row) => row.id)) &
                    e.shownAt.isNotNull(),
              ))
              .get();
      shown.addAll(effects.map((effect) => effect.id));
    }
    final List<OutreachItem> out = <OutreachItem>[
      // 已过期的行在上面那次事务里就翻成 `expired` 了，这里读到的一定未到期；
      // `expires_at IS NULL`（永不过期）用 `equalsNullable` 表达。
      for (final OutreachData row in rows)
        if (!onlyUnshown || !shown.contains(row.id)) _toItem(row),
    ];
    out.sort(
      (OutreachItem a, OutreachItem b) => a.occurrenceAt.compareTo(
        b.occurrenceAt,
      ),
    );
    return out;
  }

  /// 按 id 取一条（不过滤状态——诊断与确认卡要用）。
  Future<OutreachItem?> findItem(String id) async {
    final OutreachData? row = await (db.select(
      db.outreach,
    )..where((o) => o.id.equals(id))).getSingleOrNull();
    return row == null ? null : _toItem(row);
  }

  /// 挂起到 [until]（`snooze` 动作的落点）。
  Future<void> markSnoozed(String id, DateTime until) => _setState(
    id,
    OutreachStates.snoozed,
    snoozedUntil: until.millisecondsSinceEpoch,
  );

  /// 意图已完成（用户真的处理了，或业务事实已变）。
  Future<void> markResolved(String id) => _setState(id, OutreachStates.resolved);

  /// 意图作废（被更强的触达取代、或用户明确取消任务）。
  Future<void> markCancelled(String id) =>
      _setState(id, OutreachStates.cancelled);

  /// TTL 到期作废（§8.10.2 闸门 4）。
  Future<void> markExpired(String id) => _setState(id, OutreachStates.expired);

  Future<void> _setState(
    String id,
    String state, {
    int? snoozedUntil,
  }) async {
    if (!OutreachStates.all.contains(state)) {
      throw OutreachValueFailure('bad_state', _clip(state));
    }
    await (db.update(
      db.outreach,
    )..where((o) => o.id.equals(id))).write(
      OutreachCompanion(
        state: Value<String>(state),
        snoozedUntil: snoozedUntil == null
            ? const Value<int?>.absent()
            : Value<int?>(snoozedUntil),
        updatedAt: Value<int>(_now.millisecondsSinceEpoch),
      ),
    );
  }

  OutreachItem _toItem(OutreachData row) {
    final OutreachKind? kind = OutreachKind.tryParse(row.kind);
    if (kind == null) {
      // 库里出现闭集外的 kind：抛稳定错，**不静默丢**——
      // 丢掉会让「一条意图凭空消失」变成查不出原因的现象。
      throw OutreachValueFailure('unknown_outreach_kind', _clip(row.kind));
    }
    return OutreachItem(
      id: row.id,
      kind: kind,
      sourceId: row.sourceId,
      occurrenceAt: DateTime.fromMillisecondsSinceEpoch(row.occurrenceAt),
      firstPendingAt: DateTime.fromMillisecondsSinceEpoch(row.firstPendingAt),
      expiresAt: row.expiresAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row.expiresAt!),
      text: row.bodyText,
    );
  }

  // =======================================================================
  // 三族效果记录（`outreach_effects`）
  // =======================================================================

  /// 记一次展示（第一族）。
  ///
  /// [receipt] 必须是四值之一；[surface] 必须是五个面 wire 之一。
  /// **这一笔不改 `outreach.state`**（§7.7.1）。
  Future<void> recordShown({
    required String outreachId,
    required String surface,
    required String receipt,
  }) async {
    _requireShownReceipt(receipt);
    _requireSurface(surface);
    final int now = _now.millisecondsSinceEpoch;
    final OutreachEffect? existing = await _effectOf(outreachId);
    if (existing == null) {
      await db.into(db.outreachEffects).insert(
        OutreachEffectsCompanion.insert(
          id: outreachId,
          outreachId: outreachId,
          shownReceipt: receipt,
          shownSurface: Value<String?>(surface),
          shownAt: Value<int?>(now),
          userResponse: OutreachUserResponses.none,
          outcome: OutreachOutcomes.unknown,
          createdAt: now,
        ),
      );
      return;
    }
    await (db.update(
      db.outreachEffects,
    )..where((e) => e.id.equals(outreachId))).write(
      OutreachEffectsCompanion(
        shownReceipt: Value<String>(receipt),
        shownSurface: Value<String?>(surface),
        shownAt: Value<int?>(now),
      ),
    );
  }

  /// 记一次用户回应（第二族）。
  ///
  /// `snooze` 之外**不改待决状态**：回应是事实，处置由调用方决定。
  Future<void> recordResponse({
    required String outreachId,
    required String response,
  }) async {
    if (!OutreachUserResponses.isValid(response)) {
      throw OutreachValueFailure('bad_user_response', _clip(response));
    }
    final int now = _now.millisecondsSinceEpoch;
    final OutreachEffect? existing = await _effectOf(outreachId);
    if (existing == null) {
      // 没有展示回执就没有「回应」的载体——但用户可能对一条没弹过的意图
      // 说话（比如在完整页里直接回应任务）。这里落一行 `unread_marked`
      // 会造假（凭空声称展示过），所以如实建行：展示族留 `none` 不合法
      // （闭集里没有 `none`），**结论是拒绝写入**，让调用方先记展示。
      throw const OutreachValueFailure(
        'response_without_shown',
        '必须先 recordShown 才能记回应：展示族没有「从未展示」这个值，'
        '补一个就是造回执。',
      );
    }
    await (db.update(
      db.outreachEffects,
    )..where((e) => e.id.equals(outreachId))).write(
      OutreachEffectsCompanion(
        userResponse: Value<String>(response),
        respondedAt: Value<int?>(now),
      ),
    );
  }

  /// 记一次效果（第三族）。
  ///
  /// **`business_changed` 必须带 [receiptRef]**——这是表的 `CHECK`，
  /// 但拦住它的责任在写之前：让 SQLite 报错等于把一条「变了」的空口
  /// 断言变成一次异常栈，而调用方本来在拿返回值做介入效果评估。
  Future<void> recordOutcome({
    required String outreachId,
    required String outcome,
    String? receiptRef,
  }) async {
    if (!OutreachOutcomes.all.contains(outcome)) {
      throw OutreachValueFailure('bad_outcome', _clip(outcome));
    }
    if (outcome == OutreachOutcomes.businessChanged && receiptRef == null) {
      throw const OutreachValueFailure(
        'business_changed_needs_receipt_ref',
        'CHECK (outcome != business_changed OR outcome_receipt_ref IS NOT NULL)',
      );
    }
    final int now = _now.millisecondsSinceEpoch;
    final OutreachEffect? existing = await _effectOf(outreachId);
    if (existing == null) {
      // 与 `recordResponse` 同一条纪律：**效果不能先于展示存在**。
      // 这里若补建一行，就必须给 `shown_receipt` 编一个值——
      // 而那是造回执（把「没弹过」写成「弹过」），
      // 介入效果评估的输入从此不可信。
      throw const OutreachValueFailure(
        'outcome_without_shown',
        '必须先 recordShown 才能记效果：展示族没有「从未展示」这个值。',
      );
    }
    await (db.update(
      db.outreachEffects,
    )..where((e) => e.id.equals(outreachId))).write(
      OutreachEffectsCompanion(
        outcome: Value<String>(outcome),
        outcomeReceiptRef: Value<String?>(receiptRef),
        observedAt: Value<int?>(now),
      ),
    );
  }

  /// 观察侧的唯一回填动作（§8.10.5）：提醒后回到任务 App 的时长差。
  ///
  /// 放在这里是因为 §7.7.3 规定三族**必须经同一服务写**，
  /// 观察侧不得绕过本类直接 UPDATE（那样「唯一写入口」就成了空话）。
  Future<void> recordBehaviorDelta({
    required String outreachId,
    required int deltaMilli,
  }) async {
    await (db.update(
      db.outreachEffects,
    )..where((e) => e.id.equals(outreachId))).write(
      OutreachEffectsCompanion(
        behaviorDeltaMilli: Value<int?>(deltaMilli),
        observedAt: Value<int?>(_now.millisecondsSinceEpoch),
      ),
    );
  }

  /// 最近一次展示时刻（静默窗的真源，§7.13.3 抑制判据第 3 条）。
  ///
  /// 为什么要落库而不是内存：静默窗要跨进程重启成立，
  /// 否则「杀 App 再打开」就等于把 N 分钟的打扰间隔清零。
  Future<DateTime?> lastShownAt() async {
    final QueryRow? row = await (db.customSelect(
      'SELECT MAX(shown_at) AS last_at FROM outreach_effects '
      'WHERE shown_at IS NOT NULL',
    )).getSingleOrNull();
    final Object? raw = row?.data['last_at'];
    if (raw is! int) return null;
    return DateTime.fromMillisecondsSinceEpoch(raw);
  }

  /// 某条意图是否已经有过展示回执（NT2：已 shown 不再双发）。
  Future<bool> hasShown(String outreachId) async {
    final OutreachEffect? effect = await _effectOf(outreachId);
    return effect?.shownAt != null;
  }

  /// 自 [since] 起**真的显示过**几条主动触达（§8.10.2 闸门 1：预算）。
  ///
  /// ## 为什么数 `outreach_effects.shown_at` 而不是 `outreach` 行数
  ///
  /// 预算的语义是「用户被打扰了几次」。三个候选数字里只有一个是这个意思：
  ///
  /// | 数字 | 含义 | 能不能当预算 |
  /// |---|---|---|
  /// | `outreach` 表行数 | 生成过几条候选 | **不能**：候选可能全部被抑制 |
  /// | 投递调用次数 | 尝试投递几次 | **不能**：投递失败（无信道）不该占预算 |
  /// | `outreach_effects.shown_at` 非空 | 真的显示在用户眼前几次 | **能** |
  ///
  /// 用错会让「预算」变成「生产配额」或「重试配额」，两种都偏离契约本意。
  ///
  /// ## 为什么是「自 since 起」而不是「本自然窗口内」
  ///
  /// 自然窗口（整点/整日）需要知道窗口边界定义，而契约只说「单位时间」
  /// 没给边界（§8.10.2 原文「数值待标定」）。滑动窗口（「过去 1 小时内」）
  /// 不依赖边界定义，且对用户更公平——不会因为恰好在整点前后各发一次
  /// 就被算成两次。
  Future<int> shownCountSince(DateTime since) async {
    final QueryRow? row = await (db.customSelect(
      'SELECT COUNT(*) AS n FROM outreach_effects '
      'WHERE shown_at IS NOT NULL AND shown_at >= ?',
      variables: <Variable<Object>>[
        Variable<int>(since.millisecondsSinceEpoch),
      ],
    )).getSingleOrNull();
    final Object? raw = row?.data['n'];
    return raw is int ? raw : 0;
  }

  Future<OutreachEffect?> _effectOf(String outreachId) =>
      (db.select(
        db.outreachEffects,
      )..where((e) => e.id.equals(outreachId))).getSingleOrNull();

  void _requireShownReceipt(String receipt) {
    if (!OutreachShownReceipts.all.contains(receipt)) {
      throw OutreachValueFailure('bad_shown_receipt', _clip(receipt));
    }
  }

  void _requireSurface(String surface) {
    final bool known = OutreachSurface.values.any(
      (OutreachSurface s) => s.wire == surface,
    );
    if (!known) {
      throw OutreachValueFailure('bad_shown_surface', _clip(surface));
    }
  }

  /// 闭集外的值只截断回显，不整段入日志。
  static String _clip(String value) =>
      value.length <= 24 ? value : '${value.substring(0, 24)}…';
}
