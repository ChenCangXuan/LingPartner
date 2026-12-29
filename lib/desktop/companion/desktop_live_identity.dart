part of 'desktop_live_session.dart';

extension _LiveIdentity on DesktopLiveSession {
  Future<void> _applyIdentity(
    CompanionProfile next,
    int epoch, {
    bool local = false,
  }) async {
    final switched = next.personaKey != persona;
    _profile = next;
    if (local) unawaited(_look(epoch));
    await _publishProfiles(epoch);
    if (epoch != _epoch) return;
    if (switched) {
      _todoReplyVersion = null;
      _revisedPlan = _editWarning = null;
      _poll?.cancel();
      _version = 0;
      _retry = null;
      _items = const [];
      _plans.clear();
      _feedback.clear();
      _tracked = const {};
      _lastBoard = null;
      _running = false;
      history = const [];
      notice = null;
      _loading = true;
      _identityChanged();
      await refresh();
    } else {
      _identityChanged();
    }
  }

  Future<void> _look(int epoch, {bool refreshLocal = false}) async {
    final link = _connection;
    final profile = _profile;
    if (shell == null || link == null) return;
    bool current() =>
        _epoch == epoch &&
        identical(link, _connection) &&
        identical(_profile, profile) &&
        activeCompanionNotifier.value.activePersonaKey == profile.personaKey;
    try {
      if (refreshLocal) {
        await DesktopIdentity.reloadImages();
        if (!current()) return;
        _identityChanged();
      }
      if (!_sending && !_pending && _deciding.isEmpty) {
        final changedProfile = await CompanionProfileStore.synchronize(
          request: (params) => link.request('office.request', params),
          current: () =>
              current() && !_sending && !_pending && _deciding.isEmpty,
          phone: false,
        );
        if (changedProfile && _epoch == epoch && identical(_profile, profile)) {
          final next = CompanionProfileStore.activeProfile;
          await DesktopIdentity.ensureInstalled(next);
          if (_epoch == epoch && identical(_profile, profile)) {
            await _applyIdentity(next, epoch);
          }
          return;
        }
      }
      final changed = await _looks.sync(
        current: current,
        request: (request) => link.request('office.request', request),
        localId: profile.packId,
        explicit: profile.packChoiceSaved,
      );
      if (!current()) return;
      if (changed) {
        final next = await DesktopIdentity.load();
        if (current()) {
          _profile = next;
          _identityChanged();
        }
      } else if (await DesktopIdentity.ensureInstalled(profile) && current()) {
        _identityChanged();
      }
    } on Object {
      // The saved identity remains usable while the store is unreachable.
    }
  }
}
