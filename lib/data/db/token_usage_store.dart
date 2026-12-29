import 'package:drift/drift.dart';

import 'databases.dart';

/// 本地日键（按设备本地时区），格式 yyyy-MM-dd。
String _dayKey(DateTime local) {
  final String year = local.year.toString().padLeft(4, '0');
  final String month = local.month.toString().padLeft(2, '0');
  final String day = local.day.toString().padLeft(2, '0');
  return '$year-$month-$day';
}

/// 把 token 数写成一眼可读的量级（仅展示，不参与任何限额判断）。
String formatTokenCount(int value) {
  if (value < 1000) return value.toString();
  if (value < 1000000) {
    final String text = (value / 1000).toStringAsFixed(1);
    final String trimmed = text.endsWith('.0')
        ? text.substring(0, text.length - 2)
        : text;
    return '${trimmed}k';
  }
  final String text = (value / 1000000).toStringAsFixed(2);
  final String trimmed = text.endsWith('00')
      ? text.substring(0, text.length - 3)
      : text;
  return '${trimmed}M';
}

/// 汇总用量的展示文案。
///
/// 有未报告样本时不能只写一个精确总数：此时已记录的 token 只是下界，
/// 必须同时写出未报告次数；全部样本都未报告时直接说「未报告」，不摆 0。
String formatTokenUsageSummary({
  required int totalTokens,
  required int requestCount,
  required int unreportedCount,
}) {
  if (unreportedCount <= 0) return '共 $totalTokens tokens';
  if (totalTokens == 0 &&
      requestCount > 0 &&
      unreportedCount >= requestCount) {
    return '未报告';
  }
  return '已统计 $totalTokens tokens（另有 $unreportedCount 次未报告）';
}

/// 单日总用量（型号维度已合并）。
class TokenUsageDayTotal {
  const TokenUsageDayTotal({
    required this.dayKey,
    required this.requestCount,
    required this.promptTokens,
    required this.completionTokens,
    required this.cachedTokens,
    required this.unreportedCount,
  });

  final String dayKey;
  final int requestCount;
  final int promptTokens;
  final int completionTokens;
  final int cachedTokens;
  final int unreportedCount;

  int get totalTokens => promptTokens + completionTokens;

  /// 这一天存在没有回报用量的尝试，累计 token 只能当下界看。
  bool get hasUnreported => unreportedCount > 0;

  bool get isCompleteTotal => unreportedCount <= 0;

  /// 完整时显示精确总数；含未报告样本时明确写出已统计部分与未报告次数。
  String tokenSummaryText() => formatTokenUsageSummary(
    totalTokens: totalTokens,
    requestCount: requestCount,
    unreportedCount: unreportedCount,
  );
}

/// 单日按调用方分摊的用量。
class TokenUsageByCaller {
  const TokenUsageByCaller({
    required this.caller,
    required this.requestCount,
    required this.promptTokens,
    required this.completionTokens,
    required this.cachedTokens,
    required this.unreportedCount,
  });

  final String caller;
  final int requestCount;
  final int promptTokens;
  final int completionTokens;
  final int cachedTokens;
  final int unreportedCount;

  int get totalTokens => promptTokens + completionTokens;

  bool get hasUnreported => unreportedCount > 0;

  bool get isCompleteTotal => unreportedCount <= 0;

  String tokenSummaryText() => formatTokenUsageSummary(
    totalTokens: totalTokens,
    requestCount: requestCount,
    unreportedCount: unreportedCount,
  );
}

/// 模型用量本地统计的唯一写入口。
///
/// 写入始终是单条 SQLite UPSERT；并发调用由数据库自身处理主键冲突。
class TokenUsageStore {
  TokenUsageStore(this._db);

  static const String _upsertSql =
      'INSERT INTO token_usage_daily('
      'day_key, caller, model_id, request_count, prompt_tokens, '
      'completion_tokens, cached_tokens, unreported_count, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(day_key, caller, model_id) DO UPDATE SET '
      'request_count = request_count + 1, '
      'prompt_tokens = prompt_tokens + excluded.prompt_tokens, '
      'completion_tokens = completion_tokens + excluded.completion_tokens, '
      'cached_tokens = cached_tokens + excluded.cached_tokens, '
      'unreported_count = unreported_count + excluded.unreported_count, '
      'updated_at = excluded.updated_at';

  final PartnerDatabase _db;

  Future<void> record({
    required String caller,
    required String modelId,
    required int promptTokens,
    required int completionTokens,
    int cachedTokens = 0,
    required bool isRealSample,
    bool hasCompleteUsage = true,
    DateTime? now,
  }) async {
    final DateTime local = (now ?? DateTime.now()).toLocal();
    final String dayKey = _dayKey(local);
    final String updatedAt = DateTime.now().toUtc().toIso8601String();
    final List<Object> args = <Object>[
      dayKey,
      caller,
      modelId,
      1,
      isRealSample ? promptTokens : 0,
      isRealSample ? completionTokens : 0,
      isRealSample ? cachedTokens : 0,
      isRealSample && hasCompleteUsage ? 0 : 1,
      updatedAt,
    ];
    await _db.customStatement(_upsertSql, args);
  }

  Future<List<TokenUsageDayTotal>> queryDailyTotals({int days = 30}) async {
    final DateTime today = DateTime.now();
    final DateTime from = DateTime(
      today.year,
      today.month,
      today.day,
    ).subtract(Duration(days: days - 1 < 0 ? 0 : days - 1));
    final String fromDay = _dayKey(from);
    final String toDay = _dayKey(today);
    final List<TypedResult> rows =
        await (_db.selectOnly(_db.tokenUsageDaily)
              ..addColumns(<Expression<Object>>[
                _db.tokenUsageDaily.dayKey,
                _db.tokenUsageDaily.requestCount.sum(),
                _db.tokenUsageDaily.promptTokens.sum(),
                _db.tokenUsageDaily.completionTokens.sum(),
                _db.tokenUsageDaily.cachedTokens.sum(),
                _db.tokenUsageDaily.unreportedCount.sum(),
              ])
              ..where(
                _db.tokenUsageDaily.dayKey.isBetweenValues(fromDay, toDay),
              )
              ..groupBy(<Expression<Object>>[_db.tokenUsageDaily.dayKey])
              ..orderBy(<OrderingTerm>[
                OrderingTerm.asc(_db.tokenUsageDaily.dayKey),
              ]))
            .get();
    return <TokenUsageDayTotal>[
      for (final TypedResult row in rows)
        TokenUsageDayTotal(
          dayKey: row.read(_db.tokenUsageDaily.dayKey)!,
          requestCount: row.read(_db.tokenUsageDaily.requestCount.sum()) ?? 0,
          promptTokens: row.read(_db.tokenUsageDaily.promptTokens.sum()) ?? 0,
          completionTokens:
              row.read(_db.tokenUsageDaily.completionTokens.sum()) ?? 0,
          cachedTokens: row.read(_db.tokenUsageDaily.cachedTokens.sum()) ?? 0,
          unreportedCount:
              row.read(_db.tokenUsageDaily.unreportedCount.sum()) ?? 0,
        ),
    ];
  }

  Future<List<TokenUsageByCaller>> queryByCaller({
    required String fromDay,
    required String toDay,
  }) async {
    final List<TypedResult> rows =
        await (_db.selectOnly(_db.tokenUsageDaily)
              ..addColumns(<Expression<Object>>[
                _db.tokenUsageDaily.caller,
                _db.tokenUsageDaily.requestCount.sum(),
                _db.tokenUsageDaily.promptTokens.sum(),
                _db.tokenUsageDaily.completionTokens.sum(),
                _db.tokenUsageDaily.cachedTokens.sum(),
                _db.tokenUsageDaily.unreportedCount.sum(),
              ])
              ..where(
                _db.tokenUsageDaily.dayKey.isBetweenValues(fromDay, toDay),
              )
              ..groupBy(<Expression<Object>>[_db.tokenUsageDaily.caller])
              ..orderBy(<OrderingTerm>[
                OrderingTerm.asc(_db.tokenUsageDaily.caller),
              ]))
            .get();
    return <TokenUsageByCaller>[
      for (final TypedResult row in rows)
        TokenUsageByCaller(
          caller: row.read(_db.tokenUsageDaily.caller)!,
          requestCount: row.read(_db.tokenUsageDaily.requestCount.sum()) ?? 0,
          promptTokens: row.read(_db.tokenUsageDaily.promptTokens.sum()) ?? 0,
          completionTokens:
              row.read(_db.tokenUsageDaily.completionTokens.sum()) ?? 0,
          cachedTokens: row.read(_db.tokenUsageDaily.cachedTokens.sum()) ?? 0,
          unreportedCount:
              row.read(_db.tokenUsageDaily.unreportedCount.sum()) ?? 0,
        ),
    ];
  }
}
