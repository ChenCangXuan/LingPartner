import 'dart:convert';

import 'package:drift/drift.dart' show Value;

import '../data/db/databases.dart';

/// 伙伴域内的提交占位。只登记真实身份，不保存正文、附件内容或密钥。
/// 写链的执行与恢复只认计划步骤和引擎动作，这里不创建任何可执行步骤。
/// 未确认的占位永远不能用作重发凭据。
final class AssignmentRequestClaim {
  AssignmentRequestClaim(
    this.db, {
    required this.requestId,
    required String persona,
    required String session,
    required String? host,
    String? assignment,
    String? origin,
  }) : _ids = jsonEncode([
         persona,
         host ?? '',
         assignment ?? '',
         session,
         origin ?? '',
       ]);

  final PartnerDatabase db;
  final String requestId;
  final String _ids;
  String get _operation => 'assignment-followup:v1:$requestId';

  Future<bool> reserve(DateTime now) => db.transaction(() async {
    final table = db.writeLedgerPartner;
    final prior = await (db.select(
      table,
    )..where((r) => r.operationId.equals(_operation))).getSingleOrNull();
    if (prior != null) return false;
    // 旧版投递只有工作线账本。即便对方刚删了会话，也不改用直投重发。
    final existing =
        await (db.select(db.workerDeliveries)
              ..where((d) => d.requestId.equals(requestId))
              ..limit(1))
            .getSingleOrNull();
    if (existing != null) return false;
    await db
        .into(table)
        .insert(
          WriteLedgerPartnerCompanion.insert(
            operationId: _operation,
            status: 'pending',
            recordIdsJson: _ids,
            at: now.toUtc().toIso8601String(),
          ),
        );
    return true;
  });

  Future<void> resolve({required bool delivered}) async {
    final changed =
        await (db.update(db.writeLedgerPartner)
              ..where((r) => r.operationId.equals(_operation))
              ..where((r) => r.recordIdsJson.equals(_ids))
              ..where((r) => r.status.equals('pending')))
            .write(
              WriteLedgerPartnerCompanion(
                status: Value(delivered ? 'committed' : 'failed'),
              ),
            );
    if (changed != 1) throw const UnconfirmedSubmission();
  }
}

final class UnconfirmedSubmission implements Exception {
  const UnconfirmedSubmission();
}
