import 'dart:convert';

import 'package:uuid/uuid.dart';

import 'partner_device_exchange.dart';

import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';
import 'partner_link_transport.dart';
import 'partner_work_action.dart';
import 'partner_work_preview.dart';

/// 本人配对可管理本机工作状态。普通工作权限仍只提交提案、查回执。
class PartnerWorkEdits {
  PartnerWorkEdits({
    required this.service,
    required this.account,
    required this.accountProvider,
    required this.credential,
    required this.connector,
    this.owner = false,
  });

  final bool owner;
  final _paused = <String, bool>{};
  bool paused(String id) => _paused[id] ?? false;

  static Future<WorkPreview> readBoard(
    PartnerWorkPreview work,
    PartnerLinkTransportConnector connector,
  ) async {
    final exchange = PartnerDeviceExchange(work);
    final rows = <WorkPreviewItem>[];
    final ids = <String>{};
    int cursor = 0;
    int? revision;
    while (true) {
      final page = await exchange.call(
        connector,
        PartnerDeviceExchange.officeMethod,
        {'action': 'board', 'cursor': cursor, 'revision': ?revision},
      );
      if (page['revision'] is! int ||
          (revision != null && page['revision'] != revision)) {
        partnerLinkInvalid();
      }
      revision = page['revision'] as int;
      final batch = WorkPreview.parse({'items': page['items'], 'more': false});
      if (batch.items.any((item) => !ids.add(item.workId))) {
        partnerLinkInvalid();
      }
      rows.addAll(batch.items);
      final next = page['cursor'];
      if (next == null) {
        return WorkPreview(List.unmodifiable(rows), more: false);
      }
      if (next is! int || next != rows.length || next <= cursor) {
        partnerLinkInvalid();
      }
      cursor = next;
    }
  }

  Future<void> control(WorkPreviewDetail detail, {required bool pause}) async {
    if (!owner) partnerLinkInvalid();
    await check();
    final op = const Uuid().v4();
    final result = await PartnerDeviceExchange(actions!.preview)
        .call(connector, PartnerDeviceExchange.officeMethod, {
          'action': pause ? 'boardPause' : 'boardResume',
          'id': detail.item.workId,
          'revision': detail.version,
          'rev': detail.rev,
          'operation': op,
        });
    if (result['operation'] != op ||
        !const {'applied', 'duplicate'}.contains(result['outcome'])) {
      partnerLinkInvalid();
    }
  }

  final PartnerLinkService service;
  final PartnerLinkAccountContext account;
  final PartnerLinkAccountProvider accountProvider;
  final PartnerLinkCredential? credential;
  final PartnerLinkTransportConnector connector;

  late final PartnerWorkActions? actions =
      credential?.scopes.contains(PartnerLinkScope.work) == true
      ? PartnerWorkActions(
          PartnerWorkPreview(
            service,
            credential!,
            accountProvider: accountProvider,
          ),
        )
      : null;

  Future<void> check() async {
    // checkCurrent 和 current 均会回读在场账号。不能把别的账号的凭据用于草稿。
    final c = credential;
    if (c != null &&
        (c.account != account.account || c.origin != account.origin)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.crossAccount, '请重新核对账号。');
    }
    if (actions case final link?) {
      await link.checkCurrent();
    } else {
      // 未配对或仅勾选了其他资料时，限本机草稿，不会在配对后自动投递。
      final saved = await service.current(
        account: account.account,
        origin: account.origin,
        accountProvider: accountProvider,
      );
      if (saved == null ? c != null : c == null || !saved.isSameCredential(c)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.staleSession,
          '请重新查看配对。',
        );
      }
    }
  }

  Future<WorkPreviewDetail?> detail(String workId) async {
    if (owner) {
      await check();
      final data = await PartnerDeviceExchange(actions!.preview).call(
        connector,
        PartnerDeviceExchange.officeMethod,
        {'action': 'boardRead', 'id': workId},
      );
      if (data['found'] == false) return null;
      final detail = WorkPreviewDetail.parse(data['detail']);
      if (detail.item.workId != workId || data['paused'] is! bool) {
        partnerLinkInvalid();
      }
      _paused[workId] = data['paused'] as bool;
      return detail;
    }
    final detail = await actions!.preview.fetchDetail(
      connector,
      workId: workId,
    );
    if (detail != null && detail.item.workId != workId) partnerLinkInvalid();
    return detail;
  }

  Future<WorkActionReceipt> exchange(
    WorkActionRequest request, {
    required bool query,
  }) => query
      ? actions!.read(connector, request)
      : actions!.submit(connector, request);

  Future<WorkEditLog> open() async {
    await check();
    // 未配对时也按本次安装、账号、来源和渠道隔离，首次写交办才启用本机身份。
    final scope = PartnerLinkStorageScope(
      account: account.account,
      origin: account.origin,
      deviceId:
          credential?.localDeviceId ?? (await service.identity()).deviceId,
      channel: service.appChannel,
    );
    final key = scope.key('work-edits');
    final raw = await service.secretStore.read(key);
    await check();
    return WorkEditLog._(this, key, raw);
  }
}

String workActionTitle(WorkActionKind kind) => switch (kind) {
  WorkActionKind.create => '新交办',
  WorkActionKind.update => '修改要求',
  WorkActionKind.pause => '暂停交办',
};

/// 回执只说明本次请求的结果。当前工作进度需要另读详情。
final class WorkSubmission {
  const WorkSubmission(this.request, this.at, [this.receipt]);

  final WorkActionRequest request;
  final int at;
  final WorkActionReceipt? receipt;

  WorkActionStatus? get status => receipt?.status;

  String get label => switch (status) {
    null => '尚未收到回执',
    WorkActionStatus.pending => '待电脑确认',
    WorkActionStatus.applied => switch (request.kind) {
      WorkActionKind.create => '电脑已创建交办',
      WorkActionKind.update => '电脑已更新要求',
      WorkActionKind.pause => '电脑已暂停交办',
    },
    WorkActionStatus.declined => '电脑已拒绝',
    WorkActionStatus.stale => '交办已变化',
    WorkActionStatus.conflict => '请求记录不一致',
    WorkActionStatus.missing => '电脑未查到这条请求',
    WorkActionStatus.busy => '电脑待确认的请求已满',
    WorkActionStatus.failed => '电脑未能执行',
  };

  bool get canRetry => switch (status) {
    null || WorkActionStatus.busy || WorkActionStatus.missing => true,
    _ => false,
  };

  bool get canRevise => switch (status) {
    WorkActionStatus.declined ||
    WorkActionStatus.stale ||
    WorkActionStatus.failed => true,
    _ => false,
  };

  bool get resolved => canRevise || status == WorkActionStatus.applied;

  Map<String, Object?> toJson() => {
    'request': request.toJson(),
    'at': at,
    'receipt': ?receipt?.toJson(),
  };

  factory WorkSubmission._parse(Object? value, String pair) {
    final map = partnerLinkObject(value, const {'request', 'at', 'receipt'});
    final request = WorkActionRequest.parse(map['request']);
    final at = partnerLinkMillis(map['at']);
    if (at == null || request.pair != pair) partnerLinkInvalid();
    return WorkSubmission(
      request,
      at,
      map.containsKey('receipt')
          ? WorkActionReceipt.parse(map['receipt'], request)
          : null,
    );
  }
}

/// 只存手机自己写的草稿和请求，绝不缓存电脑正文。原请求先安全保存再发，
/// 重进页面和重启后仍用同一编号。只有未指定电脑的新交办草稿可带到首次配对。
final class WorkEditLog {
  WorkEditLog._(this._edits, this._key, this._raw) {
    if (_raw == null) return;
    final data = partnerLinkObject(jsonDecode(_raw!), const {
      'pair',
      'drafts',
      'sent',
    });
    final pair = data['pair'] as String?;
    if (pair != null && pair != _pair) return;
    _drafts.addAll((data['drafts'] as Map).cast<String, String>());
    final rows = data['sent'] as List;
    if (pair == null) {
      if (rows.isNotEmpty || _drafts.keys.any((k) => k != 'create')) {
        partnerLinkInvalid();
      }
      return;
    }
    for (final row in rows) {
      sent.add(WorkSubmission._parse(row, pair));
    }
  }

  final PartnerWorkEdits _edits;
  final String _key;
  String? _raw;
  String? get _pair => _edits.actions?.pair;
  final _drafts = <String, String>{};
  final sent = <WorkSubmission>[];

  String draft(String slot) => _drafts[slot] ?? '';

  Future<void> save(String slot, String text) async {
    final next = {..._drafts};
    if (text.isEmpty) {
      next.remove(slot);
    } else {
      next[slot] = text;
    }
    await _write(next, [...sent]);
  }

  /// 断线、繁忙或未查到时只重试原请求。等待确认期间不重复提交。
  Future<WorkSubmission> prepare(WorkActionRequest request, String slot) async {
    if (request.pair != _pair) partnerLinkInvalid();
    for (final row in sent) {
      final old = row.request;
      if (!row.resolved &&
          old.kind == request.kind &&
          old.workId == request.workId &&
          old.originalDigest == request.originalDigest &&
          (!request.revisesFile ||
              (old.version == request.version && old.rev == request.rev)) &&
          old.text == request.text) {
        return row;
      }
    }
    final row = WorkSubmission(request, DateTime.now().millisecondsSinceEpoch);
    await _write({..._drafts}..remove(slot), [row, ...sent]);
    return row;
  }

  /// 电脑同意新交办时手机可能已经离开提交页。仅查询待确认回执，
  /// 不重交正文，不反复核对已经有明确结果的请求。
  Future<void> refreshPendingCreates({required bool Function() current}) async {
    final pending = sent
        .where(
          (row) =>
              row.request.kind == WorkActionKind.create &&
              row.status == WorkActionStatus.pending,
        )
        .toList(growable: false);
    for (final row in pending) {
      if (!current()) return;
      await exchange(row, query: true);
    }
  }

  Future<WorkSubmission> exchange(
    WorkSubmission row, {
    required bool query,
  }) async {
    if (row.request.pair != _pair ||
        !sent.contains(row) ||
        row.resolved ||
        (!query && !row.canRetry)) {
      partnerLinkInvalid();
    }
    final reply = await _edits.exchange(row.request, query: query);
    final checked = WorkActionReceipt.parse(reply.toJson(), row.request);
    if (query &&
        row.status == WorkActionStatus.pending &&
        checked.status == row.status) {
      return row;
    }
    final next = WorkSubmission(row.request, row.at, checked);
    await _write(
      {..._drafts},
      [
        next,
        for (final item in sent)
          if (item != row) item,
      ],
    );
    return next;
  }

  Future<void> _write(
    Map<String, String> drafts,
    List<WorkSubmission> rows,
  ) async {
    await _edits.check();
    final store = _edits.service.secretStore;
    // 另一个页面刚保存过时不拿旧副本覆盖它。
    if (await store.read(_key) != _raw) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请重新打开。');
    }
    // 限制本机已生效的历史。尚未确认或需要用户改写的内容不能挤掉。
    var applied = 0;
    rows.removeWhere(
      (row) => row.status == WorkActionStatus.applied && ++applied > 12,
    );
    final raw = jsonEncode({
      'pair': ?_pair,
      'drafts': drafts,
      'sent': [for (final row in rows) row.toJson()],
    });
    if (rows.isEmpty && drafts.isEmpty) {
      await store.delete(_key);
      _raw = null;
    } else {
      await store.write(_key, raw);
      _raw = raw;
    }
    _drafts
      ..clear()
      ..addAll(drafts);
    sent
      ..clear()
      ..addAll(rows);
  }
}
