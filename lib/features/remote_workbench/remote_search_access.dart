/// In-memory authorization for one connected source in the independent search
/// route. It is neither the drawer's connection state nor a stored grant.
library;

import 'package:flutter/foundation.dart';

import 'drawer/remote_drawer_source.dart';

bool remoteSearchAuthorizationLost(Object? error) =>
    remoteDrawerAuthorizationLost(error);

class RemoteSearchAccess extends ChangeNotifier {
  int _generation = 0;
  bool _denied = false;
  bool _initialSeed = true;

  int get generation => _generation;
  bool get denied => _denied;
  bool get allowsInitialSeed => _initialSeed && !_denied;
  bool allowsSelection(int generation) => !_denied && generation == _generation;

  void deny() {
    _denied = true;
    _initialSeed = false;
    _generation++;
    notifyListeners();
  }

  /// The search page calls this only after an explicit fresh remote check.
  bool acceptFreshCheck(int generation) {
    if (!_denied || generation != _generation) return false;
    _denied = false;
    _generation++;
    notifyListeners();
    return true;
  }
}
