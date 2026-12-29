/// 手机与桌面共用的题画封面读取、保存与绑定核对。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteUser;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../business/notes/note_cover_preferences.dart';
import '../core/config/app_edition.dart';
import '../core/partner/companion_profile.dart';
import '../core/storage/note_cover_epoch.dart';
import '../data/db/databases.dart';
import '../data/partner_data_layer.dart';
import '../remote/host_link.dart';
import '../remote/remote_session_port.dart';
import 'runtime/app_runtime_container.dart';

abstract interface class NoteCoverScopeProvider {
  Future<NoteCoverScope?> resolve({RecordsDatabase? database});
}

typedef NoteCoverAccessCheck = FutureOr<bool> Function(RecordV2Row note);

enum NoteCoverWriteResult {
  saved,
  removed,
  unavailable,
  denied,
  writeFailed;

  bool get ok => this == saved || this == removed;
}

/// 在打开选择器前固定这次选用所依据的资料范围、账号与笔记身份。
final class NoteCoverWriteTicket {
  const NoteCoverWriteTicket._({
    required this.note,
    required this.scope,
    required this.art,
    required this.epoch,
    required this.epochRevision,
    required this.accountRevision,
  });

  final RecordV2Row note;
  final NoteCoverScope scope;
  final NoteCoverArt? art;
  final String epoch;
  final int epochRevision;
  final int accountRevision;

  NoteCoverWriteTicket withArt(NoteCoverArt? next) => NoteCoverWriteTicket._(
    note: note,
    scope: scope,
    art: next,
    epoch: epoch,
    epochRevision: epochRevision,
    accountRevision: accountRevision,
  );
}

/// 当前安装、当前资料与当前账号/伙伴组成的稳定封面范围。
final class NoteCoverRuntimeScopeProvider implements NoteCoverScopeProvider {
  NoteCoverRuntimeScopeProvider({
    this.accountOverride,
    this.personaOverride,
    this.storeOverride,
    this.installationIdOverride,
    this.portProvider,
    this.preferences,
    this.timeout = const Duration(seconds: 2),
  });

  final String? accountOverride;
  final String? personaOverride;
  final String? storeOverride;
  final String? installationIdOverride;
  final RemoteSessionPort? Function()? portProvider;
  final SharedPreferences? preferences;
  final Duration timeout;

  static const String installationKey = 'notes.cover.installation.v1';

  RemoteSessionPort? _boundAccountPort;
  bool _requiresRemoteAccount = false;

  @override
  Future<NoteCoverScope?> resolve({RecordsDatabase? database}) async {
    try {
      final String persona = _resolvePersona();
      if (persona.isEmpty) return null;
      final SharedPreferences prefs =
          preferences ?? await SharedPreferences.getInstance();
      final String? installation = await _installationId(prefs);
      if (installation == null) return null;
      final String? account = await _account(installation);
      if (account == null) return null;
      final NoteCoverScope scope = NoteCoverScope(
        account: account,
        persona: persona,
        store: _storeScope(database),
      );
      return scope.isValid ? scope : null;
    } on Object {
      return null;
    }
  }

  String _resolvePersona() {
    final String override = (personaOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    try {
      final PartnerDataLayer? layer =
          AppRuntimeContainer.instance.partnerDataLayer;
      final Set<String> keys = layer?.personaKeys ?? const <String>{};
      final String? active = CompanionProfileStore.resolveActiveKey(keys);
      if (active != null && active.trim().isNotEmpty) return active.trim();
    } on Object {
      // 测试替身可能不提供资料层字段；仍按当前活跃伙伴归一。
    }
    final String active = CompanionProfileStore.activePersonaKey.trim();
    return active.isEmpty ? 'default' : active;
  }

  Future<String?> _installationId(SharedPreferences prefs) async {
    final String override = (installationIdOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    final String existing = (prefs.getString(installationKey) ?? '').trim();
    if (existing.isNotEmpty && existing.length <= 128) return existing;
    final String created = const Uuid().v4();
    final bool wrote = await prefs.setString(installationKey, created);
    if (!wrote || (prefs.getString(installationKey) ?? '').trim() != created) {
      return null;
    }
    return created;
  }

  Future<String?> _account(String installation) async {
    final String override = (accountOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    final RemoteSessionPort? port =
        portProvider?.call() ?? AppRuntimeContainer.instance.remoteSessionPort;
    if (port == null) return _localAccount(installation);
    if (!identical(port, _boundAccountPort)) {
      _boundAccountPort = port;
      _requiresRemoteAccount = false;
    }
    if (port.lastError?.kind == HostLinkErrorKind.authRequired) return null;

    final RemoteUser? user;
    try {
      user = await port.currentUser().timeout(timeout);
    } on Object {
      return null;
    }
    if (port.lastError?.kind == HostLinkErrorKind.authRequired) return null;
    if (user == null) {
      return _requiresRemoteAccount ? null : _localAccount(installation);
    }

    final String account = user.account.trim();
    final String device = user.deviceId.trim();
    final Uri server = user.serverUrl;
    final String scheme = server.scheme.toLowerCase();
    if (account.isEmpty ||
        device.isEmpty ||
        (scheme != 'http' && scheme != 'https') ||
        !server.hasAuthority ||
        server.host.isEmpty ||
        !_serverMatches(port, server)) {
      return null;
    }
    _requiresRemoteAccount = true;
    final String digest = _digest(<String>[
      AppEdition.package,
      'notes-cover',
      'account',
      server.origin,
      (user.provider ?? '').trim(),
      account,
      installation,
    ]);
    return 'account:$digest';
  }

  String _localAccount(String installation) =>
      'local:${_digest(<String>[AppEdition.package, 'notes-cover', 'local', installation])}';

  bool _serverMatches(RemoteSessionPort port, Uri server) {
    try {
      return port.lastError?.kind != HostLinkErrorKind.authRequired &&
          port.settings.serverUrl.origin == server.origin;
    } on Object {
      return false;
    }
  }

  String _storeScope(RecordsDatabase? database) {
    final String override = (storeOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    PartnerDataLayer? layer;
    try {
      layer = AppRuntimeContainer.instance.partnerDataLayer;
    } on Object {
      layer = null;
    }
    final String filesDir = (layer?.filesDir ?? '').trim();
    bool sameDatabase = database == null;
    if (!sameDatabase) {
      try {
        sameDatabase = identical(layer?.recordsDatabase, database);
      } on Object {
        // 部分测试替身只提供资料目录；有目录时仍按目录归属。
        sameDatabase = filesDir.isNotEmpty;
      }
    }
    final String material;
    if (filesDir.isNotEmpty && sameDatabase) {
      final String recovery = noteCoverRecoveryMarker(filesDir);
      material = recovery.isEmpty ? 'dir:$filesDir' : 'dir:$filesDir|$recovery';
    } else if (database != null) {
      material = 'memory:${identityHashCode(database)}';
    } else if (filesDir.isNotEmpty) {
      material = 'dir:$filesDir';
    } else {
      material = 'app';
    }
    return 'store:${_digest(<String>[AppEdition.package, 'notes-cover-store', material])}';
  }

  static String _digest(List<String> parts) =>
      sha256.convert(utf8.encode(parts.join('\n'))).toString();
}

/// 页面只通过本类读写题画封面；任何范围、权限或笔记变化都会重新核对。
final class NoteCoverSession {
  NoteCoverSession({
    required this.preferences,
    required this.scopeProvider,
    this.accessCheck,
  });

  static final NoteCoverSession shared = NoteCoverSession(
    preferences: NoteCoverPreferences.shared,
    scopeProvider: NoteCoverRuntimeScopeProvider(),
  );

  final NoteCoverPreferences preferences;
  final NoteCoverScopeProvider scopeProvider;
  final NoteCoverAccessCheck? accessCheck;

  int get _accountRevision =>
      AppRuntimeContainer.instance.remoteAccountRevision.value;

  bool _sameBinding(int accountRevision, int epochRevision) =>
      accountRevision == _accountRevision &&
      noteCoverEpochGuardCurrent(epochRevision);

  Future<NoteCoverArt?> read(RecordsDatabase database, RecordV2Row note) async {
    try {
      final int accountRevision = _accountRevision;
      final int epochRevision = noteCoverEpochRevision.value;
      if (!_sameBinding(accountRevision, epochRevision)) return null;
      final RecordV2Row? live = await _sameLiveNote(database, note);
      if (live == null || !await _allowed(live)) return null;
      final NoteCoverScope? scope = await scopeProvider.resolve(
        database: database,
      );
      final NoteCoverArt? art = await preferences.read(
        scope: scope,
        note: live,
      );
      if (art == null) return null;
      if (!_sameBinding(accountRevision, epochRevision)) return null;
      final RecordV2Row? stillLive = await _sameLiveNote(database, live);
      if (stillLive == null || !await _allowed(stillLive)) return null;
      final NoteCoverScope? stillScope = await scopeProvider.resolve(
        database: database,
      );
      return stillScope == scope && _sameBinding(accountRevision, epochRevision)
          ? art
          : null;
    } on Object {
      return null;
    }
  }

  /// 在展示选择器前固定归属；选择期间换账号、伙伴、资料或撤权后不能提交。
  Future<NoteCoverWriteTicket?> prepareWrite(
    RecordsDatabase database,
    RecordV2Row note,
    NoteCoverArt? art,
  ) async {
    try {
      final int accountRevision = _accountRevision;
      final int epochRevision = noteCoverEpochRevision.value;
      if (!_sameBinding(accountRevision, epochRevision)) return null;
      final RecordV2Row? live = await _sameLiveNote(database, note);
      if (live == null || !await _allowed(live)) return null;
      final NoteCoverScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null || !scope.isValid) return null;
      final String? epoch = await preferences.currentEpoch(
        expectedRevision: epochRevision,
      );
      if (epoch == null || !_sameBinding(accountRevision, epochRevision)) {
        return null;
      }
      return NoteCoverWriteTicket._(
        note: live,
        scope: scope,
        art: art,
        epoch: epoch,
        epochRevision: epochRevision,
        accountRevision: accountRevision,
      );
    } on Object {
      return null;
    }
  }

  /// 只把选择写进打开选择器时固定的范围，不跟随中途变化的新账号。
  Future<NoteCoverWriteResult> commitWrite(
    RecordsDatabase database,
    NoteCoverWriteTicket ticket,
  ) async {
    try {
      if (!_sameBinding(ticket.accountRevision, ticket.epochRevision)) {
        return NoteCoverWriteResult.unavailable;
      }
      final RecordV2Row? live = await _sameLiveNote(database, ticket.note);
      if (live == null) return NoteCoverWriteResult.unavailable;
      if (!await _allowed(live)) return NoteCoverWriteResult.denied;
      final NoteCoverScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null ||
          scope != ticket.scope ||
          !_sameBinding(ticket.accountRevision, ticket.epochRevision)) {
        return NoteCoverWriteResult.unavailable;
      }
      final String? epoch = await preferences.currentEpoch(
        expectedRevision: ticket.epochRevision,
      );
      if (epoch != ticket.epoch ||
          !_sameBinding(ticket.accountRevision, ticket.epochRevision)) {
        return NoteCoverWriteResult.unavailable;
      }
      final NoteCoverWriteResult result = await _persist(
        live,
        ticket.scope,
        ticket.art,
        epoch: ticket.epoch,
        epochRevision: ticket.epochRevision,
        accountRevision: ticket.accountRevision,
      );
      if (!result.ok) {
        return _sameBinding(ticket.accountRevision, ticket.epochRevision)
            ? result
            : NoteCoverWriteResult.unavailable;
      }
      final RecordV2Row? after = await _sameLiveNote(database, live);
      if (after == null) return NoteCoverWriteResult.unavailable;
      if (!await _allowed(after)) return NoteCoverWriteResult.denied;
      final NoteCoverScope? afterScope = await scopeProvider.resolve(
        database: database,
      );
      return afterScope == ticket.scope &&
              _sameBinding(ticket.accountRevision, ticket.epochRevision)
          ? result
          : NoteCoverWriteResult.unavailable;
    } on Object {
      return _sameBinding(ticket.accountRevision, ticket.epochRevision)
          ? NoteCoverWriteResult.writeFailed
          : NoteCoverWriteResult.unavailable;
    }
  }

  Future<NoteCoverWriteResult> write(
    RecordsDatabase database,
    RecordV2Row note,
    NoteCoverArt? art,
  ) async {
    try {
      final int accountRevision = _accountRevision;
      final int epochRevision = noteCoverEpochRevision.value;
      if (!_sameBinding(accountRevision, epochRevision)) {
        return NoteCoverWriteResult.unavailable;
      }
      final RecordV2Row? live = await _sameLiveNote(database, note);
      if (live == null) return NoteCoverWriteResult.unavailable;
      if (!await _allowed(live)) return NoteCoverWriteResult.denied;
      final NoteCoverScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null ||
          !scope.isValid ||
          !_sameBinding(accountRevision, epochRevision)) {
        return NoteCoverWriteResult.unavailable;
      }
      final String? epoch = await preferences.currentEpoch(
        expectedRevision: epochRevision,
      );
      if (epoch == null || !_sameBinding(accountRevision, epochRevision)) {
        return NoteCoverWriteResult.unavailable;
      }
      final NoteCoverWriteResult result = await _persist(
        live,
        scope,
        art,
        epoch: epoch,
        epochRevision: epochRevision,
        accountRevision: accountRevision,
      );
      if (!result.ok) {
        return _sameBinding(accountRevision, epochRevision)
            ? result
            : NoteCoverWriteResult.unavailable;
      }
      final RecordV2Row? after = await _sameLiveNote(database, live);
      if (after == null) return NoteCoverWriteResult.unavailable;
      if (!await _allowed(after)) return NoteCoverWriteResult.denied;
      final NoteCoverScope? afterScope = await scopeProvider.resolve(
        database: database,
      );
      return afterScope == scope && _sameBinding(accountRevision, epochRevision)
          ? result
          : NoteCoverWriteResult.unavailable;
    } on Object {
      return NoteCoverWriteResult.writeFailed;
    }
  }

  Future<NoteCoverWriteResult> _persist(
    RecordV2Row live,
    NoteCoverScope scope,
    NoteCoverArt? art, {
    required String epoch,
    required int epochRevision,
    required int accountRevision,
  }) async {
    final bool wrote = await preferences.write(
      scope: scope,
      note: live,
      art: art,
      expectedEpoch: epoch,
      expectedRevision: epochRevision,
      stillValid: () => _accountRevision == accountRevision,
    );
    if (!wrote) return NoteCoverWriteResult.writeFailed;
    return art == null
        ? NoteCoverWriteResult.removed
        : NoteCoverWriteResult.saved;
  }

  Future<RecordV2Row?> _sameLiveNote(
    RecordsDatabase database,
    RecordV2Row note,
  ) async {
    if (!NoteCoverPreferences.isEligibleNote(note)) return null;
    final RecordV2Row? live = await (database.select(
      database.recordsV2,
    )..where((row) => row.id.equals(note.id))).getSingleOrNull();
    if (live == null ||
        live.deletedAt != null ||
        live.typeKey != 'note' ||
        live.id != note.id ||
        live.createdAt.toUtc() != note.createdAt.toUtc()) {
      return null;
    }
    return live;
  }

  Future<bool> _allowed(RecordV2Row note) async {
    final NoteCoverAccessCheck? check = accessCheck;
    if (check == null) return true;
    try {
      return await check(note);
    } on Object {
      return false;
    }
  }
}
