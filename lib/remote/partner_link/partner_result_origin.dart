import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'partner_link_base.dart';

final _workId = RegExp(r'^[0-9a-f]{32}$');

/// 成品对应的原交办及当时版本。工作号只在同一配对内有效。
final class PartnerResultOrigin {
  const PartnerResultOrigin({
    required this.workId,
    required this.version,
    required this.rev,
  });

  /// The message and the transfer must name the same paired work, never
  /// merely the same title. A replacement phone gets a different key.
  static String reference(String channel, String session, String localId) {
    if (localId.trim().isEmpty || localId.length > 128 || session.isEmpty) {
      partnerLinkInvalid('无法确认成品所属交办。');
    }
    return sha256
        .convert(
          utf8.encode(
            jsonEncode(['lingpartner.work', channel, session, 'work', localId]),
          ),
        )
        .toString()
        .substring(0, 32);
  }

  final String workId;
  final int version, rev;

  Map<String, Object> toJson() => {
    'workId': workId,
    'version': version,
    'rev': rev,
  };

  static PartnerResultOrigin parse(Object? raw) {
    final map = partnerLinkObject(raw, const {'workId', 'version', 'rev'});
    if (map.length != 3) {
      partnerLinkInvalid();
    }
    final workId = map['workId'];
    final version = map['version'];
    final rev = map['rev'];
    if (workId is! String ||
        !_workId.hasMatch(workId) ||
        version is! int ||
        version < 1 ||
        version > 0x7fffffff ||
        rev is! int ||
        rev < 1 ||
        rev > 0x7fffffff) {
      partnerLinkInvalid();
    }
    return PartnerResultOrigin(workId: workId, version: version, rev: rev);
  }

  @override
  bool operator ==(Object other) =>
      other is PartnerResultOrigin &&
      other.workId == workId &&
      other.version == version &&
      other.rev == rev;

  @override
  int get hashCode => Object.hash(workId, version, rev);
}
