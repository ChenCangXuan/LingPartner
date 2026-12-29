part of 'partner_work_action.dart';

enum WorkActionKind { create, update, pause }

/// applied 仅表示交办已经写入并回读，不表示交办已经办完。
enum WorkActionStatus {
  pending,
  applied,
  declined,
  stale,
  conflict,
  missing,
  busy,
  failed,
}

final _opaqueId = RegExp(r'^[0-9a-f]{32}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');
final _controls = RegExp(
  r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
);

String _hex(Object? raw, RegExp pattern) {
  if (raw is! String || !pattern.hasMatch(raw)) partnerLinkInvalid();
  return raw;
}

int _positive(Object? raw) {
  if (raw is! int || raw < 1 || raw > 0x7fffffff) partnerLinkInvalid();
  return raw;
}

T _enum<T extends Enum>(Object? raw, List<T> values) =>
    values.where((value) => value.name == raw).firstOrNull ??
    partnerLinkInvalid();

/// 一次明确操作只生成一次请求。超时重试和查结果均使用原请求。
/// 更新的 text 是完整的新要求，暂停不接受正文，新建不接受指定的事项。
final class WorkActionRequest {
  const WorkActionRequest._(
    this.id,
    this.pair,
    this.kind,
    this.text,
    this.workId,
    this.version,
    this.rev,
    this.originalDigest,
  );

  final String id, pair;
  final WorkActionKind kind;
  final String? text, workId;
  final int? version, rev;
  final String? originalDigest;

  bool get revisesFile => originalDigest != null;

  Map<String, Object?> toJson() => {
    'id': id,
    'pair': pair,
    'kind': kind.name,
    'text': ?text,
    'workId': ?workId,
    'version': ?version,
    'rev': ?rev,
    'originalDigest': ?originalDigest,
  };

  String get fingerprint => _hash(toJson());

  static WorkActionRequest parse(Object? raw) {
    final map = partnerLinkObject(raw, const {
      'id',
      'pair',
      'kind',
      'text',
      'workId',
      'version',
      'rev',
      'originalDigest',
    });
    final kind = _enum(map['kind'], WorkActionKind.values);
    final create = kind == WorkActionKind.create;
    final pause = kind == WorkActionKind.pause;
    final hasOriginalDigest = map.containsKey('originalDigest');
    if (hasOriginalDigest && kind != WorkActionKind.update) {
      partnerLinkInvalid();
    }
    final expectedFields = switch (kind) {
      WorkActionKind.create => 4,
      WorkActionKind.pause => 6,
      WorkActionKind.update => hasOriginalDigest ? 8 : 7,
    };
    if (map.length != expectedFields) partnerLinkInvalid();
    String? text;
    if (!pause) {
      final value = map['text'];
      if (value is! String ||
          value.length > 4096 ||
          value.trim().isEmpty ||
          _controls.hasMatch(value) ||
          utf8.decode(utf8.encode(value)) != value) {
        partnerLinkInvalid();
      }
      text = value;
    }
    final request = WorkActionRequest._(
      partnerLinkSessionId(map['id']) ?? partnerLinkInvalid(),
      _hex(map['pair'], _digest),
      kind,
      text,
      create ? null : _hex(map['workId'], _opaqueId),
      create ? null : _positive(map['version']),
      create ? null : _positive(map['rev']),
      hasOriginalDigest ? _hex(map['originalDigest'], _digest) : null,
    );
    // 在冻结前同时限制转义后的实际帧长。
    if (utf8.encode(request.submitFrame()).length > partnerLinkMaxFrameBytes) {
      partnerLinkInvalid();
    }
    return request;
  }

  String submitFrame() => _prefix + jsonEncode({'submit': toJson()});
  String readFrame() =>
      _prefix + jsonEncode({'read': id, 'fingerprint': fingerprint});
}

/// 电脑的网络入口只接收提交和查询。查询不重发正文，也不能创建请求。
final class WorkActionFrame {
  const WorkActionFrame._(this.id, this.fingerprint, this.request);
  final String id, fingerprint;
  final WorkActionRequest? request;

  factory WorkActionFrame.query(WorkActionRequest request) =>
      WorkActionFrame._(request.id, request.fingerprint, null);

  static WorkActionFrame parse(String raw) {
    if (!raw.startsWith(_prefix) ||
        utf8.encode(raw).length > partnerLinkMaxFrameBytes) {
      partnerLinkInvalid();
    }
    final map = partnerLinkObject(
      decodePartnerLinkJson(raw.substring(_prefix.length)),
      const {'submit', 'read', 'fingerprint'},
    );
    if (map.length == 1 && map.containsKey('submit')) {
      final request = WorkActionRequest.parse(map['submit']);
      return WorkActionFrame._(request.id, request.fingerprint, request);
    }
    if (map.length != 2 || map.containsKey('submit')) partnerLinkInvalid();
    return WorkActionFrame._(
      partnerLinkSessionId(map['read']) ?? partnerLinkInvalid(),
      _hex(map['fingerprint'], _digest),
      null,
    );
  }
}

/// 只传当次变更的回执。之后的实时进度仍从 PartnerWorkPreview.fetchDetail 读取。
final class WorkActionReceipt {
  const WorkActionReceipt._(
    this.id,
    this.fingerprint,
    this.status,
    this.workId,
    this.version,
    this.rev,
    this.phase,
  );

  final String id, fingerprint;
  final WorkActionStatus status;
  final String? workId, phase;
  final int? version, rev;

  factory WorkActionReceipt.status(
    WorkActionFrame frame,
    WorkActionStatus status,
  ) {
    if (status == WorkActionStatus.applied) partnerLinkInvalid();
    return WorkActionReceipt._(
      frame.id,
      frame.fingerprint,
      status,
      null,
      null,
      null,
      null,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'fingerprint': fingerprint,
    'status': status.name,
    'workId': ?workId,
    'version': ?version,
    'rev': ?rev,
    'phase': ?phase,
  };

  static WorkActionReceipt parse(Object? raw, WorkActionRequest request) {
    final map = partnerLinkObject(raw, const {
      'id',
      'fingerprint',
      'status',
      'workId',
      'version',
      'rev',
      'phase',
    });
    if (map['id'] != request.id || map['fingerprint'] != request.fingerprint) {
      partnerLinkInvalid();
    }
    final status = _enum(map['status'], WorkActionStatus.values);
    if (status != WorkActionStatus.applied) {
      if (map.length != 3) partnerLinkInvalid();
      return WorkActionReceipt._(
        request.id,
        request.fingerprint,
        status,
        null,
        null,
        null,
        null,
      );
    }
    final workId = _hex(map['workId'], _opaqueId);
    final version = _positive(map['version']);
    final rev = _positive(map['rev']);
    final pause = request.kind == WorkActionKind.pause;
    final phase = pause ? 'paused' : 'active';
    if ((request.workId != null && workId != request.workId) ||
        version != (request.version ?? 0) + 1 ||
        rev != (request.rev ?? 0) + (pause ? 0 : 1) ||
        map['phase'] != phase) {
      partnerLinkInvalid();
    }
    return WorkActionReceipt._(
      request.id,
      request.fingerprint,
      status,
      workId,
      version,
      rev,
      phase,
    );
  }
}
