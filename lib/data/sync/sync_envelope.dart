/// 同步信封的编码与校验（产品第五章「数据格式与冲突」）。
///
/// 外形固定为 `{"v":1,"id":…,"subject":…,"workspace":…,"kind":…,"actor":…,
/// "scope":…,"source":…,"occurred":…,"observed":…,"needs":[…],"data":{…}}`。
/// 必需字段缺失、版本不符、来源编号与变化编号对不上，一律拒绝。
/// 内容摘要只覆盖不含编号的正文，用于同号同内容复用与同号异内容隔离。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'sync_change_models.dart';

/// 不识别的信封版本。
final class SyncEnvelopeUnsupported implements Exception {
  const SyncEnvelopeUnsupported(this.version);

  final Object? version;
}

/// 信封结构或内容不合规。
final class SyncEnvelopeInvalid implements Exception {
  const SyncEnvelopeInvalid(this.reason);

  final String reason;
}

/// 一条通过校验的信封。
final class SyncEnvelope {
  const SyncEnvelope({
    required this.version,
    required this.id,
    required this.subject,
    required this.workspace,
    required this.kind,
    required this.actor,
    required this.scope,
    required this.source,
    required this.occurred,
    required this.observed,
    required this.needs,
    required this.data,
  });

  static const int currentVersion = 1;

  final int version;
  final String id;
  final String subject;
  final String workspace;
  final String kind;
  final String actor;
  final String scope;
  final String source;
  final String occurred;
  final String observed;
  final List<String> needs;
  final Map<String, Object?> data;

  Map<String, Object?> toJson() => <String, Object?>{
    'v': version,
    'id': id,
    'subject': subject,
    'workspace': workspace,
    'kind': kind,
    'actor': actor,
    'scope': scope,
    'source': source,
    'occurred': occurred,
    'observed': observed,
    'needs': needs,
    'data': data,
  };
}

/// 不含编号与本地观察时间的正文，用于内容摘要。
///
/// 观察时间只是本端何时看到这条变化，不属于内容：同一条变化在重试或重开
/// 时观察时间会变，计入摘要会把「同号同内容」误判成「同号异内容」。
String syncBodyJson({
  required String subject,
  required String workspace,
  required String kind,
  required String actor,
  required String scope,
  required String source,
  required String occurred,
  required List<String> needs,
  required Map<String, Object?> data,
}) {
  return jsonEncode(<String, Object?>{
    'v': SyncEnvelope.currentVersion,
    'subject': subject,
    'workspace': workspace,
    'kind': kind,
    'actor': actor,
    'scope': scope,
    'source': source,
    'occurred': occurred,
    'needs': needs,
    'data': data,
  });
}

/// 按固定键序编码信封正文与摘要。键序固定，摘要才能跨端稳定比较。
SyncPayload encodeSyncEnvelope({
  required String changeId,
  required String subject,
  required String workspace,
  required String kind,
  required String actor,
  required String scope,
  required String source,
  required String occurred,
  required String observed,
  List<String> needs = const <String>[],
  Map<String, Object?> data = const <String, Object?>{},
}) {
  final String body = syncBodyJson(
    subject: subject,
    workspace: workspace,
    kind: kind,
    actor: actor,
    scope: scope,
    source: source,
    occurred: occurred,
    needs: needs,
    data: data,
  );
  final Map<String, Object?> envelope = <String, Object?>{
    'v': SyncEnvelope.currentVersion,
    'id': changeId,
    'subject': subject,
    'workspace': workspace,
    'kind': kind,
    'actor': actor,
    'scope': scope,
    'source': source,
    'occurred': occurred,
    'observed': observed,
    'needs': needs,
    'data': data,
  };
  final String json = jsonEncode(envelope);
  return SyncPayload(
    json: json,
    bodyDigest: sha256.convert(utf8.encode(body)).toString(),
    bodyBytes: utf8.encode(json).length,
  );
}

/// 解析并校验信封。未知版本抛 [SyncEnvelopeUnsupported]，其余不合规抛
/// [SyncEnvelopeInvalid]。
SyncEnvelope decodeSyncEnvelope(String json) {
  Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    throw const SyncEnvelopeInvalid('not-json');
  }
  if (decoded is! Map) throw const SyncEnvelopeInvalid('not-object');
  final Object? rawVersion = decoded['v'];
  final int? version = switch (rawVersion) {
    final int value => value,
    final num value when value.isFinite => value.toInt(),
    _ => null,
  };
  if (version == null) throw const SyncEnvelopeInvalid('version-missing');
  if (version != SyncEnvelope.currentVersion) {
    throw SyncEnvelopeUnsupported(rawVersion);
  }
  final String id = _text(decoded['id']);
  final String subject = _text(decoded['subject']);
  final String workspace = _text(decoded['workspace']);
  final String kind = _text(decoded['kind']);
  final String actor = _text(decoded['actor']);
  final String scope = _text(decoded['scope']);
  final String source = _text(decoded['source']);
  final String occurred = _text(decoded['occurred']);
  final String observed = _text(decoded['observed']);
  if (id.isEmpty ||
      subject.isEmpty ||
      workspace.isEmpty ||
      kind.isEmpty ||
      actor.isEmpty ||
      scope.isEmpty ||
      source.isEmpty ||
      occurred.isEmpty ||
      observed.isEmpty) {
    throw const SyncEnvelopeInvalid('required-field');
  }
  if (source.length > 240) {
    throw const SyncEnvelopeInvalid('source-length');
  }
  if (DateTime.tryParse(occurred) == null ||
      DateTime.tryParse(observed) == null) {
    throw const SyncEnvelopeInvalid('timestamp');
  }
  if (parseSyncChangeId(id) == null) {
    throw const SyncEnvelopeInvalid('id-shape');
  }
  final Object? rawNeeds = decoded['needs'];
  if (rawNeeds is! List) throw const SyncEnvelopeInvalid('needs');
  final List<String> needs = rawNeeds
      .map((Object? value) => '$value'.trim())
      .toList(growable: false);
  final Object? rawData = decoded['data'];
  if (rawData is! Map) throw const SyncEnvelopeInvalid('data');
  return SyncEnvelope(
    version: version,
    id: id,
    subject: subject,
    workspace: workspace,
    kind: kind,
    actor: actor,
    scope: scope,
    source: source,
    occurred: occurred,
    observed: observed,
    needs: List<String>.unmodifiable(needs),
    data: Map<String, Object?>.unmodifiable(
      rawData.map(
        (Object? key, Object? value) =>
            MapEntry<String, Object?>('$key', value),
      ),
    ),
  );
}

/// 按信封重算内容摘要，用于核对对端送来的正文。
String syncEnvelopeBodyDigest(SyncEnvelope envelope) {
  return sha256
      .convert(
        utf8.encode(
          syncBodyJson(
            subject: envelope.subject,
            workspace: envelope.workspace,
            kind: envelope.kind,
            actor: envelope.actor,
            scope: envelope.scope,
            source: envelope.source,
            occurred: envelope.occurred,
            needs: envelope.needs,
            data: envelope.data,
          ),
        ),
      )
      .toString();
}

String _text(Object? raw) => raw is String ? raw.trim() : '';
