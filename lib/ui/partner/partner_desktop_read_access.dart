part of 'partner_desktop_source.dart';

/// 阅读页盖住聊天页后只保留原对话的只读核实。一次阅读失效后不因重连重新展示。
extension DesktopReadAccess on DesktopConversation {
  bool get _verifyWhileReading =>
      _foreground &&
      !_denied &&
      _current() &&
      _viewers.any((entry) => entry.value);

  bool get _mayRead => _poll || _verifyWhileReading;

  Future<T> whileReading<T>(
    Future<T> Function(ValueListenable<bool> access) open,
  ) async {
    final access = ValueNotifier(_foreground && !_denied && _current());
    _viewers.add(access);
    if (!_poll) _schedule();
    try {
      return await open(access);
    } finally {
      _viewers.remove(access);
      access.dispose();
      if (!_mayRead) _timer?.cancel();
    }
  }

  void _invalidateViewers() {
    for (final access in _viewers.toList()) {
      access.value = false;
    }
  }
}
