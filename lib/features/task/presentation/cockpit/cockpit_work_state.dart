import 'package:flutter/foundation.dart';

import '../../../../core/work/work_types.dart';
import '../../../../worker/work_query.dart';

/// Authorized work state derived from the cockpit controller's latest load.
///
/// A failed refresh keeps the last complete snapshot and marks it stale. Losing
/// the grant or changing the verified identity clears it immediately. The
/// object is also the change signal consumed by an open detail or search page.
final class CockpitWorkState extends ChangeNotifier {
  CockpitWorkState({
    bool configured = false,
    WorkPageSnapshot? initial,
    bool loading = false,
  }) : _configured = configured || initial != null,
       _snapshot = initial,
       _scope = initial?.scope,
       _loading = configured && initial == null && loading {
    if (initial != null && !initial.authorized) {
      _snapshot = null;
      _scope = null;
      _unavailable = true;
    }
  }

  WorkPageSnapshot? _snapshot;
  WorkScope? _scope;
  bool _configured;
  bool _loading;
  bool _failed = false;
  bool _unavailable = false;

  WorkPageSnapshot? get snapshot => _snapshot;
  bool get configured => _configured;
  bool get loading => _loading;
  bool get failed => _failed;
  bool get unavailable => _unavailable;

  void reconcile({
    required bool configured,
    required WorkPageSnapshot? work,
    required bool failed,
    required bool loading,
  }) {
    final before = (_snapshot, _configured, _loading, _failed, _unavailable);
    _configured = configured || work != null || _snapshot != null;
    _loading = loading;
    if (!_configured) {
      _snapshot = null;
      _scope = null;
      _failed = false;
      _unavailable = false;
    } else if (failed) {
      final revoked =
          (_snapshot != null && !_snapshot!.authorized) ||
          (work != null &&
              (!work.authorized ||
                  work.coverage == BoardCoverage.unavailable));
      if (revoked) {
        clearForRevokedAccess();
      } else {
        _failed = true;
        _unavailable = false;
        if (work != null) {
          if (_scope != null && work.scope != _scope) {
            _snapshot = null;
            _scope = null;
          }
          if (_snapshot == null) {
            _snapshot = work;
            _scope = work.scope;
          }
        }
      }
    } else if (work == null) {
      if (loading) {
        _failed = false;
      } else {
        clearForRevokedAccess();
      }
    } else {
      _accept(work);
    }
    final after = (_snapshot, _configured, _loading, _failed, _unavailable);
    if (before != after) notifyListeners();
  }

  void _accept(WorkPageSnapshot work) {
    if (!work.authorized || work.coverage == BoardCoverage.unavailable) {
      clearForRevokedAccess();
      return;
    }
    if (_scope != null && _scope != work.scope) _snapshot = null;
    if (work.coverage == BoardCoverage.failed) {
      _failed = true;
      _loading = false;
      _unavailable = false;
      _snapshot ??= work;
      _scope ??= work.scope;
      return;
    }
    _snapshot = work;
    _scope = work.scope;
    _loading = false;
    _failed = false;
    _unavailable = false;
  }

  void clearForIdentityChange() {
    _snapshot = null;
    _scope = null;
    _failed = false;
    _unavailable = false;
    _loading = _configured;
    notifyListeners();
  }

  void clearForRevokedAccess() {
    _snapshot = null;
    _scope = null;
    _loading = false;
    _failed = false;
    _unavailable = true;
  }
}
