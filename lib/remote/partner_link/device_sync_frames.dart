/// 两端应用数据同步的帧外形。
///
/// 定义 `hello`、`changes.pull`、`changes.push`、`changes.ack`、
/// `snapshot.manifest`、`snapshot.chunk`。正文沿用产品第五章的带版本 UTF-8
/// JSON，不传数据库文件，不传手机原始观察区间、原图与主机绝对路径。
library;

import 'dart:convert';

import '../../data/sync/sync_change_models.dart';
import '../../data/sync/sync_envelope.dart';
import '../../data/sync/sync_payload_guard.dart';

/// 帧与信封的协议版本。
const int kDeviceSyncVersion = 1;

/// 单批上限：条数与正文字节数先到为止。
const int kDeviceSyncMaxEntries = 100;
const int kDeviceSyncMaxBodyBytes = 256 * 1024;

/// 支持的变化类型：工作、往来、回执、负责人资料与撤回/控制类。
const List<String> kDeviceSyncSupportedKinds = kDeviceSyncKinds;

/// 帧类型。
abstract final class DeviceSyncFrameType {
  static const String hello = 'hello';
  static const String changesPull = 'changes.pull';
  static const String changesPush = 'changes.push';
  static const String changesAck = 'changes.ack';
  static const String snapshotManifest = 'snapshot.manifest';
  static const String snapshotChunk = 'snapshot.chunk';
}

/// 帧结构不合规。
final class DeviceSyncFrameInvalid implements Exception {
  const DeviceSyncFrameInvalid(this.reason);

  final String reason;
}

/// 本端不认识的帧或信封版本。
///
/// 与「不合规」分开：旧客户端遇到新版本只能暂停依赖它的写入，不能当成
/// 伪造或损坏而拒收整条流。
final class DeviceSyncFrameUnsupported implements Exception {
  const DeviceSyncFrameUnsupported(this.version);

  final Object? version;
}

/// 一帧的公共表头。
final class DeviceSyncFrameHeader {
  const DeviceSyncFrameHeader({
    required this.type,
    required this.deviceId,
    required this.generation,
    required this.sessionId,
    required this.workspace,
  });

  final String type;
  final String deviceId;
  final int generation;
  final String sessionId;
  final String workspace;

  Map<String, Object?> toJson() => <String, Object?>{
    'v': kDeviceSyncVersion,
    'type': type,
    'device': deviceId,
    'generation': generation,
    'session': sessionId,
    'workspace': workspace,
  };

  static DeviceSyncFrameHeader fromJson(Map<Object?, Object?> raw) {
    final Object? version = raw['v'];
    if (version is! int) {
      throw const DeviceSyncFrameInvalid('version');
    }
    if (version != kDeviceSyncVersion) {
      throw DeviceSyncFrameUnsupported(version);
    }
    final String type = _text(raw['type']);
    final String deviceId = _text(raw['device']);
    final String sessionId = _text(raw['session']);
    final String workspace = _text(raw['workspace']);
    final Object? generation = raw['generation'];
    if (type.isEmpty ||
        deviceId.isEmpty ||
        sessionId.isEmpty ||
        workspace.isEmpty ||
        generation is! int ||
        generation < 1) {
      throw const DeviceSyncFrameInvalid('header');
    }
    return DeviceSyncFrameHeader(
      type: type,
      deviceId: deviceId,
      generation: generation,
      sessionId: sessionId,
      workspace: workspace,
    );
  }
}

/// `hello`：协商协议下界与可处理类型。
final class DeviceSyncHello {
  const DeviceSyncHello({
    required this.header,
    required this.minVersion,
    required this.kinds,
  });

  final DeviceSyncFrameHeader header;
  final int minVersion;
  final List<String> kinds;

  Map<String, Object?> toJson() => <String, Object?>{
    ...header.toJson(),
    'minVersion': minVersion,
    'kinds': kinds,
  };

  /// 本端接受对端协商后的回复；类型只含双方都声明支持的项。
  static DeviceSyncHello accept(
    DeviceSyncHello hello, {
    required DeviceSyncFrameHeader localHeader,
    required List<String> kinds,
  }) => DeviceSyncHello(
    header: DeviceSyncFrameHeader(
      type: DeviceSyncFrameType.hello,
      deviceId: localHeader.deviceId,
      generation: localHeader.generation,
      sessionId: hello.header.sessionId,
      workspace: hello.header.workspace,
    ),
    minVersion: kDeviceSyncVersion,
    kinds: List<String>.unmodifiable(kinds),
  );

  static DeviceSyncHello parse(Map<Object?, Object?> raw) {
    final DeviceSyncFrameHeader header = DeviceSyncFrameHeader.fromJson(raw);
    if (header.type != DeviceSyncFrameType.hello) {
      throw const DeviceSyncFrameInvalid('type');
    }
    final Object? minVersion = raw['minVersion'];
    if (minVersion is! int || minVersion < 1) {
      throw const DeviceSyncFrameInvalid('minVersion');
    }
    final Object? kinds = raw['kinds'];
    if (kinds is! List) throw const DeviceSyncFrameInvalid('kinds');
    return DeviceSyncHello(
      header: header,
      minVersion: minVersion,
      kinds: List<String>.unmodifiable(
        kinds.map((Object? value) => '$value'.trim()),
      ),
    );
  }
}

/// `changes.pull`：按可见范围与游标要变化。
final class DeviceSyncPull {
  const DeviceSyncPull({
    required this.header,
    required this.afterSeq,
    required this.limit,
    this.snapshot = false,
  });

  final DeviceSyncFrameHeader header;
  final int afterSeq;
  final int limit;
  final bool snapshot;

  Map<String, Object?> toJson() => <String, Object?>{
    ...header.toJson(),
    'afterSeq': afterSeq,
    'limit': limit,
    if (snapshot) 'snapshot': true,
  };

  static DeviceSyncPull parse(Map<Object?, Object?> raw) {
    final DeviceSyncFrameHeader header = DeviceSyncFrameHeader.fromJson(raw);
    if (header.type != DeviceSyncFrameType.changesPull) {
      throw const DeviceSyncFrameInvalid('type');
    }
    final Object? afterSeq = raw.containsKey('afterSeq')
        ? raw['afterSeq']
        : raw['sinceSeq'];
    final Object? limit = raw['limit'];
    final Object? snapshot = raw['snapshot'];
    if (afterSeq is! int || afterSeq < 0) {
      throw const DeviceSyncFrameInvalid('afterSeq');
    }
    if (limit is! int || limit < 1 || limit > kDeviceSyncMaxEntries) {
      throw const DeviceSyncFrameInvalid('limit');
    }
    if (snapshot != null && snapshot is! bool) {
      throw const DeviceSyncFrameInvalid('snapshot');
    }
    return DeviceSyncPull(
      header: header,
      afterSeq: afterSeq,
      limit: limit,
      snapshot: snapshot == true,
    );
  }
}

/// `changes.push`：一批带编号的变化。
final class DeviceSyncPush {
  const DeviceSyncPush({
    required this.header,
    required this.entries,
    required this.upToSeq,
    required this.bodyBytes,
  });

  final DeviceSyncFrameHeader header;
  final List<SyncOutboxEntry> entries;
  final int upToSeq;
  final int bodyBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    ...header.toJson(),
    'upToSeq': upToSeq,
    'entries': <Object?>[
      for (final SyncOutboxEntry entry in entries)
        <String, Object?>{
          'seq': entry.seq,
          'id': entry.changeId,
          'digest': entry.bodyDigest,
          'bytes': entry.bodyBytes,
          'envelope': entry.payloadJson,
        },
    ],
  };

  /// 解析对端送来的一批。信封逐条校验，编号、摘要与字节数必须自洽。
  static DeviceSyncPush parse(Map<Object?, Object?> raw) {
    final DeviceSyncFrameHeader header = DeviceSyncFrameHeader.fromJson(raw);
    if (header.type != DeviceSyncFrameType.changesPush) {
      throw const DeviceSyncFrameInvalid('type');
    }
    final Object? rawEntries = raw['entries'];
    if (rawEntries is! List) throw const DeviceSyncFrameInvalid('entries');
    if (rawEntries.length > kDeviceSyncMaxEntries) {
      throw const DeviceSyncFrameInvalid('too-many-entries');
    }
    final Object? rawUpTo = raw['upToSeq'];
    if (rawUpTo is! int || rawUpTo < 0) {
      throw const DeviceSyncFrameInvalid('upToSeq');
    }
    int bodyBytes = 0;
    final List<SyncOutboxEntry> entries = <SyncOutboxEntry>[];
    for (final Object? item in rawEntries) {
      if (item is! Map) throw const DeviceSyncFrameInvalid('entry');
      final Object? seq = item['seq'];
      final Object? id = item['id'];
      final Object? digest = item['digest'];
      final Object? bytes = item['bytes'];
      final Object? envelope = item['envelope'];
      if (seq is! int ||
          id is! String ||
          digest is! String ||
          bytes is! int ||
          envelope is! String) {
        throw const DeviceSyncFrameInvalid('entry-fields');
      }
      final SyncEnvelope decoded;
      try {
        decoded = decodeSyncEnvelope(envelope);
      } on SyncEnvelopeUnsupported catch (error) {
        throw DeviceSyncFrameUnsupported(error.version);
      } on SyncEnvelopeInvalid catch (error) {
        throw DeviceSyncFrameInvalid('envelope:${error.reason}');
      }
      if (decoded.id != id) throw const DeviceSyncFrameInvalid('entry-id');
      if (syncEnvelopeBodyDigest(decoded) != digest) {
        throw const DeviceSyncFrameInvalid('entry-digest');
      }
      if (utf8.encode(envelope).length != bytes) {
        throw const DeviceSyncFrameInvalid('entry-bytes');
      }
      final SyncChangeIdParts? parts = parseSyncChangeId(id);
      if (parts == null ||
          parts.deviceId != header.deviceId ||
          parts.generation != header.generation ||
          parts.seq != seq) {
        throw const DeviceSyncFrameInvalid('entry-origin');
      }
      if (decoded.workspace != header.workspace) {
        throw const DeviceSyncFrameInvalid('entry-workspace');
      }
      bodyBytes += bytes;
      if (bodyBytes > kDeviceSyncMaxBodyBytes) {
        throw const DeviceSyncFrameInvalid('body-too-large');
      }
      entries.add(
        SyncOutboxEntry(
          seq: seq,
          changeId: id,
          deviceId: header.deviceId,
          generation: header.generation,
          workspace: header.workspace,
          subject: decoded.subject,
          kind: decoded.kind,
          source: decoded.source,
          payloadJson: envelope,
          bodyDigest: digest,
          bodyBytes: bytes,
          occurredAt:
              DateTime.tryParse(decoded.occurred)?.toUtc() ??
              DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true),
          observedAt:
              DateTime.tryParse(decoded.observed)?.toUtc() ??
              DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true),
        ),
      );
    }
    // 批内序号必须从同一条流的起点连续升序，不能跳号。
    for (int index = 1; index < entries.length; index++) {
      if (entries[index].seq != entries[index - 1].seq + 1) {
        throw const DeviceSyncFrameInvalid('entry-gap');
      }
    }
    return DeviceSyncPush(
      header: header,
      entries: List<SyncOutboxEntry>.unmodifiable(entries),
      upToSeq: rawUpTo,
      bodyBytes: bodyBytes,
    );
  }
}

/// `changes.ack`：对端在本范围内确认到的位置。
final class DeviceSyncAck {
  const DeviceSyncAck({
    required this.header,
    required this.upToSeq,
    this.maxSeen = 0,
  });

  final DeviceSyncFrameHeader header;
  final int upToSeq;
  final int maxSeen;

  Map<String, Object?> toJson() => <String, Object?>{
    ...header.toJson(),
    'upToSeq': upToSeq,
    'maxSeen': maxSeen,
  };

  static DeviceSyncAck parse(Map<Object?, Object?> raw) {
    final DeviceSyncFrameHeader header = DeviceSyncFrameHeader.fromJson(raw);
    if (header.type != DeviceSyncFrameType.changesAck) {
      throw const DeviceSyncFrameInvalid('type');
    }
    final Object? upTo = raw['upToSeq'];
    if (upTo is! int || upTo < 0) {
      throw const DeviceSyncFrameInvalid('upToSeq');
    }
    final Object? maxSeen = raw['maxSeen'];
    if (maxSeen != null && maxSeen is! int) {
      throw const DeviceSyncFrameInvalid('maxSeen');
    }
    final int effectiveMaxSeen = maxSeen is int ? maxSeen : upTo;
    if (effectiveMaxSeen < 0 || effectiveMaxSeen < upTo) {
      throw const DeviceSyncFrameInvalid('maxSeen');
    }
    return DeviceSyncAck(
      header: header,
      upToSeq: upTo,
      maxSeen: effectiveMaxSeen,
    );
  }
}

String _text(Object? raw) => raw is String ? raw.trim() : '';
