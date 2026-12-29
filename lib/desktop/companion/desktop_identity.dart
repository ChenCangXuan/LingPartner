import 'package:flutter/foundation.dart' show mapEquals, visibleForTesting;
import 'package:path_provider/path_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/companion_look.dart';
import '../../present/companion_look_sync.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/partner/persona_keys.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../present/pack_paths.dart';
import '../../present/pack_installer.dart';
import '../../widgets/common/companion_portrait.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_input.dart';
import '../desktop_preference_widgets.dart';

part 'desktop_identity_editor.dart';

part 'desktop_appearance_picker.dart';

/// The shared companion profile owns both the name and the chosen store image.
abstract final class DesktopIdentity {
  static const _diameter = 82.0;
  static Map<String, InstalledPackInfo> _installed = {};
  @visibleForTesting
  static Future<List<InstalledPackInfo>> Function()? imagesForTesting;
  static Future<void> reloadImages() async {
    try {
      final test = imagesForTesting;
      final packs = test != null
          ? await test()
          : await listInstalledPacks(
              (await getApplicationSupportDirectory()).path,
              includeTotalBytes: false,
            );
      _installed = {for (final pack in packs) pack.packId: pack};
    } catch (_) {
      _installed = {};
    }
  }

  static Future<CompanionProfile> load() async {
    final profile = await loadProfile();
    await reloadImages();
    return profile;
  }

  static Future<CompanionProfile> loadProfile() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final registry = await CompanionProfileStore.load(prefs: prefs);
    return registry.activeProfile;
  }

  static Iterable<CompanionProfile> get profiles => CompanionProfileStore
      .builtInPersonas
      .map(activeCompanionNotifier.value.profileFor);

  static String _pack(CompanionProfile profile) =>
      CompanionLook.effective(profile.packId);

  static Future<bool> ensureInstalled(CompanionProfile profile) async {
    final id = _pack(profile);
    if (imagesForTesting != null || _installed.containsKey(id)) return false;
    if (!await CompanionLookSync.install(id)) return false;
    await reloadImages();
    return _installed.containsKey(id);
  }

  static Widget avatar(CompanionProfile profile) {
    final id = _pack(profile);
    final pack = _installed[id];
    return _portrait(
      pack,
      size: _diameter,
      key: ValueKey((profile.personaKey, id)),
    );
  }

  // convert_aboutme_pack.render_seat_avatar_png 已按待机视口取景。
  // 电脑端用成品头像，只有整帧动作图才需要再按视口定位。
  static Widget _portrait(
    InstalledPackInfo? pack, {
    required double size,
    Key? key,
  }) => CompanionPortrait(
    key: key,
    size: size,
    path: pack?.avatarPath,
    revision: pack?.contentHash,
  );

  static Future<CompanionProfile?> edit(
    BuildContext context,
    CompanionProfile current, {
    bool switching = false,
  }) => AppCenterDialog.showSteps<CompanionProfile>(
    context,
    barrierDismissible: false,
    builder: (_) => _IdentityEditor(current, switching),
  );

  static Future<CompanionProfile> _save(
    CompanionProfile current,
    CompanionProfile choice, {
    String? image,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final registry = activeCompanionNotifier.value;
    final key = choice.personaKey;
    final switching = key != current.personaKey;
    final source = registry.activeProfile;
    if (source.personaKey != current.personaKey ||
        (switching &&
            !mapEquals(registry.profileFor(key).toJson(), choice.toJson()))) {
      throw const _SaveFailure('伙伴资料已更新，请关闭后重新打开。');
    }

    // 切换只写目标身份，不把编辑框里的任何内容带给另一位伙伴。
    if (image != null &&
        (!_installed.containsKey(image) ||
            source.packId != current.packId ||
            source.packChoiceSaved != current.packChoiceSaved)) {
      throw const _SaveFailure('形象已变化，请重新打开后选择。');
    }
    final CompanionProfile expected;
    if (switching) {
      final next = await CompanionProfileStore.switchActivePartner(
        key,
        includeSharedBackground: choice.includeSharedUserBackground,
        prefs: prefs,
      );
      expected = next.activeProfile;
    } else if (source.displayName != choice.displayName ||
        source.userNotes != choice.userNotes) {
      if (source.displayName != current.displayName ||
          source.userNotes != current.userNotes) {
        throw const _SaveFailure('伙伴资料已更新，请关闭后重新打开。');
      }
      expected = await CompanionProfileStore.updateProfile(
        key,
        displayName: choice.displayName,
        userNotes: choice.userNotes,
        packId: image,
        packChoiceSaved: image == null ? null : true,
        prefs: prefs,
      );
    } else if (image != null) {
      if (!await CompanionProfileStore.savePackChoice(
        key,
        image,
        prefs: prefs,
      )) {
        throw const _SaveFailure('伙伴形象没能保存，请重试。');
      }
      expected = source.copyWith(packId: image, packChoiceSaved: true);
    } else {
      expected = source;
    }

    // 旧版偏好接口会先改变缓存，档案写入失败也可能只返回内存值。
    // 通过同一个档案入口从持久化结果恢复，再把确认后的选择交给宿主。
    final saved = await load();
    if (!mapEquals(saved.toJson(), expected.toJson())) {
      throw const _SaveFailure('伙伴资料没能保存，请重试。');
    }
    return saved;
  }
}

class _SaveFailure implements Exception {
  const _SaveFailure(this.message);
  final String message;
}
