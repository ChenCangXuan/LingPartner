/// 模型冷却表（D59-COOL；契约 `docs/spec/06-工具面.md` §6.2.5 的 `cooldownUntil`）。
///
/// ## 它补的是什么
///
/// 宿主不广播「某个模型正在被限流」：`ModelCatalog` 只有 groups /
/// routableProviders / failures 三键，failures 里也没有冷却时间。本工程手里
/// 唯一的冷却证据是**自己调模型时吃到的 429**（连同上游给的 `Retry-After`）。
/// 本类就是那张「本机自己记的一笔」：吃到 429 时登记截止时刻，
/// `list_worker_models` 再从同一张表读出来填 `cooldownUntil`。
///
/// ## 为什么只在内存里（不落盘）
///
/// 契约把这个字段定义成「**本机观察到的**冷却截止时间」，不是宿主声明的事实。
/// 观察到的那次 429 属于这一次运行：进程重启、App 被系统回收之后，没有任何
/// 证据说明上游还在限流，此时如实回到「没观察到」比留一条跨重启的旧断言更
/// 接近真相——几小时后仍告诉模型「这个模型还在冷却」是纯粹的谎。
/// 落盘还要多一套 schema、清理与迁移，换来的只是省掉一次 429 探测。
///
/// ## 形状
///
/// - 键 = `providerId + '\u0000' + modelId`。分隔符用 NUL，避免拼接歧义：
///   `a` + `bc` 与 `ab` + `c` 不能撞成同一个键。
/// - 满 [capacity] 时淘汰**已在册里最早到期**的一条：冷却表的价值在「最近还在
///   限流」的模型，最早到期的条目最没有信息量。**不选 LRU**——「最近一次观察」
///   不等于「最有用」：一条十分钟前观察、还剩五十分钟冷却的条目，比刚刚观察
///   但一秒后到期的条目更该留着；按到期时间淘汰才不会把长冷却挤掉。
/// - 到期即回落 null：[cooldownUntilOf] 顺手删掉过期条目，不保留历史。
/// - 时钟可注入（[clock]），测试用假时钟前后拨，不许真睡。
library;

import 'dart:io' show HttpDate, HttpException;

import '../core/logging/app_logger.dart';

/// 一条观察记录。
final class _CooldownEntry {
  const _CooldownEntry({required this.until, required this.fromDefault});

  /// 冷却截止时刻。
  final DateTime until;

  /// true = 上游没给 `Retry-After`，用 [ModelCooldownStore.defaultCooldown]
  /// 估的；false = 上游自己说的。日志与诊断靠它区分「上游说的」与「我们估的」。
  final bool fromDefault;
}

/// 模型冷却表：本机观察到的「某 provider 的某模型冷却到何时」。
class ModelCooldownStore {
  ModelCooldownStore({
    DateTime Function()? clock,
    this.defaultCooldown = const Duration(seconds: 60),
    int capacity = 64,
  }) : capacity = capacity < 1 ? 1 : capacity,
       _clock = clock ?? DateTime.now;

  /// 上游没给 `Retry-After` 时的保守估计（契约要求「缺失给保守默认值」）。
  final Duration defaultCooldown;

  /// 在册条目上限（满时按最早到期淘汰，见文件头）。
  final int capacity;

  final DateTime Function() _clock;

  /// 与表内一致的时钟。
  ///
  /// 解析 `Retry-After` 的 HTTP-date 形态时用它换算「现在」，整条链路只有一个
  /// 时间源——测试注入假时钟后既能验到期、又不必真睡。
  DateTime Function() get clock => _clock;

  final Map<String, _CooldownEntry> _entries = <String, _CooldownEntry>{};

  /// 记录一次本机观察到的 429。
  ///
  /// [retryAfter] 为 null（头缺失或解析失败）时按 [defaultCooldown] 记，并把
  /// 来源标成 default。同一模型重复观察以**最新一次**为准：上游刚说的话比
  /// 上一轮估的准。
  void observeRateLimit({
    required String providerId,
    required String modelId,
    Duration? retryAfter,
  }) {
    final DateTime now = _clock();
    _pruneExpired(now);
    final String key = _keyOf(providerId, modelId);
    if (!_entries.containsKey(key)) {
      // 满了先腾位；**淘汰的是已在册里最早到期的，不是刚观察到的这条**——
      // 刚看到的事实不能被自己的淘汰策略随手丢掉。
      while (_entries.length >= capacity) {
        final String? victim = _earliestKey();
        if (victim == null) break;
        _entries.remove(victim);
      }
    }
    final Duration wait = retryAfter ?? defaultCooldown;
    final _CooldownEntry entry = _CooldownEntry(
      until: now.add(wait),
      fromDefault: retryAfter == null,
    );
    _entries[key] = entry;
    // 只记稳定描述：不打 apiKey / baseUrl / 响应体（`09` 的证据纪律）。
    AppLogger.instance.i(
      '模型冷却登记 provider=${providerId.isEmpty ? '-' : providerId} '
      'model=$modelId wait=${wait.inSeconds}s '
      '来源=${entry.fromDefault ? 'default' : 'upstream'}',
      tag: LogTag.model,
    );
  }

  /// 该模型在本机观察下的冷却截止时刻（UTC）；没观察到或已过期返回 null。
  DateTime? cooldownUntilOf({
    required String providerId,
    required String modelId,
  }) {
    final String key = _keyOf(providerId, modelId);
    final _CooldownEntry? entry = _entries[key];
    if (entry == null) return null;
    if (!entry.until.isAfter(_clock())) {
      // 到期即回落「没观察到」，不留历史：过期的截止时刻没有任何信息量。
      _entries.remove(key);
      return null;
    }
    return entry.until.toUtc();
  }

  /// 清空全表（换人格 / 换配置时用）。
  void clear() => _entries.clear();

  String _keyOf(String providerId, String modelId) =>
      '$providerId\u0000$modelId';

  /// 已在册里最早到期的那条的键。
  String? _earliestKey() {
    String? victim;
    DateTime? earliest;
    for (final MapEntry<String, _CooldownEntry> e in _entries.entries) {
      if (earliest == null || e.value.until.isBefore(earliest)) {
        earliest = e.value.until;
        victim = e.key;
      }
    }
    return victim;
  }

  void _pruneExpired(DateTime now) {
    _entries.removeWhere(
      (String _, _CooldownEntry e) => !e.until.isAfter(now),
    );
  }
}

/// 解析 `Retry-After` 头 → 「从现在起还要等多久」。
///
/// 两种形态（RFC 9110 §10.2.3）：纯秒数 `120`、HTTP-date
/// `Wed, 21 Oct 2015 07:28:00 GMT`（交给 [HttpDate.parse]，它认
/// RFC-1123 / RFC-850 / asctime 三种写法）。
///
/// 头缺失、空串、解析失败一律回 null，调用方按「缺失」处理（走
/// [ModelCooldownStore.defaultCooldown]）。**只认这个头**，不去猜响应体。
///
/// HTTP-date 落在过去时回 [Duration.zero] 而不是 null：上游确实给了时间，
/// 只是说「已经结束」；按缺失去套默认值等于凭空造一段冷却。[clock] 与表内
/// 时钟同源，测试用它固定「现在」。
Duration? parseRetryAfterHeader(String? value, {DateTime Function()? clock}) {
  final String raw = value?.trim() ?? '';
  if (raw.isEmpty) return null;
  final int? seconds = int.tryParse(raw);
  if (seconds != null) {
    return seconds < 0 ? null : Duration(seconds: seconds);
  }
  final DateTime now = (clock ?? DateTime.now)();
  try {
    final DateTime at = HttpDate.parse(raw);
    final Duration wait = at.difference(now);
    return wait.isNegative ? Duration.zero : wait;
  } on HttpException {
    // HttpDate.parse 解析失败抛的就是这个（不是 FormatException）。
    return null;
  } on FormatException {
    return null;
  }
}
