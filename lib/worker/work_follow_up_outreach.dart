import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../data/db/databases.dart';
import '../data/db/outreach_store.dart';
import '../data/outreach/outreach_values.dart';
import 'work_runtime.dart';

/// 把工作完成通知接入既有触达管道，并只把真实展示回执交给工作运行时。
///
/// `show` 只登记候选，不返回回执；候选被排队不等于用户已经看见。只有触达
/// 管道真实投递后写入的 `outreach_effects.shown_at` 才能让 `lookup` 返回回执。
/// 展示仍不等于用户同意：候选的待决状态保持不动，业务结论只来自工作状态。
final class OutreachOwnerDisplayPort implements OwnerDisplayPort {
  OutreachOwnerDisplayPort({required this.database, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase database;
  final DateTime Function() _clock;

  static const Duration candidateTtl = Duration(hours: 24);
  static const String _idPrefix = 'work-followup:';

  static String outreachIdFor(OwnerDisplay expected) {
    final source = jsonEncode(<Object?>[
      expected.key.scope.account,
      expected.key.scope.persona,
      expected.key.workId,
      expected.revision,
      expected.notice,
      expected.owner,
    ]);
    return '$_idPrefix${sha256.convert(utf8.encode(source))}';
  }

  OutreachStore get _store => OutreachStore(db: database, clock: _clock);

  @override
  Future<OwnerDisplay?> show(OwnerDisplay expected) async {
    if (await lookup(expected) != null) return expected;
    final id = outreachIdFor(expected);
    if (await _store.findItem(id) == null) {
      final now = _clock().toUtc();
      await _store.insertPending(
        OutreachItem(
          id: id,
          kind: OutreachKind.intervention,
          sourceId: id,
          occurrenceAt: now,
          firstPendingAt: now,
          expiresAt: now.add(candidateTtl),
          text: '有一项工作更新了状态，等你查看。',
        ),
      );
    }
    // 候选仅进入既有触达管道。真实投递前不签发展示回执。
    return null;
  }

  @override
  Future<OwnerDisplay?> lookup(OwnerDisplay expected) async {
    final id = outreachIdFor(expected);
    final item = await _store.findItem(id);
    if (item == null || item.sourceId != id) return null;
    return await _store.hasShown(id) ? expected : null;
  }
}
