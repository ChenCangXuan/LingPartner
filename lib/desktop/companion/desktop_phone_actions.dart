import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/work/work_types.dart' show WorkScope;
import '../../data/db/databases.dart';
import '../../data/db/work_index.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_link_channel.dart';
import '../../remote/partner_link/partner_phone_work_progress.dart';
import '../../remote/partner_link/partner_phone_work_status.dart';
import '../../remote/partner_link/partner_work_action.dart';
import '../../remote/partner_link/partner_results.dart';

import 'dart:async';

import '../../remote/partner_link/partner_work_preview.dart';
import '../../writechain/claim.dart';
import '../../writechain/payload_hash.dart';
import '../../writechain/proposal_store.dart';
import '../desktop_work_rpc.dart';
import '../desktop_work_preview.dart';
import '../local_rpc.dart';
import 'desktop_reply.dart';
import 'desktop_peer.dart';
import 'desktop_runs.dart';

part 'desktop_phone_actions_store.dart';
part 'desktop_phone_board.dart';
part 'desktop_phone_revision.dart';
part 'desktop_phone_work_progress.dart';

/// 只供本机窗口呈现。workId 是电脑原工作号，可用 work.read 对照旧要求。
/// 更新会替换整份要求，需将新全文与原工作一起展示后再让用户决定。
typedef DesktopPhoneRequest = ({
  String planId,
  String payloadHash,
  String? workId,
  WorkActionRequest request,
});

/// 由已认证的桌面后台按配对创建。database、scope 与 work 必须取自同一工作板。
/// 手机交办请求不能执行本机审批。对话和日程只走各自的附加授权。
final class DesktopPhoneActions {
  DesktopPhoneActions({
    required PartnerWorkPreview preview,
    required PartnerDatabase database,
    required WorkScope scope,
    required this._work,
    required LocalRpcIdentity owner,
    Future<RpcValues> Function(LocalRpcIdentity)? phoneBoard,
    DesktopResultOutbox? results,
    this.peer,
    this.runs,
  }) : _link = PartnerWorkActions(preview),
       outbox = results ?? DesktopResultOutbox(preview),
       _owner = owner,
       _plans = _PhonePlans(database, scope, preview) {
    _verifyOwner(owner);
    if (phoneBoard != null) {
      _replies = DesktopReplies(
        preview: preview,
        database: database,
        work: _work,
        owner: owner,
        phoneBoard: phoneBoard,
      );
    }
  }

  final DesktopPeer? peer;
  final DesktopRuns? runs;
  DesktopReplies? _replies;
  final PartnerWorkActions _link;
  final DesktopResultOutbox outbox;
  final DesktopWork _work;
  final LocalRpcIdentity _owner;
  final _PhonePlans _plans;
  bool _closed = false;

  /// 在关闭监听器或切换账号前调用，阻止旧窗口继续确认。
  void close() {
    _closed = true;
    _replies?.close();
    unawaited(outbox.close());
  }

  String? get flowPair =>
      !_closed &&
          _link.preview.credential.scopes.containsAll(PartnerLinkScopes.all)
      ? _link.pair
      : null;
  bool get closed => _closed;

  /// Only the authenticated local window can resolve a phone request.
  /// Read one full proposal at a time; list size is independent of body size.
  Future<RpcValues> local(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (method == 'phone.questions' || method == 'phone.ask') {
      final replies = _replies;
      if (replies == null || _closed) throw LocalRpcError.unavailable;
      return replies.local(caller, method, params);
    }
    if (method == 'phone.pending') {
      final items = await pending(caller);
      final index = params['cursor'] as int?;
      if (index == null || index >= items.length) {
        return {'count': items.length};
      }
      final item = items[index];
      final id = item.workId;
      final work = id == null
          ? null
          : await _work.handle(caller, 'work.read', {'workId': id});
      final fileRevision = item.request.revisesFile;
      final source = fileRevision
          ? await _revisionSource(item.request, id: id)
          : null;
      await _check();
      return {
        'count': items.length,
        'planId': item.planId,
        'payloadHash': item.payloadHash,
        'kind': item.request.kind.name,
        'text': ?item.request.text,
        'workId': ?id,
        'title': ?work?['title'],
        'rev': ?item.request.rev,
        if (fileRevision) ...{
          'reviseFile': true,
          'originalName': ?source?.name,
        },
        'changed': fileRevision
            ? source == null
            : work != null && !_canApplyTo(work, item.request),
      };
    }
    if (method != 'phone.decide' ||
        params['expectedVersion'] != 1 ||
        !const {'accept', 'decline'}.contains(params['action'])) {
      throw LocalRpcError.invalidParams;
    }
    final receipt = await decide(
      caller,
      planId: params['planId'] as String,
      payloadHash: params['payloadHash'] as String,
      approve: params['action'] == 'accept',
    );
    return {
      'operationId': params['operationId'],
      'receiptId': params['planId'],
      'version': 2,
      'status': receipt.status.name,
      if (receipt.status == WorkActionStatus.applied)
        'workId': _plans.target(
          await _plans.load(
            await _plans.requirePlan(params['planId'] as String),
          ),
        ),
    };
  }

  void _verifyOwner(LocalRpcIdentity caller) {
    if (caller.user != _work.user ||
        caller.channel != _work.channel ||
        caller.channel.name != _link.preview.credential.channel ||
        caller.scope != _owner.scope ||
        caller.clientId != _owner.clientId ||
        caller.clientPid != _owner.clientPid ||
        caller.serverPid != _owner.serverPid) {
      throw LocalRpcError.denied;
    }
  }

  Future<void> _check() async {
    if (_closed) throw LocalRpcError.unavailable;
    await _link.checkCurrent();
    if (_closed) throw LocalRpcError.unavailable;
  }

  /// 在原工作监听器解密首帧后调用，返回 false 时继续按原查看协议处理。
  Future<bool> handleFrame(PartnerLinkChannel channel, String raw) async {
    if (_closed) throw LocalRpcError.unavailable;
    if (await peer?.handleFrame(channel, raw) == true) return true;
    // 兼容收件箱请求仍按先后处理，避免同一操作重复入队。
    final task = _receiving.then((_) => _receiveFrame(channel, raw));
    _receiving = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  Future<void> _receiving = Future<void>.value();

  Future<bool> _receiveFrame(PartnerLinkChannel channel, String raw) async {
    if (_closed || channel.isClosed) throw LocalRpcError.unavailable;
    if (await outbox.handleFrame(channel, raw)) return true;
    if (await _replies?.handleFrame(channel, raw) == true) return true;
    if (await _handlePhoneWorkProgress(channel, raw)) return true;
    return _link.respond(
      channel,
      raw,
      (frame) => _plans.db.transaction(() async {
        if (_closed || channel.isClosed) throw LocalRpcError.unavailable;
        final result = await _receive(frame);
        await _check();
        if (channel.isClosed) throw LocalRpcError.unavailable;
        return result;
      }),
    );
  }

  Future<WorkActionReceipt> _receive(WorkActionFrame frame) async {
    final id = _plans.idFor(frame.id);
    final prior = await _plans.store.findPlan(id);
    if (prior != null) {
      final saved = await _plans.load(prior);
      if (saved.request.fingerprint != frame.fingerprint) {
        return WorkActionReceipt.status(frame, WorkActionStatus.conflict);
      }
      return _plans.result(prior, saved);
    }
    final request = frame.request;
    if (request == null) {
      return WorkActionReceipt.status(frame, WorkActionStatus.missing);
    }
    // 已清理的旧计划若仍有提交凭据，不得重新创建。
    if (await _plans.hasReceipt(id)) {
      return WorkActionReceipt.status(frame, WorkActionStatus.conflict);
    }
    if ((await _plans.waiting()).length >= _PhonePlans.limit) {
      return WorkActionReceipt.status(frame, WorkActionStatus.busy);
    }
    final target = request.revisesFile
        ? (await _revisionSource(request))?.workId
        : await _target(request);
    if (target == null && request.kind != WorkActionKind.create) {
      return WorkActionReceipt.status(frame, WorkActionStatus.stale);
    }
    await _plans.freeze(request, target);
    return WorkActionReceipt.status(frame, WorkActionStatus.pending);
  }

  // DesktopWork 的 stopped 对应 WorkProgress.frozen。暂停的交办仍可能在等待分组。
  static bool _canApplyTo(RpcValues work, WorkActionRequest request) =>
      work['stage'] == 'open' &&
      work['stopped'] == false &&
      work['version'] == request.version &&
      work['rev'] == request.rev;

  /// 仅完整的本人配对能跨页查找同一工作号，其他授权仍限当前摘要页。
  Future<String?> _target(WorkActionRequest request) async {
    if (request.kind == WorkActionKind.create || request.revisesFile) {
      return null;
    }
    if (_link.preview.credential.scopes.containsAll(PartnerLinkScopes.all)) {
      final row = await _locate(request.workId!);
      if (row == null || !_canApplyTo(row, request)) return null;
      return row['workId'] as String;
    }
    final page = await _work.handle(_owner, 'work.read', const {
      'limit': PartnerWorkPreview.limit + 1,
    });
    final rows = (page['items'] as List)
        .cast<RpcValues>()
        .where((item) => item['group'] != 'history')
        .take(PartnerWorkPreview.limit);
    final seen = <String>{};
    RpcValues? match;
    for (final row in rows) {
      final key = _plans.reference(row['workId'] as String);
      if (!seen.add(key)) return null;
      if (key == request.workId) match = row;
    }
    if (match == null ||
        !_canApplyTo(match, request) ||
        !const {
          'active',
          'waiting',
          'risk',
          'decisions',
        }.contains(match['group'])) {
      return null;
    }
    return match['workId'] as String;
  }

  Future<List<DesktopPhoneRequest>> pending(LocalRpcIdentity caller) async {
    _verifyOwner(caller);
    await _check();
    final items = await _plans.db.transaction(
      () async => [
        for (final plan in await _plans.waiting()) await _plans.load(plan),
      ],
    );
    await _check();
    return items;
  }

  /// 本机受信窗口只回传用户看过的计划和摘要，不能在确认时替换正文或目标。
  /// 重复确认只读原结果。拒绝与确认发生竞态时，以已提交的决定为准。
  Future<WorkActionReceipt> decide(
    LocalRpcIdentity caller, {
    required String planId,
    required String payloadHash,
    required bool approve,
  }) async {
    _verifyOwner(caller);
    await _check();
    ({String workId, String originals})? start;
    final result = await _plans.db.transaction(() async {
      final plan = await _plans.requirePlan(planId);
      final saved = await _plans.load(plan);
      if (saved.payloadHash != payloadHash) throw LocalRpcError.conflict;
      if (plan.status == 'proposed') {
        if (!approve) {
          if (!await _plans.store.cancel(planId)) throw LocalRpcError.conflict;
        } else if (saved.request.revisesFile) {
          final source = await _readRevision(saved);
          if (source == null) {
            if (!await _plans.store.supersede(planId)) {
              throw LocalRpcError.conflict;
            }
          } else {
            await _check();
            await _apply(caller, saved);
            start = source;
          }
        } else if (await _target(saved.request) != saved.workId) {
          if (!await _plans.store.supersede(planId)) {
            throw LocalRpcError.conflict;
          }
        } else {
          await _apply(caller, saved);
        }
      }
      final receipt = await _plans.result(
        await _plans.requirePlan(planId),
        saved,
      );
      await _check();
      return receipt;
    });
    // 只有本次确认刚提交的修订才能启动。查询、重放和拒绝只读持久回执。
    final accepted = start;
    if (accepted != null && result.status == WorkActionStatus.applied) {
      runs!.revised(accepted.workId, result.version!, accepted.originals);
    }
    return result;
  }

  Future<void> _apply(
    LocalRpcIdentity caller,
    DesktopPhoneRequest saved,
  ) async {
    final request = saved.request;
    final id = saved.planId;
    final target = _plans.target(saved);
    final op = _plans.operation(id);
    final owner = await _plans.claim(saved);
    await _check();
    final result = await _work.handle(caller, 'work.intent', {
      'operationId': op,
      'action': request.kind.name,
      'expectedVersion': request.version ?? 0,
      'workId': target,
      'text': ?request.text,
    });
    if (result['workId'] != target ||
        result['operationId'] != op ||
        result['action'] != request.kind.name) {
      throw LocalRpcError.invalidResult;
    }
    final outcome = result['outcome'];
    if (outcome == 'denied' || outcome == 'stale' || outcome == 'conflict') {
      final lost = await _plans.store.failStep(
        planId: id,
        stepIndex: 0,
        claimedBy: owner,
        code: 'phone_work_rejected',
      );
      if (lost != null) throw LocalRpcError.conflict;
      return;
    }
    // 事务内首次确认必须是本次写入。未知、重复或缺失回执均回滚，不能推测成功。
    if (outcome != 'applied' || result['receiptId'] != op) {
      throw LocalRpcError.invalidResult;
    }
    final actual = await _work.handle(caller, 'work.read', {'workId': target});
    if (actual['found'] != true ||
        actual['workId'] != target ||
        actual['stage'] != 'open' ||
        actual['version'] != result['version'] ||
        (request.text != null && actual['text'] != request.text)) {
      throw LocalRpcError.invalidResult;
    }
    final verified = _plans.applied(
      saved,
      actual['version'],
      actual['rev'],
      actual['phase'],
    );
    final lost = await _plans.store.commitStep(
      planId: id,
      stepIndex: 0,
      claimedBy: owner,
      recordIds: [target],
      readBackHash: _receiptHash(verified),
    );
    if (lost != null) throw LocalRpcError.conflict;
  }
}
