/// 通知事实的中转站（契约 `06` §6.3.3 通知三工具 + §6.3.4 拦截）。
///
/// ## 为什么事实在 Dart、监听在 Kotlin
///
/// `NotificationListenerService` 必须由原生实现（系统只认这个类），但它**不该**
/// 保存任何东西：原生侧一旦持有规则与历史，就会长出第二份状态，而两份状态
/// 的分歧表现为「拦截规则看着在、实际不生效」。所以分工是：
///
/// - Kotlin：收到通知 → 上行 `filterNotification`（同步拿回该不该拦）→ 上行
///   `onNotification`（事实）；通知被撤回 → 上行 `onNotificationRemoved`。
/// - Dart（本文件）：判定、计数、留存、查询。
///
/// 与 `08` §8.1 的分工同形：原生只做**取到**，判断与解释留在壳侧。
///
/// ## 留存策略
///
/// 有界环形缓冲（默认 500 条，按到达顺序）。**不落盘**：通知是高频、低价值、
/// 强时效的数据，写盘的成本（每次通知一次 I/O）高于它的用途（模型只看最近几十条）。
/// 重启丢历史是**已知取舍**，不是遗漏——真要跨重启分析，那是 `notification_stats`
/// 之外的另一个功能，不该由这个环形缓冲偷偷承担。
library;

import 'dart:async';

import 'intercept_rules.dart';

/// 一条通知事实。
class PhoneNotificationRecord {
  PhoneNotificationRecord({
    required this.key,
    required this.notificationId,
    required this.app,
    required this.title,
    required this.text,
    required this.postedAt,
    this.filteredBy,
    this.ruleId,
    this.removed = false,
  });

  /// 系统侧的稳定键（`StatusBarNotification.getKey()`），撤回时用它定位。
  final String key;

  final String notificationId;

  /// 包名。
  final String app;

  final String title;
  final String text;

  /// ISO-8601 UTC。
  final String postedAt;

  /// 被哪条规则处理（`fold`/`highlight`/`drop`），未被规则命中为 null。
  String? filteredBy;

  String? ruleId;

  bool removed;

  Map<String, Object?> toJson() => <String, Object?>{
    'notificationId': notificationId,
    'app': app,
    'title': title,
    'text': text,
    'postedAt': postedAt,
    if (filteredBy != null) 'filteredBy': filteredBy,
    if (ruleId != null) 'ruleId': ruleId,
  };
}

/// 中转站。
class PhoneNotificationHub {
  PhoneNotificationHub({
    required InterceptRuleStore rules,
    this.capacity = 500,
    DateTime Function()? clock,
  }) : _rules = rules,
       _clock = clock ?? (() => DateTime.now().toUtc());

  final InterceptRuleStore _rules;

  /// 环形缓冲上限。
  final int capacity;

  final DateTime Function() _clock;

  final List<PhoneNotificationRecord> _records = <PhoneNotificationRecord>[];
  final Map<String, PhoneNotificationRecord> _byKey =
      <String, PhoneNotificationRecord>{};

  /// Kotlin 上行：判定一条通知该怎么处理（**同步**，因为要在显示前决定）。
  ///
  /// 返回 `{action: fold|highlight|drop|allow, ruleId?: ...}`。
  /// 判定顺序：`allow` 优先（显式豁免不该被别的规则吃掉）→ 其余按 priority 降序取第一条命中。
  Map<String, Object?> filterNotification(Map<String, Object?> args) {
    final String app = _str(args['app']);
    final String title = _str(args['title']);
    final String text = _str(args['text']);
    final String haystack = '$title\n$text';

    final List<InterceptRule> rules = _rules.list();
    // allow 先判：它是「开口子」，被低优先级的 fold 覆盖就失去意义。
    for (final InterceptRule rule in rules) {
      if (!rule.usable || rule.action != RuleAction.allow) continue;
      if (!_applies(rule, app)) continue;
      final (RegExp?, String?) compiled = RegexGuard.compile(rule.pattern);
      final RegExp? regex = compiled.$1;
      if (regex == null) continue;
      if (regex.hasMatch(haystack)) {
        unawaited(_rules.recordHit(rule.ruleId));
        return <String, Object?>{'action': RuleAction.allow.wire, 'ruleId': rule.ruleId};
      }
    }

    for (final InterceptRule rule in rules) {
      if (!rule.usable || rule.action == RuleAction.allow) continue;
      if (!_applies(rule, app)) continue;
      final (RegExp?, String?) compiled = RegexGuard.compile(rule.pattern);
      final RegExp? regex = compiled.$1;
      if (regex == null) continue;
      if (!regex.hasMatch(haystack)) continue;
      // 运行期计时兜底：形状检查漏掉的灾难性回溯在这里暴露，命中即自动停用。
      if (!RegexGuard.matchWithinBudget(regex, haystack)) {
        unawaited(_rules.disable(rule.ruleId, 'slow-regex'));
        continue;
      }
      unawaited(_rules.recordHit(rule.ruleId));
      return <String, Object?>{
        'action': rule.action.wire,
        'ruleId': rule.ruleId,
      };
    }
    return <String, Object?>{'action': RuleAction.allow.wire};
  }

  static bool _applies(InterceptRule rule, String app) {
    final String? filter = rule.appFilter;
    if (filter == null || filter.isEmpty) return true;
    return filter == app;
  }

  /// Kotlin 上行：一条通知的事实。
  Future<void> ingest(Map<String, Object?> args) async {
    final String key = _str(args['key']);
    if (key.isEmpty) return;
    final String postedAt = _str(args['postedAt']).isEmpty
        ? _clock().toIso8601String()
        : _str(args['postedAt']);
    final PhoneNotificationRecord record = PhoneNotificationRecord(
      key: key,
      notificationId: _str(args['notificationId']).isEmpty
          ? key
          : _str(args['notificationId']),
      app: _str(args['app']),
      title: _str(args['title']),
      text: _str(args['text']),
      postedAt: postedAt,
      filteredBy: _str(args['filteredBy']).isEmpty ? null : _str(args['filteredBy']),
      ruleId: _str(args['ruleId']).isEmpty ? null : _str(args['ruleId']),
    );
    final PhoneNotificationRecord? previous = _byKey[key];
    if (previous != null) {
      // 同键重复上报：系统会因**内容更新**反复回调同一个键（下载进度、倒计时、
      // 同一会话的新消息）。只更规则标记不更文案，`notification_list` 会永远停在
      // 第一次上报的旧文字上——用户看到「正在下载 3%」，之后再也不会变。
      //
      // 位置也跟着动：`_records` 按到达顺序排、[list] 倒序取，末尾即最新。
      // 就地更新不挪位置，刚更新的那条会继续藏在列表深处，看起来像没更新。
      _records.remove(previous);
      final PhoneNotificationRecord refreshed = PhoneNotificationRecord(
        key: key,
        notificationId: previous.notificationId,
        app: record.app.isEmpty ? previous.app : record.app,
        // 更新报文常常只带变化的那一半：空值保留旧文案，不要拿空串覆盖掉。
        title: record.title.isEmpty ? previous.title : record.title,
        text: record.text.isEmpty ? previous.text : record.text,
        postedAt: record.postedAt,
        filteredBy: record.filteredBy ?? previous.filteredBy,
        ruleId: record.ruleId ?? previous.ruleId,
      );
      _records.add(refreshed);
      _byKey[key] = refreshed;
      return;
    }
    _records.add(record);
    _byKey[key] = record;
    while (_records.length > capacity) {
      final PhoneNotificationRecord evicted = _records.removeAt(0);
      _byKey.remove(evicted.key);
    }
  }

  /// Kotlin 上行：通知被撤回。
  void remove(String key) {
    final PhoneNotificationRecord? record = _byKey.remove(key);
    if (record == null) return;
    record.removed = true;
    _records.remove(record);
  }

  /// `notification_list`（§6.3.3）。
  ///
  /// 倒序（最新在前），`cursor` 是上一页最后一条的 `notificationId`。
  Map<String, Object?> list({
    required int limit,
    String? cursor,
    String? since,
    String? app,
  }) {
    final DateTime? sinceAt = since == null ? null : DateTime.tryParse(since)?.toUtc();
    final List<PhoneNotificationRecord> matched = <PhoneNotificationRecord>[];
    for (final PhoneNotificationRecord record in _records.reversed) {
      if (app != null && app.isNotEmpty && record.app != app) continue;
      if (sinceAt != null) {
        final DateTime? at = DateTime.tryParse(record.postedAt)?.toUtc();
        if (at == null || at.isBefore(sinceAt)) continue;
      }
      matched.add(record);
    }

    int start = 0;
    if (cursor != null && cursor.isNotEmpty) {
      final int index = matched.indexWhere(
        (PhoneNotificationRecord record) => record.notificationId == cursor,
      );
      start = index < 0 ? 0 : index + 1;
    }
    final List<PhoneNotificationRecord> page = matched
        .skip(start)
        .take(limit)
        .toList(growable: false);
    final bool hasMore = start + page.length < matched.length;
    return <String, Object?>{
      'notifications': <Object?>[
        for (final PhoneNotificationRecord record in page) record.toJson(),
      ],
      if (hasMore && page.isNotEmpty) 'nextCursor': page.last.notificationId,
    };
  }

  /// 被拦下来的那些（`08` §8.6.2 规则页要列出「哪条规则拦了什么」）。
  ///
  /// 只认 [RuleAction.fold] / [RuleAction.drop]：`highlight` 是「照常显示但标记」、
  /// `allow` 是「放行」，把这两种写进拦截清单等于把没拦的说成拦了。
  ///
  /// **不改 [list] 的语义**：[list] 是给模型读的原始事实流，含未命中项与翻页；
  /// 这里只给人看「哪些被拦了」，倒序、按 [limit] 截断、不参与翻页。
  List<PhoneNotificationRecord> blockedRecords({int limit = 50}) {
    if (limit <= 0) return const <PhoneNotificationRecord>[];
    final String fold = RuleAction.fold.wire;
    final String drop = RuleAction.drop.wire;
    final List<PhoneNotificationRecord> out = <PhoneNotificationRecord>[];
    for (final PhoneNotificationRecord record in _records.reversed) {
      final String? by = record.filteredBy;
      if (by != fold && by != drop) continue;
      out.add(record);
      if (out.length >= limit) break;
    }
    return out;
  }

  /// `notification_apps`（§6.3.3）。
  Map<String, Object?> apps({String? since, required bool includeStats}) {
    final DateTime? sinceAt = since == null ? null : DateTime.tryParse(since)?.toUtc();
    final Map<String, int> counts = <String, int>{};
    final Map<String, String> lastAt = <String, String>{};
    for (final PhoneNotificationRecord record in _records) {
      if (sinceAt != null) {
        final DateTime? at = DateTime.tryParse(record.postedAt)?.toUtc();
        if (at == null || at.isBefore(sinceAt)) continue;
      }
      counts[record.app] = (counts[record.app] ?? 0) + 1;
      final String? previous = lastAt[record.app];
      if (previous == null || record.postedAt.compareTo(previous) > 0) {
        lastAt[record.app] = record.postedAt;
      }
    }
    final List<String> packages = counts.keys.toList()..sort();
    return <String, Object?>{
      'apps': <Object?>[
        for (final String pkg in packages)
          <String, Object?>{
            'app': pkg,
            if (includeStats) 'count': counts[pkg],
            if (includeStats) 'lastAt': lastAt[pkg],
          },
      ],
    };
  }

  /// `notification_stats`（§6.3.3）。
  Map<String, Object?> stats({
    required String from,
    required String to,
    required String groupBy,
  }) {
    final DateTime fromAt = DateTime.parse(from).toUtc();
    final DateTime toAt = DateTime.parse(to).toUtc();
    final Map<String, int> buckets = <String, int>{};
    int total = 0;
    for (final PhoneNotificationRecord record in _records) {
      final DateTime? at = DateTime.tryParse(record.postedAt)?.toUtc();
      if (at == null) continue;
      if (at.isBefore(fromAt) || at.isAfter(toAt)) continue;
      total++;
      final String bucket = switch (groupBy) {
        'hour' => '${at.toIso8601String().substring(0, 13)}:00Z',
        'rule' => record.ruleId ?? 'none',
        _ => record.app,
      };
      buckets[bucket] = (buckets[bucket] ?? 0) + 1;
    }
    final List<String> keys = buckets.keys.toList()..sort();
    return <String, Object?>{
      'from': fromAt.toIso8601String(),
      'to': toAt.toIso8601String(),
      'groupBy': groupBy,
      'total': total,
      'groups': <Object?>[
        for (final String key in keys)
          <String, Object?>{'key': key, 'count': buckets[key]},
      ],
    };
  }

  /// 测试用：清空。
  void clear() {
    _records.clear();
    _byKey.clear();
  }

  static String _str(Object? value) => value is String ? value : (value?.toString() ?? '');
}
