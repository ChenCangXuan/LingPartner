part of 'codex_readonly_session.dart';

final class _Page {
  const _Page(this.items, this.nextCursor);
  final List<Object?> items;
  final String? nextCursor;
}

_Page _page(CodexObject result, int limit) {
  final data = result['data'];
  final cursor = result['nextCursor'];
  if (data is! List ||
      data.length > limit ||
      cursor != null && (cursor is! String || cursor.isEmpty)) {
    throw const CodexReadOnlyFailure('invalid-page');
  }
  return _Page(data, cursor as String?);
}

void _checkLimit(int limit) {
  if (limit < 1 || limit > _maxPageItems) {
    throw const CodexReadOnlyFailure('invalid-limit');
  }
}

void _checkCursor(String? cursor) {
  if (cursor != null && (cursor.isEmpty || cursor.length > _maxCursorLength)) {
    throw const CodexReadOnlyFailure('invalid-cursor');
  }
}

String? _threadId(CodexObject? thread) {
  final id = _identity(thread?['id']);
  if (id == null || id.length > _maxThreadIdLength) return null;
  return id;
}

String? _identity(Object? value) =>
    value is String && value.trim().isNotEmpty ? value : null;

String? _version(String userAgent) {
  final match = RegExp(
    r'^[^\s/]+/v?([0-9]+(?:\.[0-9]+){1,3}(?:-[0-9A-Za-z.-]+)?)',
  ).firstMatch(userAgent);
  return match?.group(1);
}

void _validateTransport(CodexInjectedTransport transport) {
  for (final value in [
    transport.sourceId,
    transport.accountId,
    transport.connectionId,
  ]) {
    if (value.trim().isEmpty || value.length > _maxIdentityLength) {
      throw const CodexReadOnlyFailure('invalid-source');
    }
  }
  if (!transport.trustedReadOnly ||
      !transport.trustedProtocolCompatibility ||
      transport.readCapabilities.isEmpty ||
      transport.readCapabilities.any(
        (method) => !_readMethods.contains(method),
      ) ||
      transport.authorizedThreadIds.isEmpty ||
      transport.authorizedThreadIds.any(
        (id) => id.trim().isEmpty || id.length > _maxThreadIdLength,
      )) {
    throw const CodexReadOnlyFailure('capability-required');
  }
  RangeError.checkValueInInterval(
    transport.maxLineBytes,
    1024,
    _maxLineBytes,
    'maxLineBytes',
  );
  RangeError.checkValueInInterval(
    transport.maxQueuedBytes,
    transport.maxLineBytes,
    _maxQueuedBytes,
    'maxQueuedBytes',
  );
  if (transport.requestTimeout <= Duration.zero ||
      transport.requestTimeout > _requestTimeout) {
    throw const CodexReadOnlyFailure('invalid-timeout');
  }
}
