part of 'partner_message_list.dart';

typedef _HistoryReading = ({
  double pixels,
  double viewport,
  double contentSpan,
  Object layout,
});

/// Remembers a historical line through a real viewport clamp, without
/// extending the scroll range or leaving extra space beneath the messages.
class _PartnerHistoryAnchor {
  _PartnerHistoryAnchor(this._kernel);

  final PartnerScrollKernel _kernel;
  ScrollPosition? _source;
  double? _viewport;
  _HistoryReading? _reading;
  _HistoryReading? _clamped;
  Object? _restoreTicket;

  void clear() {
    _reading = null;
    _clamped = null;
    _restoreTicket = null;
  }

  void detach() {
    _source?.isScrollingNotifier.removeListener(_activityChanged);
    _source = null;
    _viewport = null;
    clear();
  }

  void _activityChanged() {
    if (_source?.isScrollingNotifier.value == true &&
        !_kernel._programmaticJump) {
      clear();
    }
  }

  _HistoryReading? _read(ScrollPosition position) {
    if (_kernel.pinnedToBottom ||
        !position.hasContentDimensions ||
        !position.hasViewportDimension ||
        !position.pixels.isFinite ||
        !position.maxScrollExtent.isFinite ||
        position.outOfRange) {
      return null;
    }
    final layout = _kernel.readHistoryLayout();
    if (layout == null) return null;
    return (
      pixels: position.pixels,
      viewport: position.viewportDimension,
      contentSpan:
          position.maxScrollExtent -
          position.minScrollExtent +
          position.viewportDimension,
      layout: layout,
    );
  }

  bool _sameLayout(_HistoryReading before, _HistoryReading after) =>
      before.layout == after.layout &&
      (before.contentSpan - after.contentSpan).abs() <= AppSpacing.hairline;

  // Natural layout correction uses correctPixels, which does not notify the
  // controller. Remember real movement before a dimensions notification can
  // see only the already-clamped offset.
  void scrolled(ScrollPosition position) {
    if (!identical(position, _source)) return;
    clear();
    _reading = _read(position);
  }

  bool update(ScrollPosition position) {
    if (!identical(position, _source)) {
      detach();
      _source = position;
      position.isScrollingNotifier.addListener(_activityChanged);
    }
    final previousViewport = _viewport;
    final viewport = _viewport = position.viewportDimension;
    final resized = previousViewport != null && previousViewport != viewport;
    final current = _read(position);
    if (current == null || position.isScrollingNotifier.value) {
      clear();
      // A drag may relayout lazy cells just before the finger lifts. Its
      // latest real offset can seed a future resize, but never an owed jump.
      _reading = current;
      return resized;
    }

    final before = _reading;
    final clamped = _clamped;
    if (clamped != null && !_sameLayout(clamped, current)) {
      clear();
      _reading = current;
      return resized;
    }
    _reading = current;
    if (resized &&
        clamped == null &&
        before != null &&
        _sameLayout(before, current) &&
        viewport > before.viewport &&
        before.pixels > position.maxScrollExtent &&
        (position.pixels - position.maxScrollExtent).abs() <=
            AppSpacing.hairline) {
      _clamped = before;
    }
    final restore = _clamped;
    if (previousViewport != null &&
        viewport < previousViewport &&
        restore != null &&
        _reachable(position, restore)) {
      _schedule(position, restore);
    }
    return resized;
  }

  bool _reachable(ScrollPosition position, _HistoryReading target) =>
      target.pixels >= position.minScrollExtent &&
      target.pixels <= position.maxScrollExtent;

  void _schedule(ScrollPosition position, _HistoryReading target) {
    if (_restoreTicket != null) return;
    final ticket = _restoreTicket = Object();
    WidgetsBinding.instance.scheduleFrame();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!identical(ticket, _restoreTicket)) return;
      _restoreTicket = null;
      if (!identical(position, _source) ||
          _kernel._scroll.positions.length != 1 ||
          !identical(position, _kernel._scroll.position) ||
          position.isScrollingNotifier.value) {
        clear();
        return;
      }
      final current = _read(position);
      if (current == null || !_sameLayout(target, current)) {
        clear();
        return;
      }
      if (!_reachable(position, target)) return;

      clear();
      if (position.pixels != target.pixels) {
        _kernel._programmaticJump = true;
        try {
          position.jumpTo(target.pixels);
        } finally {
          _kernel._programmaticJump = false;
        }
      }
      _reading = _read(position);
    });
  }
}
