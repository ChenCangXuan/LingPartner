part of 'remote_network_details_sheet.dart';

class _DetailsModel extends ChangeNotifier {
  _DetailsModel(
    this.source,
    this.initialPhase,
    this.initialPath,
    this.sample,
    this._initialHostLabel,
  ) {
    final linkSource = source;
    if (linkSource == null) return;
    final initialLink = _link = _anchor = linkSource.probe();
    if (initialLink.hostId == null) _emptyOrigin = initialLink;
    _lane = RemoteNetworkReconnect.of(linkSource.owner)..addListener(_changed);
    _events = linkSource.states.listen((_) => _changed());
    linkSource.ownerChanges?.addListener(_changed);
    _wasWaiting = waiting;
  }

  final RemoteNetworkDetailsSource? source;
  final HostLinkState initialPhase;
  final String initialPath;
  RemoteNetworkStatus? sample;
  RemoteNetworkDetailsLink? _link;
  RemoteNetworkDetailsLink? _anchor;
  RemoteNetworkDetailsLink? _emptyOrigin;
  final String _initialHostLabel;
  String? _confirmedHostLabel;
  RemoteNetworkReconnect? _lane;
  StreamSubscription<HostLinkState>? _events;
  ModalRoute<Object?>? route;
  int _readTicket = 0;
  bool reading = false;
  bool historical = false;
  bool invalid = false;
  bool _closed = false;
  bool _renewed = false;
  String? _hint;
  bool _wasWaiting = false;

  bool get canRead => source?.read != null;
  bool get canReconnect => source?.reconnect != null;
  bool get hasActions => canRead || canReconnect;
  bool get waiting {
    final link = _link;
    return link != null && _lane?.waiting(link) == true;
  }

  bool get submitting {
    final link = _link;
    return link != null && _lane?.submitting(link) == true;
  }

  bool get terminalFailure {
    final link = _link;
    return link != null && _lane?.definitivelyFailed(link) == true;
  }

  bool get isConnected =>
      !invalid &&
      !waiting &&
      !terminalFailure &&
      (source == null
          ? initialPhase == HostLinkState.connected
          : _link?.live == true);

  bool get readEnabled => canRead && isConnected && !reading;
  bool get reconnectEnabled =>
      canReconnect &&
      !invalid &&
      !waiting &&
      !reading &&
      (terminalFailure ||
          phase != HostLinkState.connecting &&
              phase != HostLinkState.reconnecting);

  String get hostSubtitle =>
      _confirmedHostLabel ??
      (_initialHostLabel.isEmpty ? '当前尚未选定电脑' : _initialHostLabel);

  HostLinkState get phase => _link?.phase ?? initialPhase;
  bool get previousSample => sample != null && (historical || !isConnected);
  bool get showEntryDetails => !invalid && !_renewed;
  int? get currentGeneration => _link?.generation;
  String get path {
    if (!isConnected || previousSample) return '';
    if (sample?.path case final RelayPath path) return path.name;
    final current = _link?.currentPath ?? '';
    if (current.isNotEmpty || _renewed) return current;
    return initialPath;
  }

  String get stateText {
    if (invalid) return '连接来源已变化';
    if (terminalFailure) return '连接异常';
    if (waiting && phase == HostLinkState.connected) return '上次状态：已连接';
    return switch (phase) {
      HostLinkState.connected => isConnected ? '已连接' : '连接待确认',
      HostLinkState.connecting => '连接中',
      HostLinkState.reconnecting => '重连中',
      HostLinkState.failed => '连接异常',
      HostLinkState.idle => '未连接',
    };
  }

  String get feedback {
    final link = _link;
    final reconnect = link == null ? null : _lane?.feedback(link);
    if (invalid) return '已不是打开时的连接。请关闭后从当前电脑重新打开。';
    if (!hasActions) return '此入口仅查看连接状态。';
    if (_hint != null) return _hint!;
    if (reconnect != null) return reconnect;
    if (canRead && !isConnected) return '连接确认后可刷新读数。';
    if (canRead && !canReconnect) return '此入口不提供重新连接。';
    if (!canRead && canReconnect) return '此入口不提供刷新读数。';
    return '';
  }

  void _changed() {
    if (_closed) return;
    final linkSource = source;
    if (linkSource == null) return;
    final now = linkSource.probe();
    final previous = _link;
    final origin = _anchor;
    final awaiting = _lane?.waiting(now) == true;
    final adoptsConfiguredHost =
        origin != null && _lane?.mayAdopt(origin, now) == true;
    if (!linkSource.isCurrent() ||
        (origin != null && !origin.samePeer(now) && !adoptsConfiguredHost)) {
      invalid = true;
      sample = null;
      _dropRead();
    } else if (!invalid) {
      final emptyOrigin = _emptyOrigin;
      if (emptyOrigin != null) {
        _confirmedHostLabel ??= _lane?.confirmedTargetLabel(emptyOrigin, now);
      }
      if (adoptsConfiguredHost) _anchor = now;
      if (previous?.sameState(now) != true || awaiting != _wasWaiting) {
        _dropRead();
        historical = sample != null;
        _hint = null;
        if (previous?.sameTransport(now) != true || !now.live || awaiting) {
          _renewed = true;
        }
      }
      _link = now;
      _wasWaiting = awaiting;
    }
    notifyListeners();
  }

  void _dropRead() {
    _readTicket++;
    reading = false;
  }

  bool get _visible => !_closed && route?.isCurrent == true;

  Future<void> refresh() async {
    if (!_visible) return;
    _changed();
    final linkSource = source;
    final start = _link;
    if (linkSource == null || start == null || !readEnabled) return;
    final read = linkSource.read!;
    final ticket = ++_readTicket;
    reading = true;
    _hint = null;
    notifyListeners();
    bool current() =>
        _visible &&
        ticket == _readTicket &&
        !invalid &&
        linkSource.isCurrent() &&
        start.sameState(linkSource.probe()) &&
        _lane?.waiting(start) != true;
    try {
      final result = await read();
      if (!current()) {
        _readDidNotLand(ticket);
        return;
      }
      reading = false;
      if (result != null) {
        sample = result;
        historical = false;
        _hint = result.roundTripTime == null ? '已取得部分读数，暂未取得往返延迟。' : null;
        // Synchronous with the final route/port/host/client/generation check.
        linkSource.onRead?.call(result);
      } else {
        historical = sample != null;
        _hint = historical ? '未取得新读数，仍显示上次读数。' : '暂未取得读数。';
      }
    } on Object {
      if (!current()) {
        _readDidNotLand(ticket);
        return;
      }
      reading = false;
      historical = sample != null;
      _hint = historical ? '暂时无法读取，仍显示上次读数。' : '暂时无法读取，请稍后再试。';
    }
    if (!_closed) notifyListeners();
  }

  void _readDidNotLand(int ticket) {
    if (!_closed && ticket == _readTicket) {
      _dropRead();
      _changed();
    }
  }

  Future<void> reconnect() async {
    if (!_visible) return;
    _changed();
    final linkSource = source;
    final start = _link;
    if (linkSource == null || start == null || !reconnectEnabled) return;
    // Only a user starting a fresh, still-unassigned request in this
    // panel can replace its prior empty attempt witness. A link event alone
    // can never move the panel to another host.
    if (start.hostId == null && _anchor?.samePeer(start) == true) {
      _emptyOrigin = _anchor = start;
    }
    _hint = null;
    await _lane?.request(linkSource, start, visible: () => _visible);
  }

  @override
  void dispose() {
    _closed = true;
    _dropRead();
    _lane?.removeListener(_changed);
    source?.ownerChanges?.removeListener(_changed);
    unawaited(_events?.cancel());
    super.dispose();
  }
}
