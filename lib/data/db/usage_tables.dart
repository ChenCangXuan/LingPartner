import 'package:drift/drift.dart';

/// 模型调用按本地日、调用方与模型聚合的只读统计底表。
@DataClassName('TokenUsageDailyRow')
class TokenUsageDaily extends Table {
  TextColumn get dayKey => text()();
  TextColumn get caller => text()();
  TextColumn get modelId => text()();
  IntColumn get requestCount => integer().withDefault(const Constant(0))();
  IntColumn get promptTokens => integer().withDefault(const Constant(0))();
  IntColumn get completionTokens => integer().withDefault(const Constant(0))();
  IntColumn get cachedTokens => integer().withDefault(const Constant(0))();
  IntColumn get unreportedCount => integer().withDefault(const Constant(0))();
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{dayKey, caller, modelId};
}
