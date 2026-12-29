import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../../data/db/tables.dart' show SessionHistoryOrigin;
import '../../data/db/work_index.dart';
import '../../data/db/work_links.dart';
import '../../data/db/work_store.dart';
import '../../data/session_history_store.dart';
import '../local_rpc_types.dart';

/// 只接收本机已授权窗口打开的外部会话。原生工具掌管授权、发送和完整记录。
/// 关联和离线摘要不产生工作进展、交付凭据或主对话消息。
final class DesktopToolLinks {
  DesktopToolLinks({
    required PartnerDatabase database,
    required WorkScope scope,
    required String device,
  }) : _db = database,
       _scope = scope,
       _device = device,
       _index = WorkIndex(database, scope),
       _links = WorkLinks(database, scope),
       _history = PartnerSessionHistoryStore(database),
       _store = PartnerWorkStore(database, scope, device);

  final PartnerDatabase _db;
  final WorkScope _scope;
  final String _device;
  final WorkIndex _index;
  final WorkLinks _links;
  final PartnerSessionHistoryStore _history;
  final PartnerWorkStore _store;

  static const _prefix = 'desktop/tool/';
  static const _providers = {'codex', 'dsh', 'agy'};
  static const _speakers = {'user', 'assistant', 'notice', 'tool', 'failure'};
  static final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  Future<RpcValues> handle(String method, RpcValues params) async {
    switch (method) {
      case 'tools.read':
        return {'items': await _items(_id(params['workId']))};
      case 'tools.history':
        return _db.transaction(
          () => _restore(_id(params['workId']), _id(params['linkId'])),
        );
      case 'tools.bind':
      case 'tools.append':
        return _db.transaction(() => _write(method, params));
      default:
        throw LocalRpcError.forbidden;
    }
  }

  Future<RpcValues> _write(String method, RpcValues params) async {
    final key = (scope: _scope, workId: _id(params['workId']));
    final op = _id(params['operationId']);
    final expected = params['expectedVersion'];
    if (expected is! int || expected < 0) throw LocalRpcError.invalidParams;
    final work = await _index.read(key);
    if (work == null || expected != work.version) throw LocalRpcError.conflict;

    final bind = method == 'tools.bind';
    final proof = params['localOrigin'];
    if (proof != null &&
        (!bind ||
            params['provider'] != 'codex' ||
            proof is! String ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(proof))) {
      throw LocalRpcError.invalidParams;
    }
    final link = bind ? _reference(key, params) : null;
    final linkId = link == null
        ? _id(params['linkId'])
        : link.origin.substring(_prefix.length);
    final batch = bind ? null : _batch(params['text']);
    if (bind && (work.stage != WorkStage.open || work.progress.frozen)) {
      throw LocalRpcError.denied;
    }

    // 沿用本机工作回执去重。只记请求指纹，事务回滚时连同回执一起撤销。
    // next 为空，既不提高事项版本，也不改后续动作。重放仍须通过上面的版本检查。
    final receipt = await _store.transact(
      key,
      '$_prefix$op',
      _digest([
        method,
        _device,
        expected,
        linkId,
        if (!bind) params['text'],
        ?proof,
      ]),
      (_) => (next: null, result: Mutation(MutationStatus.applied, expected)),
      (_) => const [],
    );
    if (receipt.status == MutationStatus.applied) {
      if (link != null) {
        await _bind(link, work.current.rev, proof as String?);
      } else {
        final item = await _one(key.workId, linkId);
        // A local bookmark is never a transcript or a writable tool grant.
        if (item['localOrigin'] != null) throw LocalRpcError.denied;
        await _save('$_prefix$linkId', item['rev'] as int, batch!);
      }
    } else if (receipt.status == MutationStatus.duplicate) {
      // 不能仅凭旧回执让调用方在已失去关联的会话上首发。
      await _one(key.workId, linkId);
    } else {
      throw LocalRpcError.conflict;
    }
    return {
      'operationId': op,
      'receiptId': op,
      'version': expected,
      if (bind) 'linkId': linkId,
    };
  }

  WorkLink _reference(WorkKey key, RpcValues params) {
    final provider = _id(params['provider']);
    final service = _id(params['sourceId']);
    final session = params['sessionId'];
    if (!_providers.contains(provider) ||
        session is! String ||
        session.isEmpty ||
        session.length > 512 ||
        session.trim() != session ||
        _control.hasMatch(session) ||
        utf8.decode(utf8.encode(session)) != session) {
      throw LocalRpcError.invalidParams;
    }
    final source = (
      provider: provider,
      account: _scope.account,
      device: _device,
      service: service,
    );
    final id = _linkId(provider, service, session);
    return WorkLink(key, source, session, '$_prefix$id');
  }

  // 同一来源的会话只有一个固定的 originRef，不能因重试、换事项或改要求另建归属。
  // 历史表使用专属命名空间，不直接使用可能与主对话、文档或其他账号重复的原生编号。
  String _linkId(String provider, String service, String session) => _digest([
    _scope.account,
    _scope.persona,
    _device,
    provider,
    service,
    session,
  ]);

  static String _digest(List<Object?> values) =>
      sha256.convert(utf8.encode(jsonEncode(values))).toString();

  Future<void> _bind(WorkLink link, int rev, String? proof) async {
    // 通用 WorkLinks 允许其他来源按轮次分段。外部工具必须核对整个会话。
    final targets = await _links.forSession(link.source, link.session);
    if (targets.any((key) => key != link.work)) throw LocalRpcError.conflict;
    if (await _links.attach([link]) == 0) {
      final prior = await _one(
        link.work.workId,
        link.origin.substring(_prefix.length),
      );
      if (prior['localOrigin'] != proof) throw LocalRpcError.conflict;
      return;
    }
    // session_history 的主键不含 origin，不能覆盖已被其他记录占用的地址。
    final history = _db.sessionHistory;
    final occupied =
        await (_db.select(history)
              ..where((row) => row.sessionId.equals(link.origin))
              ..limit(1))
            .getSingleOrNull();
    if (occupied != null) throw LocalRpcError.conflict;
    await _save(link.origin, rev, null, proof: proof);
  }

  Future<void> _save(
    String origin,
    int rev,
    List<RpcValues>? lines, {
    String? proof,
  }) async {
    // 一份固定大小的快照。只替换本关联的本机记录，保留最初关联的要求版本。
    // 同一秒内多次更新时，重插后的行号可稳定区分最近一次写入。
    if (lines != null) await _history.clearSession(origin);
    final now = DateTime.now();
    await _history.putAll(origin, {
      1: {'rev': rev, 'at': now.millisecondsSinceEpoch, 'localOrigin': ?proof},
      2: {'lines': lines ?? const <RpcValues>[]},
    }, at: now);
  }

  Future<List<RpcValues>> _items(String workId, {String? linkId}) async {
    final t = _db.workSessionLinks;
    final h = _db.sessionHistory;
    // 列表只联查摘要头。单条回看按归属精确查找，不限于最近二十条。
    final query =
        _db.select(t).join([
            innerJoin(
              h,
              h.sessionId.equalsExp(t.originRef) &
                  h.origin.equals(SessionHistoryOrigin.partner) &
                  h.seq.equals(1),
            ),
          ])
          ..where(
            t.accountKey.equals(_scope.account) &
                t.personaKey.equals(_scope.persona) &
                t.workId.equals(workId) &
                t.sourceAccount.equals(_scope.account) &
                t.device.equals(_device) &
                t.provider.isIn(_providers) &
                (linkId == null
                    ? t.originRef.like('$_prefix%')
                    : t.originRef.equals('$_prefix$linkId')),
          )
          ..orderBy([
            OrderingTerm.desc(h.updatedAt),
            OrderingTerm.desc(h.rowId),
          ])
          ..limit(20);
    return query.map((row) {
      final link = row.readTable(t);
      final id = _linkId(link.provider, link.service, link.nativeSession);
      if (link.originRef != '$_prefix$id') throw LocalRpcError.invalidResult;
      final header = _decode(
        row.readTable(h).payload,
        LocalRpcError.invalidResult,
      );
      if (header is! RpcValues ||
          header['rev'] is! int ||
          header['at'] is! int) {
        throw LocalRpcError.invalidResult;
      }
      return <String, Object?>{
        'linkId': id,
        'provider': link.provider,
        'sourceId': link.service,
        'sessionId': link.nativeSession,
        'localOrigin': ?header['localOrigin'],
        'rev': header['rev'],
        'at': header['at'],
      };
    }).get();
  }

  Future<RpcValues> _one(String workId, String linkId) async {
    final rows = await _items(workId, linkId: linkId);
    if (rows.length != 1) throw LocalRpcError.denied;
    return rows.single;
  }

  Future<RpcValues> _restore(String workId, String linkId) async {
    await _one(workId, linkId);
    final rows = await _history.payloadsOf('$_prefix$linkId');
    if (rows.length != 2) throw LocalRpcError.invalidResult;
    final lines = _lines(rows.last['lines'], LocalRpcError.invalidResult);
    final result = {'lines': lines};
    if (utf8.encode(jsonEncode(result)).length > 48 * 1024) {
      throw LocalRpcError.tooLarge;
    }
    return result;
  }

  static String _id(Object? value) {
    if (value is! String || !_identifier.hasMatch(value)) {
      throw LocalRpcError.invalidParams;
    }
    return value;
  }

  static Object? _decode(String value, LocalRpcError error) {
    try {
      return jsonDecode(value);
    } on FormatException {
      throw error;
    }
  }

  static List<RpcValues> _batch(Object? text) {
    if (text is! String) throw LocalRpcError.invalidParams;
    if (text.length >= 32768 || utf8.encode(text).length >= 32768) {
      throw LocalRpcError.tooLarge;
    }
    const error = LocalRpcError.invalidParams;
    final batch = _lines(_decode(text, error), error);
    if (batch.isEmpty) throw error;
    return batch;
  }

  static List<RpcValues> _lines(Object? value, LocalRpcError error) {
    if (value is! List) throw error;
    for (final line in value) {
      if (line is! RpcValues ||
          line.length != 2 ||
          !_speakers.contains(line['speaker']) ||
          line['text'] is! String ||
          (line['text'] as String).trim().isEmpty) {
        throw error;
      }
    }
    final start = value.length > 10 ? value.length - 10 : 0;
    return value.sublist(start).cast<RpcValues>();
  }
}
