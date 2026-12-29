part of 'partner_cloud_relay.dart';

/// X25519 + HKDF-SHA256 + XChaCha20-Poly1305 密封盒工具。
abstract final class PartnerRelaySeal {
  static const int _nonceLen = 24;
  static const int _macLen = 16;
  static const String _info = 'lingpartner.cloud-relay.v1';

  static Future<String> seal({
    required Map<String, Object?> frame,
    required String recipientPublicKeyBase64,
    required String senderDeviceId,
    required String recipientDeviceId,
    required String workspace,
    required int seqStart,
    required int seqEnd,
    required int priority,
  }) async {
    final X25519 x25519 = X25519();
    final SimpleKeyPair ephemeral = await x25519.newKeyPair();
    final SimplePublicKey ephPub = await ephemeral.extractPublicKey();
    final SecretKey shared = await x25519.sharedSecretKey(
      keyPair: ephemeral,
      remotePublicKey: SimplePublicKey(
        _b64Bytes(recipientPublicKeyBase64),
        type: KeyPairType.x25519,
      ),
    );
    final SecretKey key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
        .deriveKey(
          secretKey: shared,
          info: utf8.encode('$_info:$recipientDeviceId:$workspace'),
        );
    final List<int> aad = _aad(
      senderDeviceId: senderDeviceId,
      recipientDeviceId: recipientDeviceId,
      workspace: workspace,
      seqStart: seqStart,
      seqEnd: seqEnd,
      priority: priority,
    );
    final SecretBox box = await Xchacha20.poly1305Aead().encrypt(
      utf8.encode(jsonEncode(frame)),
      secretKey: key,
      aad: aad,
    );
    final BytesBuilder out = BytesBuilder(copy: false)
      ..add(<int>[0, 32])
      ..add(ephPub.bytes)
      ..add(box.concatenation());
    return base64.encode(out.toBytes());
  }

  static Future<Map<String, Object?>> open({
    required String sealedBoxBase64,
    required String recipientPrivateKeyBase64,
    required String senderDeviceId,
    required String recipientDeviceId,
    required String workspace,
    required int seqStart,
    required int seqEnd,
    required int priority,
  }) async {
    final List<int> raw = base64.decode(sealedBoxBase64);
    if (raw.length < 34 + _nonceLen + _macLen || raw[0] != 0 || raw[1] != 32) {
      throw const FormatException('sealed_header_invalid');
    }
    final Uint8List ephPub = Uint8List.fromList(raw.sublist(2, 34));
    final Uint8List cipherBody = Uint8List.fromList(raw.sublist(34));
    final X25519 x25519 = X25519();
    final SimpleKeyPair myPair = await x25519.newKeyPairFromSeed(
      _b64Bytes(recipientPrivateKeyBase64),
    );
    final SecretKey shared = await x25519.sharedSecretKey(
      keyPair: myPair,
      remotePublicKey: SimplePublicKey(ephPub, type: KeyPairType.x25519),
    );
    final SecretKey key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
        .deriveKey(
          secretKey: shared,
          info: utf8.encode('$_info:$recipientDeviceId:$workspace'),
        );
    final List<int> aad = _aad(
      senderDeviceId: senderDeviceId,
      recipientDeviceId: recipientDeviceId,
      workspace: workspace,
      seqStart: seqStart,
      seqEnd: seqEnd,
      priority: priority,
    );
    final List<int> clear = await Xchacha20.poly1305Aead().decrypt(
      SecretBox.fromConcatenation(
        cipherBody,
        nonceLength: _nonceLen,
        macLength: _macLen,
      ),
      secretKey: key,
      aad: aad,
    );
    final Object? decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map) throw const FormatException('sealed_not_object');
    return decoded.map((Object? k, Object? v) => MapEntry('$k', v));
  }

  static Uint8List _b64Bytes(String input) {
    String s = input.trim().replaceAll('-', '+').replaceAll('_', '/');
    while (s.length % 4 != 0) {
      s = '$s=';
    }
    final Uint8List b = Uint8List.fromList(base64.decode(s));
    if (b.length != 32) throw const FormatException('key_must_be_32_bytes');
    return b;
  }

  static List<int> _aad({
    required String senderDeviceId,
    required String recipientDeviceId,
    required String workspace,
    required int seqStart,
    required int seqEnd,
    required int priority,
  }) => utf8.encode(
    jsonEncode(<Object?>[
      _info,
      senderDeviceId,
      recipientDeviceId,
      workspace,
      seqStart,
      seqEnd,
      priority,
    ]),
  );
}
