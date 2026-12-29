import 'partner_link_base.dart';
import 'partner_link_frames.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';

/// A device invitation carries no server account. Its public key selects a
/// distinct namespace, never an authorization. Both signature checks, grants
/// and human comparison of the six digits still run through PartnerLinkService.
final class NearbyDeviceLink {
  NearbyDeviceLink(this.service);
  final PartnerLinkService service;

  String get _selection => 'partner_link.nearby.v1.${service.appChannel}';

  String get _lastReceipt => '$_selection.receipts';

  Future<PartnerLinkAccountContext>? _creating;

  Future<PartnerLinkAccountContext> host() =>
      _creating ??= _host().whenComplete(() => _creating = null);

  Future<PartnerLinkAccountContext> _host() async {
    final identity = await service.identity();
    return PartnerLinkAccountContext.device(identity.fingerprint);
  }

  static PartnerLinkAccountContext invitation(PartnerLinkOffer offer) {
    if (offer.origin != nearbyDeviceOrigin ||
        offer.account != offer.host.fingerprint) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '电脑身份不匹配。',
      );
    }
    return PartnerLinkAccountContext.device(offer.host.fingerprint);
  }

  /// Store a lookup hint before the credential is committed, so that an
  /// interrupted write is discoverable. A hint alone can never restore a link.
  Future<void> prepare(PartnerLinkOffer offer) async {
    final scope = invitation(offer);
    final active = await selected();
    if (active != null && active.account != scope.account) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '请先撤销上一台电脑。',
      );
    }
    await service.secretStore.write(_selection, scope.account);
  }

  /// Only the result of an approved pairing may change the active computer.
  Future<void> remember(PartnerLinkCredential credential) async {
    if (credential.origin != nearbyDeviceOrigin ||
        credential.account != credential.peerFingerprint) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '未确认这台电脑。',
      );
    }
    final expected = PartnerLinkAccountContext.device(
      credential.peerFingerprint,
    );
    final stored = await service.current(
      account: expected.account,
      origin: expected.origin,
      accountProvider: () async => expected,
    );
    if (stored == null || !stored.isSameCredential(credential)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '配对结果已变化。');
    }
    if (await service.secretStore.read(_selection) !=
        credential.peerFingerprint) {
      await service.secretStore.write(_selection, credential.peerFingerprint);
    }
    await service.secretStore.write(_lastReceipt, credential.peerFingerprint);
  }

  /// 只供随后必定调用 current 或 check 的验证链读取当前选择。
  /// 每次重读安全存储；选择本身不能授予任何能力。
  Future<PartnerLinkAccountContext?> selectionForVerification() async {
    final key = await service.secretStore.read(_selection);
    return key == null ? null : PartnerLinkAccountContext.device(key);
  }

  /// This selector never grants access. Calls still verify the exact stored
  /// session, both device keys, revocation and each requested capability.
  Future<PartnerLinkAccountContext?> selected() async {
    final key = await service.secretStore.read(_selection);
    if (key == null) return null;
    final expected = PartnerLinkAccountContext.device(key);
    final saved = await service.current(
      account: key,
      origin: nearbyDeviceOrigin,
      accountProvider: () async => expected,
    );
    return saved?.peerFingerprint == key ? expected : null;
  }

  Future<PartnerLinkAccountContext?> receiptOwner() async {
    final current = await selected();
    if (current != null) return current;
    final key = await service.secretStore.read(_lastReceipt);
    return key == null ? null : PartnerLinkAccountContext.device(key);
  }

  Future<void> forget(PartnerLinkCredential credential) async {
    if (credential.origin == nearbyDeviceOrigin &&
        await service.secretStore.read(_selection) ==
            credential.peerFingerprint) {
      await service.secretStore.delete(_selection);
    }
  }
}
