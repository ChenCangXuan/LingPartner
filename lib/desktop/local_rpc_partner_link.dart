part of 'local_rpc_protocol.dart';

// 配对窗口只可逐项添加本轮工作邀请的可选权限，不能传任意资料名。
const partnerLinkOfferActions = {
  'offer.owner',
  'offer.dialogue',
  'offer.dialogueSend',
  'offer.planDecision',
  'offer.codexCheck',
  'offer.modelManagement',
  'offer.calendar',
  'offer.note',
  'offer.checklist',
  'offer.personalChange',
  'offer.todoCreation',
  'offer.noteCreation',
  'offer.noteOriginals',
  'offer.libraryCreation',
  'offer.collectionOriginals',
};

const _pairActions = {
  ...partnerLinkOfferActions,
  'status',
  'begin',
  'listen',
  'complete',
  'cancel',
  'revoke',
};

void _validatePairResult(String action, RpcValues result) {
  bool only(Set<String> names) =>
      result.keys.every((key) => key == 'ok' || names.contains(key));
  bool text(Object? value, int max) =>
      value is String && value.isNotEmpty && value.length <= max;
  if (result['ok'] == false &&
      only({'reason', 'linked'}) &&
      (!result.containsKey('linked') || result['linked'] == false) &&
      text(result['reason'], 96)) {
    return;
  }
  if (result['ok'] != true) throw LocalRpcError.invalidResult;
  if ((action == 'listen' || action == 'complete') &&
      only({'pending'}) &&
      result['pending'] == true) {
    return;
  }
  if (partnerLinkOfferActions.contains(action) && result.length == 1) return;
  final valid = switch (action) {
    'status' =>
      only({
            'linked',
            'peerFingerprint',
            'scopes',
            'accountKnown',
            'networks',
            'workAvailable',
            'ownerPairing',
          }) &&
          (!result.containsKey('ownerPairing') ||
              result['ownerPairing'] is bool) &&
          (!result.containsKey('workAvailable') ||
              result['workAvailable'] is bool) &&
          result['linked'] is bool &&
          (!result.containsKey('networks') ||
              validRpcStringList(result['networks'])) &&
          (!result.containsKey('accountKnown') ||
              result['accountKnown'] is bool) &&
          (!result.containsKey('peerFingerprint') ||
              text(result['peerFingerprint'], 160)) &&
          (!result.containsKey('scopes') ||
              validRpcStringList(result['scopes'])),
    'begin' =>
      only({'code', 'endpoint'}) &&
          text(result['code'], 8192) &&
          result['endpoint'] is RpcValues &&
          (result['endpoint'] as RpcValues).length == 2 &&
          text((result['endpoint'] as RpcValues)['host'], 128) &&
          positiveRpcInt((result['endpoint'] as RpcValues)['port']),
    'listen' =>
      only({'sas', 'scopes'}) &&
          (!result.containsKey('scopes') ||
              validRpcStringList(result['scopes'])) &&
          result['sas'] is String &&
          RegExp(r'^[0-9]{6}$').hasMatch(result['sas'] as String),
    'complete' || 'cancel' => result.length == 1,
    'revoke' => only({'revoked'}) && result['revoked'] is bool,
    _ => false,
  };
  if (!valid) throw LocalRpcError.invalidResult;
}
