/// 独立配对（Partner Link）第一段的公共常量、拒绝码与取值校验。
///
/// 设备安装身份是配对基础。账号模式另验共同账号，本地模式固定到电脑安装公钥。
/// 设备显示名、平台标签与任何网络位置只用于展示，不参与任何判定。
library;

import 'dart:convert';
import 'dart:typed_data';

/// 本段协议版本。两端没有共同版本时一律拒绝。
const int partnerLinkVersion = 1;

/// 单帧上限。配对帧只带身份与范围，不带正文。
const int partnerLinkMaxFrameBytes = 8 * 1024;

/// 手机批量核对本人已批准新建交办现状的专用前缀。
const String partnerPhoneWorkProgressPrefix = 'lingpartner.work.progress.v1 ';

/// 允许的时钟偏差。
const Duration partnerLinkClockSkew = Duration(minutes: 2);

/// 一次性挑战的最长有效期。
const Duration partnerLinkMaxChallengeTtl = Duration(minutes: 5);

/// 拒绝码闭集。
abstract final class PartnerLinkCode {
  static const String invalidFrame = 'link.invalid_frame';
  static const String versionMismatch = 'link.version_mismatch';
  static const String expired = 'link.expired';
  static const String replay = 'link.replay';
  static const String revoked = 'link.revoked';
  static const String crossAccount = 'link.cross_account';
  static const String originMismatch = 'link.origin_mismatch';
  static const String staleSession = 'link.stale_session';
  static const String offlineStale = 'link.offline_stale';
  static const String identityUnverified = 'link.identity_unverified';
  static const String peerMismatch = 'link.peer_mismatch';
  static const String scopeNotGranted = 'link.scope_not_granted';
  static const String notLinked = 'link.not_linked';
  static const String unavailable = 'link.unavailable';
  static const String cancelled = 'link.cancelled';
  static const String alreadyLinked = 'link.already_linked';
  static const String selfPairing = 'link.self_pairing';
  static const String noCommonScope = 'link.no_common_scope';
  static const String undecided = 'link.undecided';
}

/// 配对与授权的拒绝。文本只说人话，不回显凭据、路径或原始异常。
class PartnerLinkRefusal implements Exception {
  const PartnerLinkRefusal(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PartnerLinkRefusal($code)';
}

/// 附加操作只授权对应的设备方法，不授予通用写权限。
enum PartnerLinkScope {
  work,
  dialogue,
  calendar,
  checklist,
  reminder,
  note,
  library,
  dialogueSend,
  personalChange,
  planDecision,
  codexCheck,
  modelManagement,
  todoCreation,
  noteCreation,
  noteOriginals,
  libraryCreation,
  collectionOriginals,
}

/// 访问方向。本段只授予读取，写入一律拒绝。
enum PartnerLinkAccess { read, write }

/// 资料类型与线上取值的一一对应。
abstract final class PartnerLinkScopes {
  static const Set<PartnerLinkScope> all = <PartnerLinkScope>{
    PartnerLinkScope.work,
    PartnerLinkScope.dialogue,
    PartnerLinkScope.calendar,
    PartnerLinkScope.checklist,
    PartnerLinkScope.reminder,
    PartnerLinkScope.note,
    PartnerLinkScope.library,
    PartnerLinkScope.dialogueSend,
    PartnerLinkScope.personalChange,
    PartnerLinkScope.planDecision,
    PartnerLinkScope.codexCheck,
    PartnerLinkScope.modelManagement,
    PartnerLinkScope.todoCreation,
    PartnerLinkScope.noteCreation,
    PartnerLinkScope.noteOriginals,
    PartnerLinkScope.libraryCreation,
    PartnerLinkScope.collectionOriginals,
  };

  static const workOnly = {PartnerLinkScope.work};
  static const schedule = {
    PartnerLinkScope.checklist,
    PartnerLinkScope.calendar,
  };
  static const sendScopes = {
    PartnerLinkScope.work,
    PartnerLinkScope.dialogue,
    PartnerLinkScope.dialogueSend,
  };
  static const decisionScopes = {...sendScopes, PartnerLinkScope.planDecision};
  static const checkScopes = {...decisionScopes, PartnerLinkScope.codexCheck};
  static const modelScopes = {
    PartnerLinkScope.work,
    PartnerLinkScope.modelManagement,
  };
  static const todoDependencies = <PartnerLinkScope>{
    ...decisionScopes,
    ...schedule,
    PartnerLinkScope.personalChange,
  };
  static const todoScopes = <PartnerLinkScope>{
    ...todoDependencies,
    PartnerLinkScope.todoCreation,
  };
  static const noteOriginalDependencies = <PartnerLinkScope>{
    PartnerLinkScope.work,
    PartnerLinkScope.dialogue,
    PartnerLinkScope.note,
  };
  static const noteOriginalScopes = <PartnerLinkScope>{
    ...noteOriginalDependencies,
    PartnerLinkScope.noteOriginals,
  };
  static const noteCreationDependencies = <PartnerLinkScope>{
    ...decisionScopes,
    PartnerLinkScope.note,
  };
  static const noteCreationScopes = <PartnerLinkScope>{
    ...noteCreationDependencies,
    PartnerLinkScope.noteCreation,
  };
  static const libraryCreationDependencies = <PartnerLinkScope>{
    ...decisionScopes,
  };
  static const libraryCreationScopes = <PartnerLinkScope>{
    ...libraryCreationDependencies,
    PartnerLinkScope.libraryCreation,
  };
  static const collectionOriginalDependencies = libraryCreationScopes;
  static const collectionOriginalScopes = <PartnerLinkScope>{
    ...collectionOriginalDependencies,
    PartnerLinkScope.collectionOriginals,
  };
  static const workOptions = {
    PartnerLinkScope.modelManagement,
    ...checkScopes,
    ...schedule,
    PartnerLinkScope.note,
    PartnerLinkScope.personalChange,
    PartnerLinkScope.todoCreation,
    PartnerLinkScope.noteCreation,
    PartnerLinkScope.noteOriginals,
    PartnerLinkScope.libraryCreation,
    PartnerLinkScope.collectionOriginals,
  };

  static bool isAction(PartnerLinkScope scope) =>
      scope == PartnerLinkScope.dialogueSend ||
      scope == PartnerLinkScope.planDecision ||
      scope == PartnerLinkScope.codexCheck ||
      scope == PartnerLinkScope.modelManagement ||
      scope == PartnerLinkScope.personalChange ||
      scope == PartnerLinkScope.todoCreation ||
      scope == PartnerLinkScope.noteCreation ||
      scope == PartnerLinkScope.noteOriginals ||
      scope == PartnerLinkScope.libraryCreation ||
      scope == PartnerLinkScope.collectionOriginals;

  static bool canDecide(Set<PartnerLinkScope> scopes, Object? kind) =>
      scopes.containsAll(decisionScopes) &&
      (kind == 'work' ||
          kind == 'revise' ||
          (kind == 'task' &&
              scopes.contains(PartnerLinkScope.personalChange) &&
              scopes.containsAll(schedule)) ||
          (kind == 'note' &&
              scopes.contains(PartnerLinkScope.noteCreation) &&
              scopes.contains(PartnerLinkScope.note)) ||
          (kind == 'collection' &&
              scopes.contains(PartnerLinkScope.libraryCreation)));

  static bool validActions(Set<PartnerLinkScope> scopes) =>
      (!scopes.contains(PartnerLinkScope.modelManagement) ||
          scopes.containsAll(modelScopes)) &&
      (!scopes.contains(PartnerLinkScope.codexCheck) ||
          scopes.containsAll(checkScopes)) &&
      (!scopes.contains(PartnerLinkScope.planDecision) ||
          scopes.containsAll(decisionScopes)) &&
      (!scopes.contains(PartnerLinkScope.dialogueSend) ||
          scopes.containsAll({
            PartnerLinkScope.work,
            PartnerLinkScope.dialogue,
          })) &&
      (!scopes.contains(PartnerLinkScope.personalChange) ||
          scopes.contains(PartnerLinkScope.work) &&
              scopes.containsAll(schedule)) &&
      (!scopes.contains(PartnerLinkScope.todoCreation) ||
          scopes.containsAll(todoDependencies)) &&
      (!scopes.contains(PartnerLinkScope.noteCreation) ||
          scopes.containsAll(noteCreationDependencies)) &&
      (!scopes.contains(PartnerLinkScope.noteOriginals) ||
          scopes.containsAll(noteOriginalDependencies)) &&
      (!scopes.contains(PartnerLinkScope.libraryCreation) ||
          scopes.containsAll(libraryCreationDependencies)) &&
      (!scopes.contains(PartnerLinkScope.collectionOriginals) ||
          scopes.containsAll(libraryCreationScopes));

  static bool validWorkSelection(Set<PartnerLinkScope> scopes) =>
      scopes.contains(PartnerLinkScope.work) &&
      (workOptions.containsAll(scopes) || scopes.containsAll(all)) &&
      scopes.contains(PartnerLinkScope.calendar) ==
          scopes.contains(PartnerLinkScope.checklist) &&
      validActions(scopes);

  static const _personalOnly = <PartnerLinkScope>{
    PartnerLinkScope.codexCheck,
    PartnerLinkScope.modelManagement,
    PartnerLinkScope.todoCreation,
    PartnerLinkScope.noteCreation,
    PartnerLinkScope.noteOriginals,
    PartnerLinkScope.libraryCreation,
    PartnerLinkScope.collectionOriginals,
  };

  static bool offeredByEdition(
    PartnerLinkScope scope, {
    required bool personal,
  }) => personal || !_personalOnly.contains(scope);

  // 两端把个人清单与日程合在一项。旧邀请只含其中一项时照原样显示。
  static Iterable<PartnerLinkScope> choices(Set<PartnerLinkScope> offered) =>
      [
        // 先展示必选项，再按依赖顺序展示可选权限。
        PartnerLinkScope.work,
        ...workOptions.where((scope) => scope != PartnerLinkScope.work),
        PartnerLinkScope.reminder,
        PartnerLinkScope.library,
      ].where(
        (scope) =>
            offered.contains(scope) &&
            !(scope == PartnerLinkScope.calendar &&
                offered.containsAll(schedule)),
      );

  static bool canPick(
    PartnerLinkScope scope,
    Set<PartnerLinkScope> picked,
    Set<PartnerLinkScope> offered,
  ) {
    if (!offered.contains(scope)) return false;
    if (scope == PartnerLinkScope.work || !workOptions.contains(scope)) {
      return true;
    }
    if (offered.contains(PartnerLinkScope.work) &&
        !picked.contains(PartnerLinkScope.work)) {
      return false;
    }
    return validActions({...picked, scope});
  }

  static void pick(
    PartnerLinkScope scope,
    bool selected,
    Set<PartnerLinkScope> picked,
    Set<PartnerLinkScope> offered,
  ) {
    if (selected && !canPick(scope, picked, offered)) return;
    final group =
        scope == PartnerLinkScope.checklist && offered.containsAll(schedule)
        ? schedule
        : {scope};
    if (selected) {
      picked.addAll(group);
    } else {
      picked.removeAll(group);
      if (scope == PartnerLinkScope.work) picked.removeAll(workOptions);
      if (scope == PartnerLinkScope.dialogue) {
        picked.remove(PartnerLinkScope.dialogueSend);
      }
      if (!picked.contains(PartnerLinkScope.dialogueSend)) {
        picked.remove(PartnerLinkScope.planDecision);
      }
      if (!picked.contains(PartnerLinkScope.planDecision)) {
        picked.remove(PartnerLinkScope.codexCheck);
      }
      if (schedule.contains(scope)) {
        picked.remove(PartnerLinkScope.personalChange);
      }
    }
    if (!picked.containsAll(todoDependencies)) {
      picked.remove(PartnerLinkScope.todoCreation);
    }
    if (!picked.containsAll(noteOriginalDependencies)) {
      picked.remove(PartnerLinkScope.noteOriginals);
    }
    if (!picked.containsAll(noteCreationDependencies)) {
      picked.remove(PartnerLinkScope.noteCreation);
    }
    if (!picked.containsAll(libraryCreationDependencies)) {
      picked.remove(PartnerLinkScope.libraryCreation);
    }
    if (!picked.containsAll(libraryCreationScopes)) {
      picked.remove(PartnerLinkScope.collectionOriginals);
    }
  }

  static PartnerLinkScope? parse(String value) {
    for (final PartnerLinkScope scope in PartnerLinkScope.values) {
      if (scope.name == value) return scope;
    }
    return null;
  }

  static List<String> encode(Set<PartnerLinkScope> scopes) {
    final List<PartnerLinkScope> ordered = scopes.toList()
      ..sort(
        (PartnerLinkScope left, PartnerLinkScope right) =>
            left.index.compareTo(right.index),
      );
    return ordered.map((PartnerLinkScope scope) => scope.name).toList();
  }
}

final RegExp _uuidPattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final RegExp _frameIdPattern = RegExp(r'^[A-Za-z0-9_-]{16,64}$');
final RegExp _keyPattern = RegExp(r'^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$');
final RegExp _controlPattern = RegExp(r'[\x00-\x1f]');

Never partnerLinkInvalid([String message = '配对内容格式有误']) =>
    throw PartnerLinkRefusal(PartnerLinkCode.invalidFrame, message);

/// 全部稳定拒绝码。对端自报的原因只在这个闭集里采信。
const Set<String> partnerLinkKnownCodes = <String>{
  PartnerLinkCode.invalidFrame,
  PartnerLinkCode.versionMismatch,
  PartnerLinkCode.expired,
  PartnerLinkCode.replay,
  PartnerLinkCode.revoked,
  PartnerLinkCode.crossAccount,
  PartnerLinkCode.originMismatch,
  PartnerLinkCode.staleSession,
  PartnerLinkCode.offlineStale,
  PartnerLinkCode.identityUnverified,
  PartnerLinkCode.peerMismatch,
  PartnerLinkCode.scopeNotGranted,
  PartnerLinkCode.notLinked,
  PartnerLinkCode.unavailable,
  PartnerLinkCode.cancelled,
  PartnerLinkCode.alreadyLinked,
  PartnerLinkCode.selfPairing,
  PartnerLinkCode.noCommonScope,
  PartnerLinkCode.undecided,
};

/// 把对端自报的拒绝原因折算成本端的拒绝。
///
/// 只采信闭集内的原因；闭集外或缺失一律按「对方没有同意」处理，
/// 免得对端用一个自造的原因把本端引到别的分支上。
PartnerLinkRefusal partnerLinkRefusalFromReason(
  String? reason, {
  String fallbackMessage = '对方没有同意本次配对。',
}) => partnerLinkKnownCodes.contains(reason)
    ? PartnerLinkRefusal(reason!, fallbackMessage)
    : PartnerLinkRefusal(PartnerLinkCode.undecided, fallbackMessage);

/// 32 字节 X25519 密钥的规范编码。
String partnerLinkEncodeKey(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

Uint8List partnerLinkDecodeKey(String value) {
  final int pad = (4 - value.length % 4) % 4;
  if (pad == 3) throw const FormatException('invalid key length');
  return Uint8List.fromList(base64Url.decode(value + ('=' * pad)));
}

bool isPartnerLinkIdentityKey(Object? value) {
  if (value is! String || !_keyPattern.hasMatch(value)) return false;
  try {
    final Uint8List bytes = partnerLinkDecodeKey(value);
    return bytes.length == 32 && partnerLinkEncodeKey(bytes) == value;
  } on FormatException {
    return false;
  }
}

/// On the wire a nearby-device scope uses the host public-key fingerprint
/// as its owner. This tag is not an account URL and is never sent to HTTP.
const nearbyDeviceOrigin = 'lingpartner:nearby:v1';

String? partnerLinkRealm(Object? value) => value == nearbyDeviceOrigin
    ? nearbyDeviceOrigin
    : normalizePartnerLinkOrigin(value);

/// 服务来源范围。只接受无凭据、无参数的 HTTPS 源。
String? normalizePartnerLinkOrigin(Object? value) {
  if (value is! String || value.isEmpty || value.length > 2048) return null;
  final Uri? uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.port < 1 ||
      uri.port > 65535) {
    return null;
  }
  return uri.replace(path: '').toString();
}

String? partnerLinkAccount(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.length > 320 ||
      _controlPattern.hasMatch(value)) {
    return null;
  }
  return value;
}

String? partnerLinkSessionId(Object? value) =>
    value is String && _uuidPattern.hasMatch(value) ? value : null;

String? partnerLinkFrameId(Object? value) =>
    value is String && _frameIdPattern.hasMatch(value) ? value : null;

String? partnerLinkLabel(Object? value, {int max = 64}) {
  if (value is! String ||
      value.isEmpty ||
      value.length > max ||
      _controlPattern.hasMatch(value)) {
    return null;
  }
  return value;
}

/// 拨号提示：只说明「连哪里」，不承载任何身份。
class PartnerLinkEndpoint {
  const PartnerLinkEndpoint(this.host, this.port);

  final String host;
  final int port;

  Map<String, Object?> toJson() => <String, Object?>{
    'host': host,
    'port': port,
  };

  /// 只接受本机回环与私有网段。公网地址一律拒绝，交由协商通道另行处理。
  static PartnerLinkEndpoint? tryParse(Object? value) {
    if (value is! Map) return null;
    final Map<String, Object?> map = value.map(
      (Object? key, Object? item) => MapEntry(key.toString(), item),
    );
    final Object? host = map['host'];
    final Object? port = map['port'];
    if (map.length != 2 ||
        host is! String ||
        port is! int ||
        port < 1 ||
        port > 65535) {
      return null;
    }
    final List<int>? bytes = _ipv4(host);
    if (bytes == null) return null;
    final bool private =
        bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168) ||
        bytes[0] == 127;
    return private ? PartnerLinkEndpoint(host, port) : null;
  }

  static List<int>? _ipv4(String value) {
    final List<String> parts = value.split('.');
    if (parts.length != 4) return null;
    final List<int> bytes = <int>[];
    for (final String part in parts) {
      if (part.isEmpty || part.length > 3) return null;
      for (final int unit in part.codeUnits) {
        if (unit < 0x30 || unit > 0x39) return null;
      }
      final int? byte = int.tryParse(part);
      if (byte == null || byte < 0 || byte > 255) return null;
      bytes.add(byte);
    }
    return bytes;
  }
}

int? partnerLinkMillis(Object? value) {
  if (value is! int) return null;
  if (value < -8640000000000000 || value > 8640000000000000) return null;
  return value;
}

Set<PartnerLinkScope>? partnerLinkScopeSet(Object? value) {
  if (value is! List ||
      value.isEmpty ||
      value.length > PartnerLinkScope.values.length) {
    return null;
  }
  final Set<PartnerLinkScope> scopes = <PartnerLinkScope>{};
  for (final Object? item in value) {
    if (item is! String) return null;
    final PartnerLinkScope? scope = PartnerLinkScopes.parse(item);
    if (scope == null || !scopes.add(scope)) return null;
  }
  return scopes;
}

List<int>? partnerLinkVersions(Object? value) {
  if (value is! List || value.isEmpty || value.length > 8) return null;
  final List<int> versions = <int>[];
  for (final Object? item in value) {
    if (item is! int || item < 1 || item > 99 || versions.contains(item)) {
      return null;
    }
    versions.add(item);
  }
  return versions;
}

/// 严格 JSON：拒绝重复键，避免同名键被后值顶替。
Object? decodePartnerLinkJson(
  String text, {
  int maxBytes = partnerLinkMaxFrameBytes,
}) {
  if (utf8.encode(text).length > maxBytes) partnerLinkInvalid();
  final Object? value;
  try {
    value = jsonDecode(text);
  } on FormatException {
    partnerLinkInvalid();
  }
  try {
    _rejectDuplicateKeys(text);
  } on FormatException {
    partnerLinkInvalid();
  }
  return value;
}

Map<String, Object?> partnerLinkObject(Object? value, Set<String> allowed) {
  if (value is! Map) partnerLinkInvalid();
  final Map<String, Object?> map = value.map(
    (Object? key, Object? item) => MapEntry(key.toString(), item),
  );
  if (map.length != value.length || !allowed.containsAll(map.keys)) {
    partnerLinkInvalid();
  }
  return map;
}

void _rejectDuplicateKeys(String text) {
  final List<Set<String>?> scopes = <Set<String>?>[];
  for (var index = 0; index < text.length; index++) {
    final int unit = text.codeUnitAt(index);
    if (unit == 0x7b) {
      scopes.add(<String>{});
    } else if (unit == 0x5b) {
      scopes.add(null);
    } else if (unit == 0x7d || unit == 0x5d) {
      if (scopes.isEmpty) partnerLinkInvalid();
      scopes.removeLast();
    } else if (unit == 0x22) {
      final int start = index;
      var escaped = false;
      for (index++; index < text.length; index++) {
        final int inner = text.codeUnitAt(index);
        if (inner == 0x5c) {
          escaped = true;
          index++;
          continue;
        }
        if (inner == 0x22) break;
      }
      if (index >= text.length) partnerLinkInvalid();
      var next = index + 1;
      while (next < text.length && _isJsonSpace(text.codeUnitAt(next))) {
        next++;
      }
      if (next >= text.length || text.codeUnitAt(next) != 0x3a) continue;
      if (scopes.isEmpty || scopes.last == null) partnerLinkInvalid();
      final String key = escaped
          ? jsonDecode(text.substring(start, index + 1)) as String
          : text.substring(start + 1, index);
      if (!scopes.last!.add(key)) partnerLinkInvalid();
    }
  }
}

bool _isJsonSpace(int unit) =>
    unit == 0x20 || unit == 0x0a || unit == 0x0d || unit == 0x09;
