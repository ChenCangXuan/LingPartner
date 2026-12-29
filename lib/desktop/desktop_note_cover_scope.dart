import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../business/notes/note_cover_preferences.dart';
import 'storage_root.dart';

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

/// Keeps desktop cover choices within the verified local user, channel and
/// private vault. The random vault id is already stored in the vault marker.
NoteCoverScope desktopNoteCoverScope({
  required DesktopChannel channel,
  required String user,
  required String vaultId,
}) {
  final String cleanUser = user.trim();
  final String cleanVault = vaultId.trim();
  if (cleanUser.isEmpty || cleanVault.isEmpty) {
    return const NoteCoverScope(
      account: '',
      persona: 'desktop-notes',
      store: '',
    );
  }
  return NoteCoverScope(
    account:
        'windows:${channel.name}:${_digest('$cleanUser\n${channel.name}')}',
    persona: 'desktop-notes',
    store: 'vault:${_digest('$cleanVault\n${channel.name}')}',
  );
}
