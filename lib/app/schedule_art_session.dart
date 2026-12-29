/// 手机与桌面共用的日程题画读取、保存与绑定核对。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteUser;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../business/tasks/schedule_art_preferences.dart';
import '../core/config/app_edition.dart';
import '../core/partner/companion_profile.dart';
import '../core/storage/note_cover_epoch.dart';
import '../data/db/databases.dart';
import '../data/partner_data_layer.dart';
import '../remote/host_link.dart';
import '../remote/remote_session_port.dart';
import 'runtime/app_runtime_container.dart';

abstract interface class ScheduleArtScopeProvider {
  Future<ScheduleArtScope?> resolve({TaskDatabase? database});
}

abstract interface class ScheduleArtScopeGuard {
  bool isScopeCurrent(ScheduleArtScope scope, TaskDatabase database);
}

typedef ScheduleArtAccessCheck = FutureOr<bool> Function(TaskRow task);

enum ScheduleArtWriteResult {
  saved,
  removed,
  unavailable,
  denied,
  writeFailed;

  bool get ok => this == saved || this == removed;
}

/// 打开选择器前固定账号、伙伴、真实任务库与日程的稳定身份。
final class ScheduleArtWriteTicket {
  const ScheduleArtWriteTicket._({
    required this.task,
    required this.scope,
    required this.art,
    required this.epoch,
    required this.epochRevision,
    required this.accountRevision,
  });

  final TaskRow task;
  final ScheduleArtScope scope;
  final ScheduleArt? art;
  final String epoch;
  final int epochRevision;
  final int accountRevision;

  ScheduleArtWriteTicket withArt(ScheduleArt? next) => ScheduleArtWriteTicket._(
    task: task,
    scope: scope,
    art: next,
    epoch: epoch,
    epochRevision: epochRevision,
    accountRevision: accountRevision,
  );
}

/// 当前安装、当前账号、活跃伙伴与真实任务资料库组成的稳定范围。
final class ScheduleArtRuntimeScopeProvider
    implements ScheduleArtScopeProvider, ScheduleArtScopeGuard {
  ScheduleArtRuntimeScopeProvider({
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

  static const String installationKey = 'schedule.art.installation.v1';

  RemoteSessionPort? _boundAccountPort;
  bool _requiresRemoteAccount = false;

  @override
  Future<ScheduleArtScope?> resolve({TaskDatabase? database}) async {
    try {
      final String? persona = _resolvePersona();
      if (persona == null) return null;
      final String? store = _storeScope(database);
      if (store == null) return null;
      final SharedPreferences prefs =
          preferences ?? await SharedPreferences.getInstance();
      final String? installation = await _installationId(prefs);
      if (installation == null) return null;
      final String? account = await _account(installation);
      if (account == null) return null;
      final ScheduleArtScope scope = ScheduleArtScope(
        account: account,
        persona: persona,
        store: store,
      );
      return scope.isValid ? scope : null;
    } on Object {
      return null;
    }
  }

  String? _resolvePersona() {
    final String override = (personaOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    try {
      final PartnerDataLayer? layer =
          AppRuntimeContainer.instance.partnerDataLayer;
      if (layer == null) return null;
      final Set<String> keys = layer.personaKeys;
      final String active = CompanionProfileStore.activePersonaKey.trim();
      if (active.isEmpty || !keys.contains(active)) return null;
      return active;
    } on Object {
      return null;
    }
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
      'schedule-art',
      'account',
      server.origin,
      (user.provider ?? '').trim(),
      account,
      installation,
    ]);
    return 'account:$digest';
  }

  String _localAccount(String installation) =>
      'local:${_digest(<String>[AppEdition.package, 'schedule-art', 'local', installation])}';

  bool _serverMatches(RemoteSessionPort port, Uri server) {
    try {
      return port.lastError?.kind != HostLinkErrorKind.authRequired &&
          port.settings.serverUrl.origin == server.origin;
    } on Object {
      return false;
    }
  }

  String? _storeScope(TaskDatabase? database) {
    final String override = (storeOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    if (database == null) return null;
    PartnerDataLayer? layer;
    try {
      layer = AppRuntimeContainer.instance.partnerDataLayer;
    } on Object {
      return null;
    }
    if (layer == null) return null;
    final String filesDir = layer.filesDir.trim();
    if (filesDir.isEmpty) return null;
    if (!identical(layer.taskDatabase, database)) return null;
    final String recovery = noteCoverRecoveryMarker(filesDir);
    final String material = recovery.isEmpty
        ? 'dir:$filesDir'
        : 'dir:$filesDir|$recovery';
    return 'store:${_digest(<String>[AppEdition.package, 'schedule-art-store', material])}';
  }

  @override
  bool isScopeCurrent(ScheduleArtScope scope, TaskDatabase database) {
    if (!scope.isValid) return false;
    try {
      final String? persona = _resolvePersona();
      if (persona == null || persona != scope.persona) return false;
      final String? store = _storeScope(database);
      if (store == null || store != scope.store) return false;
      final String accountOverrideValue = (accountOverride ?? '').trim();
      if (accountOverrideValue.isEmpty) {
        final RemoteSessionPort? port =
            portProvider?.call() ??
            AppRuntimeContainer.instance.remoteSessionPort;
        if (port == null) {
          if (_requiresRemoteAccount) return false;
        } else {
          if (!identical(port, _boundAccountPort)) return false;
          if (port.lastError?.kind == HostLinkErrorKind.authRequired) {
            return false;
          }
        }
      }
      return true;
    } on Object {
      return false;
    }
  }

  static String _digest(List<String> parts) =>
      sha256.convert(utf8.encode(parts.join('\n'))).toString();
}

/// 页面只通过本类读写日程题画；范围、权限、伙伴或库变化都会重新核对。
final class ScheduleArtSession {
  ScheduleArtSession({
    required this.preferences,
    required this.scopeProvider,
    this.accessCheck,
  });

  static final ScheduleArtSession shared = ScheduleArtSession(
    preferences: ScheduleArtPreferences.shared,
    scopeProvider: ScheduleArtRuntimeScopeProvider(),
  );

  final ScheduleArtPreferences preferences;
  final ScheduleArtScopeProvider scopeProvider;
  final ScheduleArtAccessCheck? accessCheck;

  int get _accountRevision =>
      AppRuntimeContainer.instance.remoteAccountRevision.value;

  bool _sameBinding(int accountRevision, int epochRevision) =>
      accountRevision == _accountRevision &&
      noteCoverEpochGuardCurrent(epochRevision);

  bool _scopeStillCurrent(ScheduleArtScope scope, TaskDatabase database) {
    final ScheduleArtScopeProvider provider = scopeProvider;
    return provider is! ScheduleArtScopeGuard ||
        (provider as ScheduleArtScopeGuard).isScopeCurrent(scope, database);
  }

  Future<bool> _writeStillValidAsync({
    required TaskDatabase database,
    required TaskRow live,
    required ScheduleArtScope scope,
    required int accountRevision,
    required int epochRevision,
  }) async {
    if (!_sameBinding(accountRevision, epochRevision)) return false;
    if (!_scopeStillCurrent(scope, database)) return false;
    final TaskRow? after = await _sameLiveTask(database, live);
    if (after == null || !await _allowed(after)) return false;
    final ScheduleArtScope? afterScope = await scopeProvider.resolve(
      database: database,
    );
    return afterScope == scope &&
        await _allowed(after) &&
        _sameBinding(accountRevision, epochRevision) &&
        _scopeStillCurrent(scope, database);
  }

  Future<ScheduleArtWriteResult> _failureResult({
    required TaskDatabase database,
    required TaskRow live,
    required ScheduleArtScope scope,
    required int accountRevision,
    required int epochRevision,
    required ScheduleArtWriteResult failure,
  }) async {
    if (!_sameBinding(accountRevision, epochRevision)) {
      return ScheduleArtWriteResult.unavailable;
    }
    if (!_scopeStillCurrent(scope, database)) {
      return ScheduleArtWriteResult.unavailable;
    }
    final TaskRow? after = await _sameLiveTask(database, live);
    if (after == null) return ScheduleArtWriteResult.unavailable;
    if (!await _allowed(after)) return ScheduleArtWriteResult.denied;
    final ScheduleArtScope? afterScope = await scopeProvider.resolve(
      database: database,
    );
    if (afterScope != scope ||
        !_sameBinding(accountRevision, epochRevision) ||
        !_scopeStillCurrent(scope, database)) {
      return ScheduleArtWriteResult.unavailable;
    }
    final bool stillAllowed = await _allowed(after);
    return stillAllowed ? failure : ScheduleArtWriteResult.denied;
  }

  Future<ScheduleArt?> read(TaskDatabase database, TaskRow task) async {
    try {
      final int accountRevision = _accountRevision;
      final int epochRevision = noteCoverEpochRevision.value;
      if (!_sameBinding(accountRevision, epochRevision)) return null;
      final TaskRow? live = await _sameLiveTask(database, task);
      if (live == null || !await _allowed(live)) return null;
      final ScheduleArtScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null ||
          !scope.isValid ||
          !_scopeStillCurrent(scope, database)) {
        return null;
      }
      final ScheduleArt? art = await preferences.read(scope: scope, task: live);
      if (art == null) return null;
      if (!_sameBinding(accountRevision, epochRevision)) return null;
      final TaskRow? stillLive = await _sameLiveTask(database, live);
      if (stillLive == null || !await _allowed(stillLive)) return null;
      final ScheduleArtScope? stillScope = await scopeProvider.resolve(
        database: database,
      );
      return stillScope == scope &&
              await _allowed(stillLive) &&
              _sameBinding(accountRevision, epochRevision) &&
              _scopeStillCurrent(scope, database)
          ? art
          : null;
    } on Object {
      return null;
    }
  }

  /// 在展示选择器前固定归属；选择期间换账号、伙伴或库后不能提交。
  Future<ScheduleArtWriteTicket?> prepareWrite(
    TaskDatabase database,
    TaskRow task,
    ScheduleArt? art,
  ) async {
    try {
      final int accountRevision = _accountRevision;
      final int epochRevision = noteCoverEpochRevision.value;
      if (!_sameBinding(accountRevision, epochRevision)) return null;
      final TaskRow? live = await _sameLiveTask(database, task);
      if (live == null || !await _allowed(live)) return null;
      final ScheduleArtScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null ||
          !scope.isValid ||
          !_scopeStillCurrent(scope, database)) {
        return null;
      }
      final String? epoch = await preferences.currentEpoch(
        expectedRevision: epochRevision,
      );
      if (epoch == null || !_sameBinding(accountRevision, epochRevision)) {
        return null;
      }
      final TaskRow? afterLive = await _sameLiveTask(database, live);
      if (afterLive == null || !await _allowed(afterLive)) return null;
      final ScheduleArtScope? afterScope = await scopeProvider.resolve(
        database: database,
      );
      if (afterScope != scope ||
          !await _allowed(afterLive) ||
          !_sameBinding(accountRevision, epochRevision) ||
          !_scopeStillCurrent(scope, database)) {
        return null;
      }
      return ScheduleArtWriteTicket._(
        task: afterLive,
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

  /// 只把选择写进打开选择器时固定的范围，不跟随中途变化的新范围。
  Future<ScheduleArtWriteResult> commitWrite(
    TaskDatabase database,
    ScheduleArtWriteTicket ticket,
  ) async {
    try {
      if (!_sameBinding(ticket.accountRevision, ticket.epochRevision)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final TaskRow? live = await _sameLiveTask(database, ticket.task);
      if (live == null) return ScheduleArtWriteResult.unavailable;
      if (!await _allowed(live)) return ScheduleArtWriteResult.denied;
      final ScheduleArtScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null ||
          scope != ticket.scope ||
          !_sameBinding(ticket.accountRevision, ticket.epochRevision) ||
          !_scopeStillCurrent(scope, database)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final String? epoch = await preferences.currentEpoch(
        expectedRevision: ticket.epochRevision,
      );
      if (epoch != ticket.epoch ||
          !_sameBinding(ticket.accountRevision, ticket.epochRevision) ||
          !_scopeStillCurrent(ticket.scope, database)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final ScheduleArtWriteResult result = await _persist(
        database,
        live,
        ticket.scope,
        ticket.art,
        epoch: ticket.epoch,
        epochRevision: ticket.epochRevision,
        accountRevision: ticket.accountRevision,
      );
      if (!result.ok) {
        return await _failureResult(
          database: database,
          live: live,
          scope: ticket.scope,
          accountRevision: ticket.accountRevision,
          epochRevision: ticket.epochRevision,
          failure: result,
        );
      }
      final TaskRow? after = await _sameLiveTask(database, live);
      if (after == null) return ScheduleArtWriteResult.unavailable;
      if (!await _allowed(after)) return ScheduleArtWriteResult.denied;
      final ScheduleArtScope? afterScope = await scopeProvider.resolve(
        database: database,
      );
      return afterScope == ticket.scope &&
              await _allowed(after) &&
              _sameBinding(ticket.accountRevision, ticket.epochRevision) &&
              _scopeStillCurrent(ticket.scope, database)
          ? result
          : ScheduleArtWriteResult.unavailable;
    } on Object {
      return _sameBinding(ticket.accountRevision, ticket.epochRevision)
          ? ScheduleArtWriteResult.writeFailed
          : ScheduleArtWriteResult.unavailable;
    }
  }

  Future<ScheduleArtWriteResult> write(
    TaskDatabase database,
    TaskRow task,
    ScheduleArt? art,
  ) async {
    try {
      final int accountRevision = _accountRevision;
      final int epochRevision = noteCoverEpochRevision.value;
      if (!_sameBinding(accountRevision, epochRevision)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final TaskRow? live = await _sameLiveTask(database, task);
      if (live == null) return ScheduleArtWriteResult.unavailable;
      if (!await _allowed(live)) return ScheduleArtWriteResult.denied;
      final ScheduleArtScope? scope = await scopeProvider.resolve(
        database: database,
      );
      if (scope == null ||
          !scope.isValid ||
          !_sameBinding(accountRevision, epochRevision) ||
          !_scopeStillCurrent(scope, database)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final String? epoch = await preferences.currentEpoch(
        expectedRevision: epochRevision,
      );
      if (epoch == null || !_sameBinding(accountRevision, epochRevision)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final TaskRow? afterEpoch = await _sameLiveTask(database, live);
      if (afterEpoch == null) return ScheduleArtWriteResult.unavailable;
      if (!await _allowed(afterEpoch)) return ScheduleArtWriteResult.denied;
      final ScheduleArtScope? afterEpochScope = await scopeProvider.resolve(
        database: database,
      );
      if (afterEpochScope != scope ||
          !_sameBinding(accountRevision, epochRevision) ||
          !_scopeStillCurrent(scope, database)) {
        return ScheduleArtWriteResult.unavailable;
      }
      final ScheduleArtWriteResult result = await _persist(
        database,
        afterEpoch,
        scope,
        art,
        epoch: epoch,
        epochRevision: epochRevision,
        accountRevision: accountRevision,
      );
      if (!result.ok) {
        return await _failureResult(
          database: database,
          live: live,
          scope: scope,
          accountRevision: accountRevision,
          epochRevision: epochRevision,
          failure: result,
        );
      }
      final TaskRow? after = await _sameLiveTask(database, live);
      if (after == null) return ScheduleArtWriteResult.unavailable;
      if (!await _allowed(after)) return ScheduleArtWriteResult.denied;
      final ScheduleArtScope? afterScope = await scopeProvider.resolve(
        database: database,
      );
      return afterScope == scope &&
              await _allowed(after) &&
              _sameBinding(accountRevision, epochRevision) &&
              _scopeStillCurrent(scope, database)
          ? result
          : ScheduleArtWriteResult.unavailable;
    } on Object {
      return ScheduleArtWriteResult.writeFailed;
    }
  }

  Future<ScheduleArtWriteResult> _persist(
    TaskDatabase database,
    TaskRow live,
    ScheduleArtScope scope,
    ScheduleArt? art, {
    required String epoch,
    required int epochRevision,
    required int accountRevision,
  }) async {
    final bool wrote = await preferences.write(
      scope: scope,
      task: live,
      art: art,
      expectedEpoch: epoch,
      expectedRevision: epochRevision,
      stillValid: () =>
          _accountRevision == accountRevision &&
          _scopeStillCurrent(scope, database),
      stillValidAsync: () => _writeStillValidAsync(
        database: database,
        live: live,
        scope: scope,
        accountRevision: accountRevision,
        epochRevision: epochRevision,
      ),
    );
    if (!wrote) return ScheduleArtWriteResult.writeFailed;
    return art == null
        ? ScheduleArtWriteResult.removed
        : ScheduleArtWriteResult.saved;
  }

  Future<TaskRow?> _sameLiveTask(TaskDatabase database, TaskRow task) async {
    if (!ScheduleArtPreferences.isEligibleTask(task)) return null;
    final TaskRow? live = await (database.select(
      database.tasks,
    )..where((row) => row.id.equals(task.id))).getSingleOrNull();
    if (live == null ||
        !ScheduleArtPreferences.isEligibleTask(live) ||
        live.id != task.id ||
        live.createdAt.toUtc() != task.createdAt.toUtc()) {
      return null;
    }
    return live;
  }

  Future<bool> _allowed(TaskRow task) async {
    final ScheduleArtAccessCheck? check = accessCheck;
    if (check == null) return true;
    try {
      final bool allowed = await check(task);
      return allowed;
    } on Object {
      return false;
    }
  }
}
