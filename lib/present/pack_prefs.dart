/// 多角色资源包与外观尺寸偏好持久化（契约 `01` §1.7.5、`08` §8.13）。
///
/// 使用 `SharedPreferences` 明文键存储，Android 侧 Kotlin 通过同名
/// `FlutterSharedPreferences`（带 `flutter.` 前缀）直读同一真源，确保即使
/// Flutter UI 未在前台时原生浮窗、轻量对话层和通知中心也能按同一套设置运作。
library;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/partner/companion_profile.dart';
import '../core/partner/persona_keys.dart';

/// Unscoped old settings belonged to the original companion. A separate
/// companion inherits none of that art until the user explicitly dresses it.
String? resolveCompanionPackId(CompanionRegistrySnapshot registry, PartnerPackConfig config) {
  final String own = registry.activeProfile.packId.trim();
  final bool inherit = registry.activePersonaKey == PartnerPersonaKeys.dafeiyu &&
      !registry.activeProfile.packChoiceSaved &&
      (own == PartnerPersonaKeys.defaultPackId ||
          own == PartnerPersonaKeys.retiredPackId);
  final String legacy = config.activePackId?.trim() ?? '';
  final String raw = inherit && legacy.isNotEmpty ? legacy : own;
  if (raw == PartnerPersonaKeys.retiredPackId) {
    return PartnerPersonaKeys.defaultPackId;
  }
  return RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$').hasMatch(raw)
      ? raw
      : null;
}

String? get currentCompanionPackId =>
    resolveCompanionPackId(activeCompanionNotifier.value, partnerPackConfigNotifier.value);


/// 完整对话页 / 轻量层圆形席位的容器尺寸档位。
///
/// 档位只缩放外层圆形容器直径与咬合量，内层角色裁切视口恒保持归一化等比，
/// 不随档位跑偏。
///
/// ## 2026-11-22 改口径（契约 `08` §8.13，UI-W1 §1.3）
///
/// 契约把三档改成**中 68dp（默认）/ 小 56dp / 大 88dp**，咬合量与轻量对话
/// 席位直径依次 6/68、5/56、8/86——中档 68dp 对齐参考图实测 67.8dp。
///
/// 修前是 64/80/100（默认大档 100dp）：同一块屏幕上席位比参考图大一半，
/// 名字胶囊被顶到消息区，视觉重心全压在头部。
///
/// **wire 值不变**（仍是 `small`/`medium`/`large`）：用户已存的偏好
/// 必须继续解析成功，本次只改物理尺寸。默认值改中档——参考图就是中档。
enum PartnerSeatSize {
  small('small', '小', 56.0, 5.0, 56.0),
  medium('medium', '中', 68.0, 6.0, 68.0),
  large('large', '大', 88.0, 8.0, 86.0);

  const PartnerSeatSize(
    this.wire,
    this.label,
    this.fullPageDiameterDp,
    this.fullPageOverlapDp,
    this.composerDiameterDp,
  );

  final String wire;
  final String label;
  final double fullPageDiameterDp;
  final double fullPageOverlapDp;
  final double composerDiameterDp;

  /// 未知 / 缺失 wire → 中档（默认档，与 [PartnerPackConfig.seatSize] 一致）。
  static PartnerSeatSize fromWire(String? wire) {
    for (final PartnerSeatSize v in values) {
      if (v.wire == wire) return v;
    }
    return PartnerSeatSize.medium;
  }
}

/// 桌面 / 应用边缘全身悬浮窗的容器尺寸档位。
enum PartnerOverlaySize {
  small('small', '小', 72.0),
  medium('medium', '中', 96.0),
  large('large', '大', 116.0);

  const PartnerOverlaySize(this.wire, this.label, this.sizeDp);

  final String wire;
  final String label;
  final double sizeDp;

  static PartnerOverlaySize fromWire(String? wire) {
    for (final PartnerOverlaySize v in values) {
      if (v.wire == wire) return v;
    }
    return PartnerOverlaySize.medium;
  }
}

/// 当前启用的伙伴形象与容器尺寸快照（不可变值对象）。
@immutable
class PartnerPackConfig {
  const PartnerPackConfig({
    this.activePackId,
    this.seatSize = PartnerSeatSize.medium,
    this.overlaySize = PartnerOverlaySize.medium,
  });

  /// 用户显式选中的 packId；为 null 时按默认优先顺序解析本地已安装角色包。
  final String? activePackId;

  /// 对话圆形席位 / 轻量头像尺寸档位。
  final PartnerSeatSize seatSize;

  /// 悬浮窗全身形态尺寸档位。
  final PartnerOverlaySize overlaySize;

  PartnerPackConfig copyWith({
    String? activePackId,
    bool clearActivePackId = false,
    PartnerSeatSize? seatSize,
    PartnerOverlaySize? overlaySize,
  }) => PartnerPackConfig(
    activePackId: clearActivePackId
        ? null
        : (activePackId ?? this.activePackId),
    seatSize: seatSize ?? this.seatSize,
    overlaySize: overlaySize ?? this.overlaySize,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PartnerPackConfig &&
          other.activePackId == activePackId &&
          other.seatSize == seatSize &&
          other.overlaySize == overlaySize);

  @override
  int get hashCode => Object.hash(activePackId, seatSize, overlaySize);
}

/// 全局伙伴包与尺寸响应式通知器（类似 `appearanceNotifier`）。
final ValueNotifier<PartnerPackConfig> partnerPackConfigNotifier =
    ValueNotifier<PartnerPackConfig>(const PartnerPackConfig());

/// `SharedPreferences` 持久化管理器。
class PartnerPackPrefs {
  PartnerPackPrefs({SharedPreferences? prefs}) : _injected = prefs;

  static const String kActivePackIdKey = 'partner.activePackId';
  static const String kSeatSizeKey = 'partner.seatSize';
  static const String kOverlaySizeKey = 'partner.overlaySize';

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 从盘读取配置；未设置或读取异常时温和返回默认档位。
  Future<PartnerPackConfig> read() async {
    final SharedPreferences p = await _prefs;
    final String? rawId = p.getString(kActivePackIdKey);
    final String? cleanId = (rawId != null && rawId.trim().isNotEmpty)
        ? rawId.trim()
        : null;
    final PartnerSeatSize seatSize = PartnerSeatSize.fromWire(
      p.getString(kSeatSizeKey),
    );
    final PartnerOverlaySize overlaySize = PartnerOverlaySize.fromWire(
      p.getString(kOverlaySizeKey),
    );
    return PartnerPackConfig(
      activePackId: cleanId,
      seatSize: seatSize,
      overlaySize: overlaySize,
    );
  }

  /// 启动时读盘并同步刷新 [partnerPackConfigNotifier]。
  Future<PartnerPackConfig> loadIntoNotifier() async {
    final PartnerPackConfig cfg = await read();
    partnerPackConfigNotifier.value = cfg;
    return cfg;
  }

  Future<PartnerPackConfig> setActivePackId(String? packId) async {
    final SharedPreferences p = await _prefs;
    final String? clean = (packId != null && packId.trim().isNotEmpty)
        ? packId.trim()
        : null;
    final bool wrote = clean == null
        ? await p.remove(kActivePackIdKey)
        : await p.setString(kActivePackIdKey, clean);
    if (!wrote) throw StateError('Partner pack selection could not be saved');
    final PartnerPackConfig next = partnerPackConfigNotifier.value.copyWith(
      activePackId: clean,
      clearActivePackId: clean == null,
    );
    partnerPackConfigNotifier.value = next;
    return next;
  }

  Future<bool> setPackForActiveCompanion(String? packId, {String? expectedPersona}) async {
    final String persona = CompanionProfileStore.activePersonaKey;
    if (expectedPersona != null && expectedPersona != persona) return false;
    return CompanionProfileStore.savePackChoice(persona, packId ?? '');
  }

  Future<bool> canOfferLegacyRecovery(String persona, int revision) async =>
      CompanionProfileStore.canOfferLegacyPackRecovery(
        persona, revision, prefs: await _prefs,
      );

  Future<bool> restoreLegacyForActiveCompanion(
    String packId,
    String persona,
    int revision, {
    required Future<bool> Function() verifyPack,
  }) async {
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$').hasMatch(packId)) {
      return false;
    }
    return CompanionProfileStore.recoverLegacyPackChoice(
      persona,
      revision,
      packId,
      prefs: await _prefs,
      verifyPack: verifyPack,
      matchesLegacy: (prefs) => prefs.getString(kActivePackIdKey)?.trim() == packId,
    );
  }

  Future<PartnerPackConfig> setSeatSize(PartnerSeatSize size) async {
    final SharedPreferences p = await _prefs;
    await p.setString(kSeatSizeKey, size.wire);
    final PartnerPackConfig next = partnerPackConfigNotifier.value.copyWith(
      seatSize: size,
    );
    partnerPackConfigNotifier.value = next;
    return next;
  }

  Future<PartnerPackConfig> setOverlaySize(PartnerOverlaySize size) async {
    final SharedPreferences p = await _prefs;
    await p.setString(kOverlaySizeKey, size.wire);
    final PartnerPackConfig next = partnerPackConfigNotifier.value.copyWith(
      overlaySize: size,
    );
    partnerPackConfigNotifier.value = next;
    return next;
  }
}
