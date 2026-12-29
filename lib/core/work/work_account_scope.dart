import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../config/app_edition.dart';
import 'work_types.dart';

/// Canonical storage scopes shared by the lead roster and work ownership.
///
/// These identify *where* rows live. They are not the authorization proof.
/// Account names and arbitrary display identifiers never act as authorization.
/// A remote scope binds the app edition, trusted server origin, sign-in
/// provider and account. It deliberately does not bind the client installation:
/// that would move every row written by an earlier release to a scope nobody
/// can prove, and the durable storage identity must stay stable across
/// upgrades. Installation isolation is enforced by the authenticated proof
/// callers must present, never by relocating stored rows.
/// Local rosters stay in a separate installation-scoped space and cannot
/// borrow an account scope.
abstract final class WorkAccountScope {
  static const String accountPrefix = 'account:';
  static const String localPrefix = 'local:';

  /// The scope material used by the released versions.
  ///
  /// Keep the exact field order and separator. Changing either one silently
  /// orphans every roster already on disk.
  static String accountMaterial({
    required Uri serverUrl,
    String? provider,
    required String account,
  }) => <String>[
    AppEdition.package,
    serverUrl.origin,
    (provider ?? '').trim(),
    account.trim(),
  ].join('\n');

  static String account({
    required Uri serverUrl,
    String? provider,
    required String account,
  }) {
    final String cleanAccount = account.trim();
    final String scheme = serverUrl.scheme.toLowerCase();
    if (cleanAccount.isEmpty ||
        (scheme != 'http' && scheme != 'https') ||
        !serverUrl.hasAuthority ||
        serverUrl.host.isEmpty) {
      throw const FormatException('invalid remote account scope');
    }
    final String material = accountMaterial(
      serverUrl: serverUrl,
      provider: provider,
      account: cleanAccount,
    );
    return '$accountPrefix${sha256.convert(utf8.encode(material))}';
  }

  static String local(String installationId) {
    final String clean = installationId.trim();
    if (clean.isEmpty || clean.length > 256) {
      throw const FormatException('invalid local installation identity');
    }
    final String material = <String>[AppEdition.package, clean].join('\n');
    return '$localPrefix${sha256.convert(utf8.encode(material))}';
  }
}

/// One authenticated connection proven to belong to exactly one roster scope
/// and exactly one durable work source.
///
/// The roster keeps its released storage key and the work graph keeps its own
/// released key. Neither is moved or rewritten. This value is the only bridge
/// between the two, so a caller can ask which roster belongs to a work without
/// guessing from an account string.
///
/// A link is only ever built from one live authenticated connection that
/// carries the exact sign-in installation, the connected computer and its
/// durable storage scope. Anything weaker is not a link: callers must then
/// leave existing data untouched and fail closed rather than fall back to a
/// scope nobody proved.
final class ProvenAccountLink {
  const ProvenAccountLink({
    required this.rosterAccount,
    required this.workAccount,
    required this.persona,
    required this.installation,
    required this.serverOrigin,
    required this.provider,
    required this.host,
    required this.service,
  });

  /// Derives a link from one authenticated connection.
  ///
  /// Returns null when the account, the client installation, the connected
  /// computer, the durable storage scope or the companion is missing, or when
  /// the server cannot form a roster scope. Every part is required because the
  /// same account name on another server, another sign-in provider, another
  /// installation or another companion must never resolve to this roster by
  /// name alone.
  static ProvenAccountLink? prove({
    required Uri serverUrl,
    String? provider,
    required String account,
    required String installation,
    required String persona,
    required String host,
    required String service,
  }) {
    final String cleanAccount = account.trim();
    final String cleanInstallation = installation.trim();
    final String cleanPersona = persona.trim();
    final String cleanHost = host.trim();
    final String cleanService = service.trim();
    if (cleanAccount.isEmpty ||
        cleanInstallation.isEmpty ||
        cleanPersona.isEmpty ||
        cleanHost.isEmpty ||
        cleanService.isEmpty) {
      return null;
    }
    final String roster;
    try {
      roster = WorkAccountScope.account(
        serverUrl: serverUrl,
        provider: provider,
        account: cleanAccount,
      );
    } on FormatException {
      return null;
    }
    return ProvenAccountLink(
      rosterAccount: roster,
      workAccount: cleanAccount,
      persona: cleanPersona,
      installation: cleanInstallation,
      serverOrigin: serverUrl.origin,
      provider: (provider ?? '').trim(),
      host: cleanHost,
      service: cleanService,
    );
  }

  /// Where roster rows for this connection live.
  final String rosterAccount;

  /// Where work rows for this connection live.
  final String workAccount;

  /// The companion this link was proven for.
  final String persona;

  /// What the link was proven from, kept for audit and for messages.
  final String installation;
  final String serverOrigin;
  final String provider;
  final String host;
  final String service;

  /// Whether [scope] is exactly the work scope this link was proven for.
  ///
  /// A link never widens a work to another account or another companion.
  bool coversWork(WorkScope scope) =>
      scope.account == workAccount && scope.persona == persona;

  /// Whether this link was proven for the computer and durable storage scope a
  /// writer claims as its source.
  bool coversSource({
    required String account,
    required String device,
    required String service,
  }) =>
      account == workAccount && device == host && service == this.service;
}
