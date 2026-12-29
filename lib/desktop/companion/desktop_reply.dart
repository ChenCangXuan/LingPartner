import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../../data/db/tables.dart' show SessionHistoryOrigin;
import '../../data/db/work_index.dart';
import '../../data/db/work_links.dart';
import '../../data/session_history_store.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_link_channel.dart';
import '../../remote/partner_link/partner_reply.dart';
import '../../remote/partner_link/partner_work_preview.dart';
import '../background_entry.dart' show DesktopLeads;
import '../desktop_work_rpc.dart';
import '../local_rpc.dart';

part 'desktop_reply_store.dart';

/// 与 DesktopPhoneActions 同时创建、关闭。phoneBoard 传
/// DesktopCompanionHost.phoneBoard，使用与手机当前工作相同的可见范围。
/// 本机窗口仅注册 phone.questions 和 phone.ask。网络侧没有发问入口。
final class DesktopReplies {
  DesktopReplies({
    required PartnerWorkPreview preview,
    required PartnerDatabase database,
    required DesktopWork work,
    required LocalRpcIdentity owner,
    required Future<RpcValues> Function(LocalRpcIdentity) phoneBoard,
  }) : _owner = owner,
       _work = work,
       _board = phoneBoard,
       _link = PartnerReplies(preview),
       _db = database {
    if (work.channel != owner.channel ||
        work.user != owner.user ||
        owner.channel.name != preview.credential.channel) {
      throw LocalRpcError.denied;
    }
    final scope = DesktopLeads.scopeFor(
      channel: owner.channel,
      user: owner.user,
    );
    _store = _ReplyStore(
      database,
      (account: scope.account, persona: scope.persona),
      preview,
      _link.pair,
    );
  }

  final PartnerDatabase _db;
  final DesktopWork _work;
  final LocalRpcIdentity _owner;
  final Future<RpcValues> Function(LocalRpcIdentity) _board;
  final PartnerReplies _link;
  late final _ReplyStore _store;
  bool _closed = false;

  void close() => _closed = true;

  Future<T> _checked<T>(
    Future<T> Function() run, [
    PartnerLinkChannel? channel,
  ]) async {
    void ensureOpen() {
      if (_closed || channel?.isClosed == true) throw LocalRpcError.unavailable;
    }

    ensureOpen();
    await _link.checkCurrent();
    return _db.transaction(() async {
      ensureOpen();
      final result = await run();
      await _link.checkCurrent();
      ensureOpen();
      return result;
    });
  }

  /// 先按原工作页截断，再判断是否可答。暂停或完成的事项不释放名额给页外事项。
  Future<Map<String, RpcValues>> _visible() async {
    final page = await _board(_owner);
    final rows = (page['items'] as List)
        .cast<RpcValues>()
        .where((row) => row['group'] != 'history')
        .take(PartnerWorkPreview.limit);
    final seen = <String>{};
    final result = <String, RpcValues>{};
    for (final row in rows) {
      final id = row['workId'] as String;
      if (!seen.add(_store.reference(id))) throw LocalRpcError.invalidResult;
      if (row['stage'] == 'open' &&
          const {'active', 'waiting'}.contains(row['phase']) &&
          const {
            'active',
            'waiting',
            'decisions',
            'risk',
          }.contains(row['group'])) {
        result[id] = row;
      }
    }
    return result;
  }

  bool _matches(WorkState state, RpcValues? row) =>
      row != null &&
      row['version'] == state.version &&
      row['rev'] == state.current.rev &&
      state.stage == WorkStage.open &&
      !state.progress.frozen;

  /// 本机唯一发问入口。payloadHash 来自刚才打开的事项，避免旧窗口的草稿
  /// 在重新配对、换版或另一窗口已发问后被交给不同的手机或问题。
  Future<RpcValues> local(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) {
    return _checked(() async {
      if (caller.user != _owner.user ||
          caller.scope != _owner.scope ||
          caller.clientId != _owner.clientId ||
          caller.clientPid != _owner.clientPid ||
          caller.serverPid != _owner.serverPid) {
        throw LocalRpcError.denied;
      }
      final ask = method == 'phone.ask';
      if (!ask && method != 'phone.questions') throw LocalRpcError.forbidden;
      final keys = ask
          ? const {
              'workId',
              'expectedVersion',
              'operationId',
              'payloadHash',
              'text',
            }
          : const {'workId'};
      final id = params['workId'];
      if (params.length != keys.length ||
          !keys.containsAll(params.keys) ||
          id is! String ||
          !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id)) {
        throw LocalRpcError.invalidParams;
      }
      final state = await _store.work(id);
      final allowed = _matches(state, (await _visible())[id]);
      final history = await _store.recent(id, limit: 5);
      final latest = history.firstOrNull;
      final pending =
          latest != null && latest.current(state) && latest.answer == null;
      final binding = _digestOf([
        _link.pair,
        _store.reference(id),
        state.version,
        state.current.rev,
        latest?.question.id,
        latest?.question.answeredAt,
      ]);
      if (!ask) {
        return {
          'workId': id,
          'version': state.version,
          'rev': state.current.rev,
          'available': allowed,
          if (allowed && !pending) 'payloadHash': binding,
          'items': [for (final item in history) item.local(state)],
        };
      }

      final op = partnerLinkSessionId(params['operationId']);
      final expected = params['expectedVersion'];
      final hash = params['payloadHash'];
      final text = params['text'];
      if (op == null ||
          expected is! int ||
          hash is! String ||
          text is! String) {
        throw LocalRpcError.invalidParams;
      }
      if (!allowed || expected != state.version) throw LocalRpcError.conflict;
      final prior = await _store.find(op);
      if (prior != null) {
        if (prior.workId != id ||
            !prior.current(state) ||
            prior.question.text != text ||
            prior.binding != hash) {
          throw LocalRpcError.conflict;
        }
      } else {
        if (pending || binding != hash) throw LocalRpcError.conflict;
        await _store.invite(state, op, text, hash);
      }
      return {'operationId': op, 'receiptId': op, 'version': state.version};
    });
  }

  /// 在 DesktopPhoneActions.handleFrame 中先试此方法，false 继续原分支。
  Future<bool> handleFrame(PartnerLinkChannel channel, String raw) =>
      _link.respond(
        channel,
        raw,
        questions: () => _checked(_questions, channel),
        receive: (id, ticket, answer) async {
          final receipt = await _checked(() async {
            final item = await _store.find(id);
            if (item == null || item.question.ticket != ticket) {
              throw PartnerReplyFailure.stale;
            }
            final row = (await _visible())[item.workId];
            if (row == null) throw PartnerReplyFailure.stale;
            final state = await _store.work(item.workId);
            if (!_matches(state, row) || !item.current(state)) {
              throw PartnerReplyFailure.stale;
            }
            final at = await _store.receive(item, answer);
            return (workId: item.workId, at: at, first: item.answer == null);
          }, channel);
          // 唤醒原事项的只读订阅，不能触发 onMutation 或任何执行入口。
          if (receipt.first) _work.notifyChanged(receipt.workId);
          return receipt.at;
        },
      );

  Future<List<PartnerQuestion>> _questions() async {
    final items = <PartnerQuestion>[];
    for (final row in (await _visible()).entries) {
      final item = (await _store.recent(row.key, limit: 1)).firstOrNull;
      if (item == null) continue;
      final state = await _store.work(row.key);
      if (_matches(state, row.value) && item.current(state)) {
        items.add(item.question);
      }
    }
    return items;
  }
}
