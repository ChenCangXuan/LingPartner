import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart' show RemoteUser;

import '../../../core/partner/companion_profile.dart';
import '../../../core/work/work_account_scope.dart';
import '../../../remote/host_link.dart';
import '../../../remote/remote_session_port.dart';
import '../domain/lead_models.dart';
import 'lead_local_installation.dart';

final class LeadScopeUnavailable implements Exception {
  const LeadScopeUnavailable(this.reason);

  final String reason;

  @override
  String toString() => 'LeadScopeUnavailable($reason)';
}

final class LeadScopeResolver {
  const LeadScopeResolver({
    this.accountOverride,
    this.personaOverride,
    this.portProvider,
    this.timeout = const Duration(seconds: 2),
    this.installationIdOverride,
    this.installationIdProvider,
  });

  final String? accountOverride;
  final String? personaOverride;
  final RemoteSessionPort? Function()? portProvider;
  final Duration timeout;
  final String? installationIdOverride;
  final Future<String> Function()? installationIdProvider;

  Future<LeadScope> resolve(Iterable<String> availablePersonas) async {
    final String persona = _resolvePersona(availablePersonas);
    final String account = await _resolveAccount();
    return LeadScope(account: account, persona: persona);
  }

  /// 显式进入本机负责人空间：不查询远程账号，也不使用共享的
  /// `local:<package>`。同一安装与伙伴得到稳定范围，不同安装、不同伙伴分开。
  Future<LeadScope> resolveLocal(Iterable<String> availablePersonas) async {
    final String persona = _resolvePersona(availablePersonas);
    final String account = await _resolveLocalAccount();
    return LeadScope(account: account, persona: persona);
  }

  String _resolvePersona(Iterable<String> availablePersonas) {
    final String override = (personaOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    final String? active = CompanionProfileStore.resolveActiveKey(
      availablePersonas,
    );
    if (active != null && active.trim().isNotEmpty) return active;
    final String fallback = activeCompanionNotifier.value.activePersonaKey
        .trim();
    return fallback.isEmpty ? 'default' : fallback;
  }

  Future<String> _resolveAccount() async {
    final String override = (accountOverride ?? '').trim();
    if (override.isNotEmpty) return override;
    final RemoteSessionPort? port = portProvider?.call();
    if (port == null) throw const LeadScopeUnavailable('account');
    final RemoteUser? user;
    try {
      user = await port.currentUser().timeout(timeout);
    } on Object {
      throw const LeadScopeUnavailable('account');
    }
    final String account = (user?.account ?? '').trim();
    final String device = (user?.deviceId ?? '').trim();
    final Uri? server = user?.serverUrl;
    final String scheme = (server?.scheme ?? '').toLowerCase();
    if (user == null ||
        account.isEmpty ||
        device.isEmpty ||
        server == null ||
        (scheme != 'http' && scheme != 'https') ||
        !server.hasAuthority ||
        server.host.isEmpty ||
        !_canUseAccount(port, server)) {
      throw const LeadScopeUnavailable('account');
    }
    return WorkAccountScope.account(
      serverUrl: server,
      provider: user.provider,
      account: account,
    );
  }

  Future<String> _resolveLocalAccount() async {
    String installation = (installationIdOverride ?? '').trim();
    if (installation.isEmpty) {
      try {
        installation =
            ((await (installationIdProvider?.call() ??
                    LeadLocalInstallation.readOrCreate()))
                .trim());
      } on Object {
        throw const LeadScopeUnavailable('local-identity');
      }
    }
    if (installation.isEmpty || installation.length > 256) {
      throw const LeadScopeUnavailable('local-identity');
    }
    return WorkAccountScope.local(installation);
  }

  bool _canUseAccount(RemoteSessionPort port, Uri server) {
    try {
      return port.lastError?.kind != HostLinkErrorKind.authRequired &&
          port.settings.serverUrl.origin == server.origin;
    } on Object {
      return false;
    }
  }
}
