import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'partner_copy.dart';
import 'persona_keys.dart';

/// 单个独立伙伴的身份档案元数据（按 `personaKey` 物理隔离，§2.1.B）。
///
/// 「换装改名」只改本档的 [displayName] / [pronoun] / [packId] / [userNotes]，
/// 绝不改变 [personaKey]，因此全部长期记忆、关系深度与私聊会话完好保留；
/// 「切换独立伙伴」则切向另一 [personaKey]，拥有完全独立的记忆与私聊窗口。
class CompanionProfile {
  const CompanionProfile({
    required this.personaKey,
    required this.displayName,
    this.pronoun = '她',
    this.packId = '',
    this.packChoiceSaved = false,
    this.presetKey = '',
    this.userNotes = '',
    this.onboarded = false,
    this.includeSharedUserBackground = true,
  });

  final String personaKey;
  final String displayName;
  final String pronoun;
  final String packId;
  final bool packChoiceSaved;
  final String presetKey;
  final String userNotes;
  final bool onboarded;
  final bool includeSharedUserBackground;

  CompanionProfile copyWith({
    String? displayName,
    String? pronoun,
    String? packId,
    bool? packChoiceSaved,
    String? presetKey,
    String? userNotes,
    bool? onboarded,
    bool? includeSharedUserBackground,
  }) {
    return CompanionProfile(
      personaKey: personaKey,
      displayName: displayName ?? this.displayName,
      pronoun: pronoun ?? this.pronoun,
      packId: packId ?? this.packId,
      packChoiceSaved: packChoiceSaved ?? this.packChoiceSaved,
      presetKey: presetKey ?? this.presetKey,
      userNotes: userNotes ?? this.userNotes,
      onboarded: onboarded ?? this.onboarded,
      includeSharedUserBackground:
          includeSharedUserBackground ?? this.includeSharedUserBackground,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'personaKey': personaKey,
    'displayName': displayName,
    'pronoun': pronoun,
    'packId': packId,
    if (packChoiceSaved) 'packChoiceSaved': true,
    'presetKey': presetKey,
    'userNotes': userNotes,
    'onboarded': onboarded,
    'includeSharedUserBackground': includeSharedUserBackground,
  };

  factory CompanionProfile.defaultFor(String personaKey) {
    final String resolved = PartnerPersonaKeys.resolve(personaKey);
    return CompanionProfile(
      personaKey: resolved,
      displayName: PartnerPersonaKeys.displayNameOf(resolved),
      pronoun: '她',
      packId: resolved == PartnerPersonaKeys.dafeiyu
          ? PartnerPersonaKeys.defaultPackId
          : '',
      presetKey: resolved,
      userNotes: '',
      onboarded: resolved == PartnerPersonaKeys.dafeiyu,
      includeSharedUserBackground: true,
    );
  }

  static CompanionProfile? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final String personaKey = '${raw['personaKey'] ?? ''}'.trim();
    if (personaKey.isEmpty) return null;
    final String rawName = '${raw['displayName'] ?? ''}'.trim();
    final String rawPronoun = '${raw['pronoun'] ?? ''}'.trim();
    return CompanionProfile(
      personaKey: personaKey,
      displayName: rawName.isEmpty
          ? PartnerPersonaKeys.displayNameOf(personaKey)
          : rawName,
      pronoun: rawPronoun.isEmpty ? '她' : rawPronoun,
      packId: '${raw['packId'] ?? ''}'.trim(),
      packChoiceSaved: raw['packChoiceSaved'] == true,
      presetKey: '${raw['presetKey'] ?? personaKey}'.trim(),
      userNotes: '${raw['userNotes'] ?? ''}'.trim(),
      onboarded: raw['onboarded'] == true,
      includeSharedUserBackground: raw['includeSharedUserBackground'] != false,
    );
  }
}

/// 活跃伙伴与全伙伴档案集合快照（供 UI 与运行时监听）。
class CompanionRegistrySnapshot {
  const CompanionRegistrySnapshot({
    required this.activePersonaKey,
    required this.profiles,
    this.revision = 0,
  });

  final String activePersonaKey;
  final Map<String, CompanionProfile> profiles;
  final int revision;

  CompanionProfile get activeProfile =>
      profiles[activePersonaKey] ??
      CompanionProfile.defaultFor(activePersonaKey);

  CompanionProfile profileFor(String personaKey) =>
      profiles[personaKey] ?? CompanionProfile.defaultFor(personaKey);
}

/// 全局当前活跃伙伴配置通知器（与 `PartnerCopy` 保持同源同步）。
final ValueNotifier<CompanionRegistrySnapshot> activeCompanionNotifier =
    ValueNotifier<CompanionRegistrySnapshot>(
      CompanionRegistrySnapshot(
        activePersonaKey: PartnerPersonaKeys.dafeiyu,
        profiles: <String, CompanionProfile>{
          PartnerPersonaKeys.dafeiyu: CompanionProfile.defaultFor(
            PartnerPersonaKeys.dafeiyu,
          ),
          PartnerPersonaKeys.jiqimao: CompanionProfile.defaultFor(
            PartnerPersonaKeys.jiqimao,
          ),
        },
      ),
    );

/// 伙伴档案持久化存储：管理「换装改名（同 personaKey）」与「切换独立伙伴」双语义。
class CompanionProfileStore {
  CompanionProfileStore._();

  static const String _prefKeyActivePersona = 'partner.active_persona_key';
  static const String _prefKeyProfilesJson = 'partner.companion_profiles_json';

  static const List<String> builtInPersonas = <String>[
    PartnerPersonaKeys.dafeiyu,
    PartnerPersonaKeys.jiqimao,
  ];

  /// 即使旧档案损坏而暂时展示了默认伙伴，也不能把这台手机视作新安装。
  static bool hasStoredProfile(SharedPreferences prefs) =>
      prefs.containsKey(_prefKeyProfilesJson) ||
      prefs.containsKey(_prefKeyActivePersona);

  static String get activePersonaKey =>
      activeCompanionNotifier.value.activePersonaKey;

  static CompanionProfile get activeProfile =>
      activeCompanionNotifier.value.activeProfile;

  /// 解析当前可用键名里的活跃伙伴：优先命中 [activePersonaKey]，缺失时回落首项。
  static String? resolveActiveKey(Iterable<String> availableKeys) {
    final List<String> list = availableKeys
        .where((String k) => k.isNotEmpty)
        .toList(growable: false);
    if (list.isEmpty) return null;
    final String active = activePersonaKey;
    if (list.contains(active)) return active;
    return list.first;
  }

  /// 启动时读取持久化配置并同步到 [activeCompanionNotifier] 与 [PartnerCopy]。
  static Future<CompanionRegistrySnapshot> load({
    SharedPreferences? prefs,
  }) => _writeProfile(() async {
    final SharedPreferences p = prefs ?? await SharedPreferences.getInstance();
    final String active = PartnerPersonaKeys.resolve(
      p.getString(_prefKeyActivePersona),
    );
    final Map<String, CompanionProfile> profiles = <String, CompanionProfile>{
      for (final String key in builtInPersonas)
        key: CompanionProfile.defaultFor(key),
    };
    final String? rawJson = p.getString(_prefKeyProfilesJson);
    if (rawJson != null && rawJson.trim().isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(rawJson);
        if (decoded is Map) {
          for (final MapEntry<Object?, Object?> entry in decoded.entries) {
            final CompanionProfile? parsed = CompanionProfile.tryParse(
              entry.value,
            );
            if (parsed != null) {
              profiles[parsed.personaKey] = parsed;
            }
          }
        }
      } catch (_) {
        // 损坏 JSON 回落到默认伙伴档案，不阻塞启动。
      }
    }
    final CompanionRegistrySnapshot next = CompanionRegistrySnapshot(
      activePersonaKey: active,
      profiles: profiles,
      revision: activeCompanionNotifier.value.revision + 1,
    );
    _applySnapshot(next);
    return next;
  });

  /// 「换装改名」：保留当前伙伴 ID、全量私聊会话与 L0–L3 记忆，仅更新外表与称呼偏好。
  static Future<CompanionProfile> updateProfile(
    String personaKey, {
    String? displayName,
    String? pronoun,
    String? packId,
    bool? packChoiceSaved,
    String? userNotes,
    SharedPreferences? prefs,
  }) => _writeProfile(() async {
    final CompanionRegistrySnapshot cur = activeCompanionNotifier.value;
    final CompanionProfile current = cur.profileFor(personaKey);
    final String nextName = (displayName ?? current.displayName).trim();
    final String nextPronoun = (pronoun ?? current.pronoun).trim();
    final CompanionProfile updated = current.copyWith(
      displayName: nextName.isEmpty
          ? PartnerPersonaKeys.displayNameOf(personaKey)
          : nextName,
      pronoun: nextPronoun.isEmpty ? '她' : nextPronoun,
      packId: packId ?? current.packId,
      packChoiceSaved: packChoiceSaved ?? current.packChoiceSaved,
      userNotes: userNotes ?? current.userNotes,
      onboarded: true,
    );
    final Map<String, CompanionProfile> profiles =
        Map<String, CompanionProfile>.of(cur.profiles)..[personaKey] = updated;
    final CompanionRegistrySnapshot next = CompanionRegistrySnapshot(
      activePersonaKey: cur.activePersonaKey,
      profiles: profiles,
      revision: cur.revision + 1,
    );
    await _persist(next, prefs: prefs);
    _applySnapshot(next);
    return updated;
  });

  /// 「切换独立伙伴」：切换至目标 [targetPersonaKey] 的独立私聊会话与成长记忆线。
  static Future<CompanionRegistrySnapshot> switchActivePartner(
    String targetPersonaKey, {
    bool includeSharedBackground = true,
    SharedPreferences? prefs,
  }) => _writeProfile(() async {
    final String resolved = PartnerPersonaKeys.resolve(targetPersonaKey);
    final CompanionRegistrySnapshot cur = activeCompanionNotifier.value;
    final CompanionProfile existing = cur.profileFor(resolved);
    // 切换只采用本人档案的选择，不继承另一位伙伴的旧衣装。
    final String resolvedPackId = existing.packId;
    final CompanionProfile base = existing.onboarded
        ? existing
        : existing.copyWith(
            onboarded: true,
            includeSharedUserBackground: includeSharedBackground,
          );
    final CompanionProfile updated = base.copyWith(packId: resolvedPackId);
    final Map<String, CompanionProfile> profiles =
        Map<String, CompanionProfile>.of(cur.profiles)..[resolved] = updated;
    final CompanionRegistrySnapshot next = CompanionRegistrySnapshot(
      activePersonaKey: resolved,
      profiles: profiles,
      revision: cur.revision + 1,
    );
    await _persist(next, prefs: prefs);
    _applySnapshot(next);
    return next;
  });

  /// 同步用户主动调整的背景同步选项（已切换后仍允许开关）。
  static Future<void> setSharedBackgroundEnabled(
    String personaKey,
    bool enabled, {
    SharedPreferences? prefs,
  }) => _writeProfile(() async {
    final CompanionRegistrySnapshot cur = activeCompanionNotifier.value;
    final CompanionProfile current = cur.profileFor(personaKey);
    final Map<String, CompanionProfile> profiles =
        Map<String, CompanionProfile>.of(cur.profiles)
          ..[personaKey] = current.copyWith(
            onboarded: true,
            includeSharedUserBackground: enabled,
          );
    final CompanionRegistrySnapshot next = CompanionRegistrySnapshot(
      activePersonaKey: cur.activePersonaKey,
      profiles: profiles,
      revision: cur.revision + 1,
    );
    await _persist(next, prefs: prefs);
    _applySnapshot(next);
  });

  /// A wardrobe selection is not active until its one persisted field is
  /// accepted. This deliberately does not rewrite the active companion key.
  static Future<void>? _profileWrites;

  static Future<T> _writeProfile<T>(Future<T> Function() work) {
    final next = (_profileWrites ?? Future<void>.value()).then((_) => work());
    late final Future<void> tail;
    void release() {
      if (identical(_profileWrites, tail)) _profileWrites = null;
    }

    tail = next.then<void>(
      (_) => release(),
      onError: (Object _, StackTrace _) => release(),
    );
    _profileWrites = tail;
    return next;
  }

  static Future<bool> savePackChoice(
    String expectedPersona,
    String packId, {
    int? expectedRevision,
    SharedPreferences? prefs,
  }) => _writeProfile(() async {
    final SharedPreferences store =
        prefs ?? await SharedPreferences.getInstance();
    final CompanionRegistrySnapshot before = activeCompanionNotifier.value;
    if (before.activePersonaKey != expectedPersona ||
        (expectedRevision != null && before.revision != expectedRevision)) {
      return false;
    }
    final CompanionRegistrySnapshot next = CompanionRegistrySnapshot(
      activePersonaKey: before.activePersonaKey,
      profiles: <String, CompanionProfile>{
        ...before.profiles,
        expectedPersona: before.activeProfile.copyWith(
          packId: packId,
          packChoiceSaved: true,
        ),
      },
      revision: before.revision + 1,
    );
    bool saved = false;
    try {
      saved = await store.setString(
        _prefKeyProfilesJson,
        jsonEncode(<String, Object?>{
          for (final entry in next.profiles.entries)
            entry.key: entry.value.toJson(),
        }),
      );
    } catch (_) {
      /* Leave the external selection unchanged. */
    }
    if (!saved) {
      // Legacy SharedPreferences eagerly mutates its cache before the setter
      // reports failure. A later load on this same object must see disk.
      try {
        await store.reload();
      } catch (_) {
        /* Backend still unavailable. */
      }
      return false;
    }
    _applySnapshot(next);
    return true;
  });

  /// Only a tap on the validated old-wardrobe row enters this path. Unknown
  /// fields are carried from the existing document, never from toJson().
  static Future<bool> recoverLegacyPackChoice(
    String expectedPersona,
    int expectedRevision,
    String packId, {
    required Future<bool> Function() verifyPack,
    required bool Function(SharedPreferences) matchesLegacy,
    SharedPreferences? prefs,
  }) => _writeProfile(() async {
    final store = prefs ?? await SharedPreferences.getInstance();
    try {
      if (!_isCurrentLegacyTarget(expectedPersona, expectedRevision)) {
        return false;
      }
      await store.reload();
      if (!_isCurrentLegacyTarget(expectedPersona, expectedRevision) ||
          !matchesLegacy(store)) {
        return false;
      }
      final original = store.getString(_prefKeyProfilesJson);
      final source = _legacyRecoveryDocument(store, expectedPersona);
      if (source == null ||
          !await verifyPack() ||
          !_isCurrentLegacyTarget(expectedPersona, expectedRevision) ||
          store.getString(_prefKeyActivePersona) != expectedPersona ||
          !matchesLegacy(store) ||
          store.getString(_prefKeyProfilesJson) != original) {
        return false;
      }
      final target = source[expectedPersona] as Map;
      final before = activeCompanionNotifier.value;
      final updated = before.activeProfile.copyWith(
        packId: packId,
        packChoiceSaved: true,
      );
      source[expectedPersona] = <String, Object?>{
        ...Map<String, Object?>.from(target),
        'packId': packId,
        'packChoiceSaved': true,
      };
      final encoded = jsonEncode(source);
      final accepted = await store.setString(_prefKeyProfilesJson, encoded);
      if (!accepted) {
        await store.reload();
        return false;
      }
      bool confirmed = false;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          await store.reload();
          confirmed = store.getString(_prefKeyProfilesJson) == encoded;
          break;
        } catch (_) {
          // A native write can succeed before the first fresh read throws.
          // Retry the read once, never the write.
        }
      }
      if (!confirmed) return false;
      _applySnapshot(
        CompanionRegistrySnapshot(
          activePersonaKey: expectedPersona,
          profiles: {...before.profiles, expectedPersona: updated},
          revision: before.revision + 1,
        ),
      );
      return true;
    } catch (_) {
      try {
        await store.reload();
      } catch (_) {
        /* No success without native ack. */
      }
      return false;
    }
  });

  static Future<bool> canOfferLegacyPackRecovery(
    String persona,
    int revision, {
    SharedPreferences? prefs,
  }) async {
    if (!_isCurrentLegacyTarget(persona, revision)) return false;
    try {
      final store = prefs ?? await SharedPreferences.getInstance();
      return _isCurrentLegacyTarget(persona, revision) &&
          _legacyRecoveryDocument(store, persona) != null;
    } catch (_) {
      return false;
    }
  }

  static bool _isCurrentLegacyTarget(String persona, int revision) {
    final snapshot = activeCompanionNotifier.value;
    return persona != PartnerPersonaKeys.dafeiyu &&
        builtInPersonas.contains(persona) &&
        snapshot.activePersonaKey == persona &&
        snapshot.revision == revision &&
        snapshot.activeProfile.packId.trim().isEmpty &&
        !snapshot.activeProfile.packChoiceSaved;
  }

  static Map<String, dynamic>? _legacyRecoveryDocument(
    SharedPreferences store,
    String persona,
  ) {
    if (store.getString(_prefKeyActivePersona) != persona) return null;
    final raw = store.getString(_prefKeyProfilesJson);
    if (raw == null) return null;
    final document = jsonDecode(raw);
    if (document is! Map<String, dynamic> || !_hasLosslessRecoveryValues(raw)) {
      return null;
    }
    final target = document[persona];
    if (target is! Map<String, dynamic> || target['personaKey'] != persona) {
      return null;
    }
    if (target.containsKey('packId') &&
        (target['packId'] is! String ||
            (target['packId'] as String).trim().isNotEmpty)) {
      return null;
    }
    if (target.containsKey('packChoiceSaved') &&
        target['packChoiceSaved'] != false) {
      return null;
    }
    final aliased = document.entries.any(
      (entry) =>
          entry.key != persona &&
          entry.value is Map &&
          (entry.value as Map)['personaKey']?.toString().trim() == persona,
    );
    return aliased ? null : document;
  }

  // jsonDecode folds duplicate keys. Reject an ambiguous original instead
  // of rewriting it with one copy silently discarded. JSON syntax has already
  // been validated; this scan only tracks object keys in each scope.
  static bool _hasLosslessRecoveryValues(String source) {
    final stack = <Set<String>?>[];
    String? stringToken;
    for (final token in RegExp(
      r'"(?:[^"\\]|\\.)*"|[{}\[\]:,]|-?\d+(?:\.\d+)?(?:[Ee][+-]?\d+)?',
    ).allMatches(source)) {
      final value = token.group(0)!;
      switch (value) {
        case '{':
          stack.add(<String>{});
        case '[':
          stack.add(null);
        case '}':
        case ']':
          stack.removeLast();
        case ':':
          if (!stack.last!.add(jsonDecode(stringToken!) as String)) {
            return false;
          }
        default:
          stringToken = value.startsWith('"') ? value : null;
          // If Dart changed a serialized number (for example an out-of-range
          // integer), we cannot prove the untouched fields will round-trip.
          if (stringToken == null &&
              value != ',' &&
              jsonEncode(jsonDecode(value)) != value) {
            return false;
          }
      }
    }
    return true;
  }

  static void resetForTest() {
    // A widget test can leave an already-completed future in a disposed
    // FakeAsync zone. A new fixture must not inherit that queue tail.
    _profileWrites = null;
    final CompanionRegistrySnapshot initial = CompanionRegistrySnapshot(
      activePersonaKey: PartnerPersonaKeys.dafeiyu,
      profiles: <String, CompanionProfile>{
        PartnerPersonaKeys.dafeiyu: CompanionProfile.defaultFor(
          PartnerPersonaKeys.dafeiyu,
        ),
        PartnerPersonaKeys.jiqimao: CompanionProfile.defaultFor(
          PartnerPersonaKeys.jiqimao,
        ),
      },
      revision: 0,
    );
    _applySnapshot(initial);
  }

  static const _peerStamp = 'partner.companion.stamp.';

  /// 以单个伙伴档案和活跃身份为单位合并。显式编辑优先，首次对齐保留已定制的资料。
  static Future<bool> synchronize({
    required Future<Map<String, Object?>> Function(Map<String, Object?>)
    request,
    required bool Function() current,
    required bool phone,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final snapshot = activeCompanionNotifier.value;
    if (!current()) return false;
    final data = <String, Object?>{};
    for (final key in ['active', ...builtInPersonas]) {
      final value = key == 'active'
          ? snapshot.activePersonaKey
          : snapshot.profileFor(key).toJson();
      final custom = key == 'active'
          ? prefs.containsKey(_prefKeyActivePersona)
          : !mapEquals(
              snapshot.profileFor(key).toJson(),
              CompanionProfile.defaultFor(key).toJson(),
            );
      data[key] = {
        'at':
            prefs.getInt('$_peerStamp$key') ??
            (custom ? (phone ? 3 : 2) : (phone ? 1 : 0)),
        'value': value,
      };
    }
    final result = await request({'action': 'profiles', 'request': data});
    if (!current() || result['profiles'] is! Map) return false;
    return _writeProfile(() async {
      if (!current() ||
          snapshot.revision != activeCompanionNotifier.value.revision) {
        return false;
      }
      final merged = result['profiles'] as Map;
      var active = snapshot.activePersonaKey;
      final profiles = Map.of(snapshot.profiles);
      final stamps = <String, int>{};
      for (final key in data.keys) {
        final entry = merged[key];
        if (entry is! Map || entry['at'] is! int) continue;
        final at = entry['at'] as int;
        if (at <= ((data[key] as Map)['at'] as int)) continue;
        if (key == 'active') {
          final selected = entry['value'];
          if (selected is! String || !builtInPersonas.contains(selected)) {
            continue;
          }
          active = selected;
        } else {
          final profile = CompanionProfile.tryParse(entry['value']);
          if (profile?.personaKey != key || profile == null) continue;
          profiles[key] = profile;
        }
        stamps[key] = at;
      }
      if (stamps.isEmpty) return false;
      final next = CompanionRegistrySnapshot(
        activePersonaKey: active,
        profiles: profiles,
        revision: snapshot.revision + 1,
      );
      final saved = await prefs.setString(
        _prefKeyProfilesJson,
        jsonEncode({for (final e in profiles.entries) e.key: e.value.toJson()}),
      );
      if (!saved || !await prefs.setString(_prefKeyActivePersona, active)) {
        return false;
      }
      for (final e in stamps.entries) {
        await prefs.setInt('$_peerStamp${e.key}', e.value);
      }
      _applySnapshot(next);
      return true;
    });
  }

  static Future<void> _persist(
    CompanionRegistrySnapshot snapshot, {
    SharedPreferences? prefs,
  }) async {
    try {
      final SharedPreferences p =
          prefs ?? await SharedPreferences.getInstance();
      await p.setString(_prefKeyActivePersona, snapshot.activePersonaKey);
      final Map<String, Object?> encoded = <String, Object?>{
        for (final MapEntry<String, CompanionProfile> e
            in snapshot.profiles.entries)
          e.key: e.value.toJson(),
      };
      await p.setString(_prefKeyProfilesJson, jsonEncode(encoded));
      final before = activeCompanionNotifier.value;
      final now = DateTime.now().microsecondsSinceEpoch;
      if (snapshot.activePersonaKey != before.activePersonaKey) {
        await p.setInt('${_peerStamp}active', now);
      }
      for (final key in builtInPersonas) {
        if (!mapEquals(
          snapshot.profileFor(key).toJson(),
          before.profileFor(key).toJson(),
        )) {
          await p.setInt('$_peerStamp$key', now);
        }
      }
    } catch (_) {
      // 测试无 SharedPreferences 实现时仅保留内存状态。
    }
  }

  static void _applySnapshot(CompanionRegistrySnapshot snapshot) {
    activeCompanionNotifier.value = snapshot;
    final CompanionProfile profile = snapshot.activeProfile;
    PartnerCopy.applyProfile(
      displayName: profile.displayName,
      pronoun: profile.pronoun,
    );
  }
}
