import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:path/path.dart' as p;

/// A narrow, explicitly injected reader for a worker-session file. Returning
/// null means the path is only a hint and no bytes were admitted.
abstract interface class WorkRemoteFileReader {
  Future<({Uint8List bytes, String fileName, String versionRef})?> read({
    required String sessionId,
    required String path,
    required int maxBytes,
  });
}

/// Reads one path only after the active Host reports a concrete session cwd
/// and resolves the file inside that cwd. No path is logged. The original
/// session identity is checked again by the caller before and after reads.
final class DshAuthorizedSessionFileReader implements WorkRemoteFileReader {
  const DshAuthorizedSessionFileReader({
    required this.clientOf,
    this.maxFileBytes = 20 * 1024 * 1024,
  });

  final DshClient? Function() clientOf;
  final int maxFileBytes;

  @override
  Future<({Uint8List bytes, String fileName, String versionRef})?> read({
    required String sessionId,
    required String path,
    required int maxBytes,
  }) async {
    final client = clientOf();
    final id = sessionId.trim();
    final hint = path;
    final cap = maxBytes < maxFileBytes ? maxBytes : maxFileBytes;
    if (client == null || id.isEmpty || cap <= 0 || !_usableHint(hint)) {
      return null;
    }
    try {
      final sessions = await client.listSessions();
      final matches = sessions.where((item) => item.sessionId == id).toList();
      if (matches.length != 1) return null;
      final cwd = matches.single.cwd?.trim() ?? '';
      if (!_absoluteRoot(cwd)) return null;
      final resolvedHint = _resolveAgainstRoot(cwd, hint);
      if (resolvedHint == null || !_withinRoot(cwd, resolvedHint)) {
        return null;
      }
      final stat = await client.statFile(id, resolvedHint);
      final absolute = stat.absolutePath.trim();
      final version = stat.version.trim();
      final size = stat.bytes;
      if (absolute.isEmpty ||
          version.isEmpty ||
          size == null ||
          size <= 0 ||
          size > cap ||
          !_withinRoot(cwd, absolute)) {
        return null;
      }
      final bytes = await client.readFileBytes(id, absolute, maxBytes: cap);
      if (bytes.isEmpty || bytes.length != size || bytes.length > cap) {
        return null;
      }
      final again = await client.statFile(id, absolute);
      if (again.version.trim() != version ||
          again.absolutePath.trim() != absolute ||
          again.bytes != size ||
          !_withinRoot(cwd, again.absolutePath)) {
        return null;
      }
      return (bytes: bytes, fileName: _safeName(absolute), versionRef: version);
    } on Object {
      // Never expose a native path or transport message as a material result.
      return null;
    }
  }
}

bool _usableHint(String raw) {
  final value = raw.trim();
  if (value.isEmpty || value.length > 4096 || value.contains('\u0000')) {
    return false;
  }
  final lower = value.toLowerCase();
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('content://') ||
      lower.startsWith('file://') ||
      lower.contains('://')) {
    return false;
  }
  return true;
}

bool _absoluteRoot(String raw) {
  final value = raw.replaceAll('\\', '/');
  if (value.isEmpty) return false;
  if (RegExp(r'^[A-Za-z]:/').hasMatch(value)) return true;
  if (raw.startsWith('\\\\') || value.startsWith('//')) return true;
  return value.startsWith('/');
}

String? _resolveAgainstRoot(String cwd, String hint) {
  final rawCwd = cwd.replaceAll('\\', '/');
  final rawHint = hint.replaceAll('\\', '/');
  if (RegExp(r'^[A-Za-z]:/').hasMatch(rawCwd)) {
    final drive = rawCwd.substring(0, 2).toLowerCase();
    if (RegExp(r'^[A-Za-z]:/').hasMatch(rawHint)) {
      if (rawHint.substring(0, 2).toLowerCase() != drive) {
        return null;
      }
      return p.windows.normalize(rawHint.replaceAll('/', r'\'));
    }
    if (rawHint.startsWith('/')) return null;
    return p.windows.normalize(
      p.windows.join(
        rawCwd.replaceAll('/', r'\'),
        rawHint.replaceAll('/', r'\'),
      ),
    );
  }
  if (rawCwd.startsWith('//')) {
    if (RegExp(r'^[A-Za-z]:/').hasMatch(rawHint)) return null;
    return p.windows.normalize(
      p.windows.join(
        rawCwd.replaceAll('/', r'\'),
        rawHint.replaceAll('/', r'\'),
      ),
    );
  }
  if (RegExp(r'^[A-Za-z]:/').hasMatch(rawHint)) return null;
  if (!rawHint.startsWith('/')) {
    return p.posix.normalize(p.posix.join(rawCwd, rawHint));
  }
  return p.posix.normalize(rawHint);
}

bool _withinRoot(String root, String candidate) {
  final normalizedRoot = root.replaceAll('\\', '/');
  final normalizedCandidate = candidate.replaceAll('\\', '/');
  if (RegExp(r'^[A-Za-z]:/').hasMatch(normalizedRoot) ||
      normalizedRoot.startsWith('//')) {
    final winRoot = p.windows.normalize(normalizedRoot.replaceAll('/', r'\'));
    final winCandidate = p.windows.normalize(
      normalizedCandidate.replaceAll('/', r'\'),
    );
    return winCandidate != winRoot && p.windows.isWithin(winRoot, winCandidate);
  }
  final posixRoot = p.posix.normalize(normalizedRoot);
  final posixCandidate = p.posix.normalize(normalizedCandidate);
  return posixCandidate != posixRoot &&
      p.posix.isWithin(posixRoot, posixCandidate);
}

String _safeName(String raw) {
  final base = p.posix.basename(raw.replaceAll('\\', '/')).trim();
  if (base.isEmpty || base == '.' || base == '..') return 'original';
  return base.length > 255 ? base.substring(0, 255) : base;
}
