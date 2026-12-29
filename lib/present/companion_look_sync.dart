import 'dart:async';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/partner/companion_look.dart';
import '../core/partner/companion_profile.dart';
import 'pack_installer.dart';
import 'pack_paths.dart';

typedef LookRequest = Future<Map<String, Object?>> Function(
  Map<String, Object?> params,
);

/// Each device keeps the last shared choice separately from the installed
/// wardrobe. No local selection changes until the new pack is usable here.
final class CompanionLookSync {
  static final _pending = <String, Future<bool>>{};
  static Future<bool> install(String pack) {
    if (!CompanionLook.valid(pack)) return Future.value(false);
    return _pending.putIfAbsent(
      pack,
      () => _install(pack).whenComplete(() {
        _pending.remove(pack);
      }),
    );
  }

  static Future<bool> _install(String pack) async {
    final support = (await getApplicationSupportDirectory()).path;
    if (externalPackRootIfPresent(support, pack) != null) return true;
    if (PackInstaller.defaultCatalogUrl.isEmpty) return false;
    final installer = PackInstaller();
    try {
      final catalog = await installer.fetchCatalog();
      final target = catalog?.findPack(pack);
      if (target == null) return false;
      final result = await installer.installDescriptor(target.toDescriptor());
      return result.ok && externalPackRootIfPresent(support, pack) != null;
    } finally {
      installer.dispose();
    }
  }

  bool _running = false;
  Future<bool> sync({
    required LookRequest request,
    required bool Function() current,
    required String localId,
    required bool explicit,
    Future<bool> Function(String id) prepare = install,
  }) async {
    if (_running || !current()) return false;
    final snapshot = activeCompanionNotifier.value;
    final persona = snapshot.activePersonaKey;
    bool valid() =>
        current() && identical(snapshot, activeCompanionNotifier.value);
    _running = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!valid()) return false;
      final query = <String, Object?>{'action': 'look', 'id': persona};
      final peer = await request(query);
      final scope = peer['scope'], revision = peer['revision'];
      if (!valid() ||
          scope is! String ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(scope) ||
          revision is! int ||
          revision < 0) {
        return false;
      }
      final key = 'partner.localLook.$scope.$persona';
      final mark = prefs.getString(key);
      final previous = mark?.split('|').first;
      final here = CompanionLook.effective(localId);
      final selected = peer['option'];
      if (selected != null && !CompanionLook.valid(selected)) return false;
      if (mark == '$here|$selected') return false;
      if (selected == here) {
        if (mark != here) await prefs.setString(key, here);
        return false;
      }
      if (explicit && (selected == null || previous != here)) {
        // On first contact between devices with two different explicit outfits,
        // retain both until a person chooses one on either device.
        if (previous == null && selected != null) {
          await prefs.setString(key, '$here|$selected');
          return false;
        }
        if (selected != null &&
            previous != selected &&
            mark != '$previous|$selected') {
          await prefs.setString(key, '$here|$selected');
          return false;
        }
        if (!valid()) return false;
        final reply = await request({
          ...query,
          'option': here,
          'revision': revision,
        });
        if (valid() && reply['scope'] == scope && reply['option'] == here) {
          await prefs.setString(key, here);
        }
        return false;
      }
      if (selected is! String || !await prepare(selected) || !valid()) {
        return false;
      }
      // A change while a large asset downloads must not replace a newer outfit.
      final after = await request(query);
      if (!valid() ||
          after['scope'] != scope ||
          after['option'] != selected ||
          after['revision'] != revision) {
        return false;
      }
      final saved = await CompanionProfileStore.savePackChoice(
        persona,
        selected,
        prefs: prefs,
        expectedRevision: snapshot.revision,
      );
      if (!saved) return false;
      await prefs.setString(key, selected);
      return true;
    } on Object {
      return false;
    } finally {
      _running = false;
    }
  }
}
