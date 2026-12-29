import 'package:flutter/material.dart';

import 'palette_slots.dart';
import 'palette_v1.dart';
import 'palette_v2.dart';
import 'palette_v3.dart';

/// Both clients use one visual system. Old identifiers remain readable in backups.
class PalettePresets {
  PalettePresets._();

  static const PalettePreset v1 = kV1Preset;
  static const PalettePreset v2 = kV2Preset;
  static const PalettePreset v3 = kV3Preset;
  static const List<PalettePreset> all = <PalettePreset>[v2];
  static const String defaultId = 'v2';
  static PalettePreset byId(String? id) => v2;

  /// 预设产出的调色板。
  static PartnerPalette paletteOf(String? id) => byId(id).toPalette();

  /// 预设完整性自检：每条预设都必须覆盖全部槽位，且不含未知 key。
  ///
  /// 返回问题列表（空 = 通过）。这是预设的回归测试入口：
  /// 新增预设漏槽位会在这里被抓住，而不是在界面上变成透明块。
  static List<String> validate(PalettePreset preset) {
    final issues = <String>[];
    final known = kPaletteSlotKeys.toSet();
    final missingLight = known.difference(preset.light.keys.toSet());
    final missingDark = known.difference(preset.dark.keys.toSet());
    final unknownLight = preset.light.keys.toSet().difference(known);
    final unknownDark = preset.dark.keys.toSet().difference(known);
    if (missingLight.isNotEmpty) {
      issues.add(
        '${preset.id}: light missing ${missingLight.toList()..sort()}',
      );
    }
    if (missingDark.isNotEmpty) {
      issues.add('${preset.id}: dark missing ${missingDark.toList()..sort()}');
    }
    if (unknownLight.isNotEmpty) {
      issues.add(
        '${preset.id}: light unknown keys ${unknownLight.toList()..sort()}',
      );
    }
    if (unknownDark.isNotEmpty) {
      issues.add(
        '${preset.id}: dark unknown keys ${unknownDark.toList()..sort()}',
      );
    }
    return issues;
  }
}

/// 一个调色板槽位的覆盖值（null = 该模式不改，沿用预设值）。
@immutable
class PaletteOverride {
  final String slotKey;
  final Color? light;
  final Color? dark;

  const PaletteOverride({required this.slotKey, this.light, this.dark});

  bool get isEmpty => light == null && dark == null;

  PaletteOverride merge(PaletteOverride other) => PaletteOverride(
    slotKey: slotKey,
    light: other.light ?? light,
    dark: other.dark ?? dark,
  );

  Map<String, Object?> toJson() => {
    'slot': slotKey,
    if (light != null) 'light': _hexOf(light!),
    if (dark != null) 'dark': _hexOf(dark!),
  };

  static PaletteOverride? fromJson(String slotKey, Object? json) {
    if (json is! Map) return null;
    final lightRaw = json['light'];
    final darkRaw = json['dark'];
    final light = _colorFromHex(lightRaw);
    final dark = _colorFromHex(darkRaw);
    if (light == null && dark == null) return null;
    return PaletteOverride(slotKey: slotKey, light: light, dark: dark);
  }

  static String _hexOf(Color c) =>
      '0x${c.toARGB32().toRadixString(16).padLeft(8, '0').toUpperCase()}';

  static Color? _colorFromHex(Object? raw) {
    if (raw is! String) return null;
    final cleaned = raw.replaceFirst('0x', '').replaceFirst('#', '');
    final value = int.tryParse(cleaned, radix: 16);
    if (value == null) return null;
    return Color(value);
  }
}

/// 覆盖集合：槽位 key → 覆盖值。
///
/// 持久化语义：只存被显式改过的槽位；切预设时整表清空。
class PaletteOverrides {
  final Map<String, PaletteOverride> bySlot;

  const PaletteOverrides({this.bySlot = const {}});

  static const PaletteOverrides empty = PaletteOverrides();

  bool get isEmpty => bySlot.isEmpty;

  /// 应用到预设，得到最终调色板。
  PartnerPalette applyTo(PalettePreset preset) {
    if (bySlot.isEmpty) return preset.toPalette();
    var light = Map<String, Color>.from(preset.light);
    var dark = Map<String, Color>.from(preset.dark);
    for (final entry in bySlot.entries) {
      final o = entry.value;
      if (o.light != null) light[entry.key] = o.light!;
      if (o.dark != null) dark[entry.key] = o.dark!;
    }
    return PartnerPalette(
      presetId: preset.id,
      presetName: preset.name,
      light: light,
      dark: dark,
    );
  }

  PaletteOverrides withOverride(PaletteOverride override) {
    final merged = Map<String, PaletteOverride>.from(bySlot);
    final existing = merged[override.slotKey];
    merged[override.slotKey] = existing == null
        ? override
        : existing.merge(override);
    return PaletteOverrides(bySlot: merged);
  }

  PaletteOverrides without(String slotKey) {
    if (!bySlot.containsKey(slotKey)) return this;
    final merged = Map<String, PaletteOverride>.from(bySlot)..remove(slotKey);
    return PaletteOverrides(bySlot: merged);
  }

  Map<String, Object?> toJson() => {
    for (final entry in bySlot.entries) entry.key: entry.value.toJson(),
  };

  static PaletteOverrides fromJson(Map<String, Object?>? json) {
    if (json == null || json.isEmpty) return empty;
    final out = <String, PaletteOverride>{};
    for (final entry in json.entries) {
      final parsed = PaletteOverride.fromJson(entry.key, entry.value);
      if (parsed != null) out[entry.key] = parsed;
    }
    return PaletteOverrides(bySlot: out);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! PaletteOverrides) return false;
    if (bySlot.length != other.bySlot.length) return false;
    for (final entry in bySlot.entries) {
      final o = other.bySlot[entry.key];
      if (o == null) return false;
      if (o.light != entry.value.light || o.dark != entry.value.dark) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAllUnordered(
    bySlot.entries.map((e) => Object.hash(e.key, e.value.light, e.value.dark)),
  );
}
