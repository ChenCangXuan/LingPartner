import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:uuid/uuid.dart';

import 'partner_link_base.dart';
import 'partner_phone_work_status.dart';
import 'partner_work_action.dart';
import 'partner_work_editor_store.dart';
import 'partner_work_preview.dart' show workDisplayLabel;

const int partnerPhoneWorkProgressMaxItems = 12;

final _phoneProgressReference = RegExp(r'^[0-9a-f]{32}$');
final _phoneProgressDigest = RegExp(r'^[0-9a-f]{64}$');

String _progressDigest(Object? raw) {
  if (raw is! String || !_phoneProgressDigest.hasMatch(raw)) {
    partnerLinkInvalid();
  }
  return raw;
}

String _progressReference(Object? raw) {
  if (raw is! String || !_phoneProgressReference.hasMatch(raw)) {
    partnerLinkInvalid();
  }
  return raw;
}

String _requestFingerprint(
  String id,
  String pair,
  List<PartnerPhoneWorkReceiptRef> receipts,
) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          partnerPhoneWorkProgressPrefix.trimRight(),
          id,
          pair,
          [
            for (final receipt in receipts)
              [receipt.workId, receipt.requestId, receipt.fingerprint],
          ],
        ]),
      ),
    )
    .toString();

/// 手机持有的已批准新建回执引用。不携带原始要求或电脑内部编号。
final class PartnerPhoneWorkReceiptRef {
  const PartnerPhoneWorkReceiptRef({
    required this.workId,
    required this.requestId,
    required this.fingerprint,
  });

  final String workId, requestId, fingerprint;

  Map<String, Object> toJson() => {
    'workId': workId,
    'requestId': requestId,
    'fingerprint': fingerprint,
  };

  static PartnerPhoneWorkReceiptRef parse(Object? raw) {
    final map = partnerLinkObject(raw, const {
      'workId',
      'requestId',
      'fingerprint',
    });
    if (map.length != 3) partnerLinkInvalid();
    return PartnerPhoneWorkReceiptRef(
      workId: _progressReference(map['workId']),
      requestId: partnerLinkSessionId(map['requestId']) ?? partnerLinkInvalid(),
      fingerprint: _progressDigest(map['fingerprint']),
    );
  }
}

/// 一次有界的只读进度核对。外层编号与指纹同时绑定回执清单和对应回执。
final class PartnerPhoneWorkProgressRequest {
  const PartnerPhoneWorkProgressRequest._(
    this.id,
    this.pair,
    this.fingerprint,
    this.receipts,
  );

  final String id, pair, fingerprint;
  final List<PartnerPhoneWorkReceiptRef> receipts;

  factory PartnerPhoneWorkProgressRequest.create({
    String? id,
    required String pair,
    required Iterable<PartnerPhoneWorkReceiptRef> receipts,
  }) {
    final requestId = id ?? const Uuid().v4();
    if (partnerLinkSessionId(requestId) == null ||
        !_phoneProgressDigest.hasMatch(pair)) {
      partnerLinkInvalid();
    }
    final rows = List<PartnerPhoneWorkReceiptRef>.of(receipts);
    final workIds = <String>{};
    final requestIds = <String>{};
    if (rows.isEmpty || rows.length > partnerPhoneWorkProgressMaxItems) {
      partnerLinkInvalid();
    }
    for (final row in rows) {
      if (!_phoneProgressReference.hasMatch(row.workId) ||
          partnerLinkSessionId(row.requestId) == null ||
          !_phoneProgressDigest.hasMatch(row.fingerprint) ||
          !workIds.add(row.workId) ||
          !requestIds.add(row.requestId)) {
        partnerLinkInvalid();
      }
    }
    final request = PartnerPhoneWorkProgressRequest._(
      requestId,
      pair,
      _requestFingerprint(requestId, pair, rows),
      List.unmodifiable(rows),
    );
    request.toFrame();
    return request;
  }

  Map<String, Object> toJson() => {
    'id': id,
    'pair': pair,
    'fingerprint': fingerprint,
    'items': [for (final receipt in receipts) receipt.toJson()],
  };

  String toFrame() {
    final frame = '$partnerPhoneWorkProgressPrefix${jsonEncode(toJson())}';
    if (utf8.encode(frame).length > partnerLinkMaxFrameBytes) {
      partnerLinkInvalid();
    }
    return frame;
  }

  static PartnerPhoneWorkProgressRequest parseFrame(String raw) {
    if (!raw.startsWith(partnerPhoneWorkProgressPrefix) ||
        utf8.encode(raw).length > partnerLinkMaxFrameBytes) {
      partnerLinkInvalid();
    }
    final map = partnerLinkObject(
      decodePartnerLinkJson(
        raw.substring(partnerPhoneWorkProgressPrefix.length),
      ),
      const {'id', 'pair', 'fingerprint', 'items'},
    );
    if (map.length != 4) partnerLinkInvalid();
    final id = partnerLinkSessionId(map['id']) ?? partnerLinkInvalid();
    final pair = _progressDigest(map['pair']);
    final fingerprint = _progressDigest(map['fingerprint']);
    final rawItems = map['items'];
    if (rawItems is! List ||
        rawItems.isEmpty ||
        rawItems.length > partnerPhoneWorkProgressMaxItems) {
      partnerLinkInvalid();
    }
    final rows = [
      for (final item in rawItems) PartnerPhoneWorkReceiptRef.parse(item),
    ];
    final workIds = <String>{};
    final requestIds = <String>{};
    for (final row in rows) {
      if (!workIds.add(row.workId) || !requestIds.add(row.requestId)) {
        partnerLinkInvalid();
      }
    }
    if (_requestFingerprint(id, pair, rows) != fingerprint) {
      partnerLinkInvalid();
    }
    return PartnerPhoneWorkProgressRequest._(
      id,
      pair,
      fingerprint,
      List.unmodifiable(rows),
    );
  }
}

/// 电脑只回显本次请求绑定的编号与指纹，并逐件返回真实当前状态。
final class PartnerPhoneWorkProgressReply {
  const PartnerPhoneWorkProgressReply._(
    this.id,
    this.fingerprint,
    this.statuses,
  );

  final String id, fingerprint;
  final List<PartnerPhoneWorkStatus> statuses;

  factory PartnerPhoneWorkProgressReply.create(
    PartnerPhoneWorkProgressRequest request,
    Iterable<PartnerPhoneWorkStatus> statuses,
  ) {
    final rows = List<PartnerPhoneWorkStatus>.of(statuses);
    if (rows.length != request.receipts.length) partnerLinkInvalid();
    for (var index = 0; index < rows.length; index++) {
      final row = rows[index];
      if (row.workId != request.receipts[index].workId ||
          !_validProgressTitle(row.title) ||
          !_validProgressStatus(row.status) ||
          row.rev < 1 ||
          row.rev > 0x7fffffff ||
          row.updatedAt < 0 ||
          row.updatedAt > 8640000000000000 ||
          (row.hasPendingResult &&
              row.phase != PartnerPhoneWorkPhase.completed)) {
        partnerLinkInvalid();
      }
    }
    return PartnerPhoneWorkProgressReply._(
      request.id,
      request.fingerprint,
      List.unmodifiable(rows),
    );
  }

  Map<String, Object> toJson() => {
    'id': id,
    'fingerprint': fingerprint,
    'items': [
      for (final row in statuses)
        {
          'workId': row.workId,
          'title': row.title,
          'phase': row.phase.name,
          'rev': row.rev,
          'status': row.status,
          'updatedAt': row.updatedAt,
          'hasPendingResult': row.hasPendingResult,
        },
    ],
  };

  static PartnerPhoneWorkProgressReply parse(
    Object? raw,
    PartnerPhoneWorkProgressRequest request,
  ) {
    final map = partnerLinkObject(raw, const {'id', 'fingerprint', 'items'});
    if (map.length != 3 ||
        map['id'] != request.id ||
        map['fingerprint'] != request.fingerprint) {
      partnerLinkInvalid();
    }
    final rawItems = map['items'];
    if (rawItems is! List || rawItems.length != request.receipts.length) {
      partnerLinkInvalid();
    }
    final rows = <PartnerPhoneWorkStatus>[];
    for (var index = 0; index < rawItems.length; index++) {
      final item = partnerLinkObject(rawItems[index], const {
        'workId',
        'title',
        'phase',
        'rev',
        'status',
        'updatedAt',
        'hasPendingResult',
      });
      if (item.length != 7) partnerLinkInvalid();
      final workId = _progressReference(item['workId']);
      if (workId != request.receipts[index].workId) partnerLinkInvalid();
      final title = item['title'];
      if (title is! String || !_validProgressTitle(title)) {
        partnerLinkInvalid();
      }
      final status = item['status'];
      if (status is! String || !_validProgressStatus(status)) {
        partnerLinkInvalid();
      }
      final phase = switch (item['phase']) {
        'active' => PartnerPhoneWorkPhase.active,
        'completed' => PartnerPhoneWorkPhase.completed,
        _ => partnerLinkInvalid(),
      };
      final rev = item['rev'];
      final updatedAt = partnerLinkMillis(item['updatedAt']);
      final pending = item['hasPendingResult'];
      if (rev is! int ||
          rev < 1 ||
          rev > 0x7fffffff ||
          updatedAt == null ||
          updatedAt < 0 ||
          pending is! bool ||
          (pending && phase != PartnerPhoneWorkPhase.completed)) {
        partnerLinkInvalid();
      }
      rows.add(
        PartnerPhoneWorkStatus(
          workId: workId,
          title: title,
          phase: phase,
          rev: rev,
          status: status,
          updatedAt: updatedAt,
          hasPendingResult: pending,
        ),
      );
    }
    return PartnerPhoneWorkProgressReply._(
      request.id,
      request.fingerprint,
      List.unmodifiable(rows),
    );
  }
}

bool _validProgressTitle(String value) =>
    value.isEmpty || workDisplayLabel(value, max: 120) == value;

bool _validProgressStatus(String value) =>
    value.isNotEmpty && workDisplayLabel(value, max: 120) == value;

/// 只从当前安装、当前配对的本地记录里取已批准新建回执引用，
/// 批量读取电脑上的真实现状。旧电脑不识别专用前缀时明确失败。
Future<List<PartnerPhoneWorkStatus>> readPartnerPhoneWorkStatus(
  PartnerWorkEdits edits,
  PartnerPhoneWorkQuery query,
) async {
  final actions = edits.actions;
  if (actions == null) {
    throw const PartnerLinkRefusal(PartnerLinkCode.scopeNotGranted, '未授权查看工作。');
  }
  if (query.pair != actions.pair) {
    throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请求属于另一次配对。');
  }
  final workIds = List<String>.of(query.workIds);
  if (workIds.isEmpty) {
    await edits.check();
    return const [];
  }
  if (workIds.length > partnerPhoneWorkProgressMaxItems) {
    partnerLinkInvalid('一次核对的事项过多。');
  }
  final seen = <String>{};
  for (final workId in workIds) {
    if (!_phoneProgressReference.hasMatch(workId) || !seen.add(workId)) {
      partnerLinkInvalid('交办回执编号有误。');
    }
  }
  final log = await edits.open();
  if (actions.pair != query.pair) {
    throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请求属于另一次配对。');
  }
  final receipts = <PartnerPhoneWorkReceiptRef>[];
  for (final workId in workIds) {
    WorkSubmission? match;
    for (final row in log.sent) {
      final receipt = row.receipt;
      if (row.request.kind != WorkActionKind.create ||
          receipt?.status != WorkActionStatus.applied ||
          receipt?.workId != workId) {
        continue;
      }
      if (row.request.pair != query.pair ||
          receipt?.fingerprint != row.request.fingerprint ||
          match != null) {
        partnerLinkInvalid('本机交办回执无法核对。');
      }
      match = row;
    }
    if (match == null) {
      partnerLinkInvalid('本机没有这件交办的已批准回执。');
    }
    receipts.add(
      PartnerPhoneWorkReceiptRef(
        workId: workId,
        requestId: match.request.id,
        fingerprint: match.request.fingerprint,
      ),
    );
  }
  final request = PartnerPhoneWorkProgressRequest.create(
    pair: query.pair,
    receipts: receipts,
  );
  final Object? raw;
  try {
    raw = await actions.exchangePhoneWorkProgress(
      edits.connector,
      request.toFrame(),
    );
  } on PartnerLinkRefusal catch (error) {
    if (error.code == PartnerLinkCode.unavailable) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '电脑端版本较旧或暂时连不上，读不到交办进度。',
      );
    }
    rethrow;
  }
  final reply = PartnerPhoneWorkProgressReply.parse(raw, request);
  return List<PartnerPhoneWorkStatus>.unmodifiable(reply.statuses);
}
