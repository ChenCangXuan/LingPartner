/// pet pack 加载器（契约 `03` §3.10.2、§3.10.5；S11）。
///
/// 把磁盘上的 `manifest.json` 读成 [PackManifest]，交给 `PackValidator` 校验，
/// 并产出「六槽资源 key → 实际 asset path」的映射给呈现层用。
///
/// **本文件不做美术判断**：它只回答「manifest 说了什么、文件在不在、hash 对不对」。
/// 「这张图好不好看、占位能不能上线」是 `PackValidator` 的
/// `identicalPlaceholderAssets` 与人工审核的事。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'pack_validator.dart';

/// 一个已加载的 pack。
class LoadedPack {
  const LoadedPack({
    required this.manifest,
    required this.assetRoot,
    required this.validation,
    required this.degradation,
  });

  final PackManifest manifest;

  /// 资产根路径（如 `assets/pets/_placeholder/`）。
  final String assetRoot;

  final PackValidation validation;
  final PackDegradation degradation;

  /// 是否可用（零违规）。
  bool get isValid => validation.ok;

  /// 是否是占位 pack（**不得作最终效果**，S11）。
  bool get isPlaceholder => manifest.packVersion == '0.0.1' && !validation.ok;

  /// 某槽的动画资源完整路径。
  ///
  /// 返回 null 表示该槽不可用（该槽应降级为 static 或 text）。
  String? animatedPathFor(String slot) {
    final PackSlotAssets? assets = manifest.slotAssets[slot];
    if (assets == null) return null;
    return '$assetRoot${assets.animated.path}';
  }

  /// 某槽的静态关键帧完整路径。
  String? staticPathFor(String slot) {
    final PackSlotAssets? assets = manifest.slotAssets[slot];
    final PackAssetDeclaration? frame = assets?.staticFrame;
    if (frame == null) return null;
    return '$assetRoot${frame.path}';
  }

  /// 某表情的资源完整路径。
  String? emotionPathFor(String emotionId) {
    final PackAssetDeclaration? asset = manifest.emotionAssets[emotionId];
    if (asset == null) return null;
    return '$assetRoot${asset.path}';
  }

  /// 头像完整路径。
  String get avatarPath => '$assetRoot${manifest.avatar.path}';

  /// 某条动作的动画完整路径（动作池，契约 §3.10.3a）。
  ///
  /// 返回 null 表示该 pack 没有这条动作——渲染层应忽略而不是报错。
  String? extraAnimationPathFor(String actionId) {
    final ExtraAnimation? anim = manifest.extraAnimations[actionId];
    if (anim == null) return null;
    return '$assetRoot${anim.asset.path}';
  }

  /// 某条交接演出的完整路径（契约 `03` §3.10.3b）。
  ///
  /// [kind] ∈ `exit` / `enter`（[PackContract.handoffKinds]）。
  /// 返回 null 表示该 pack 没有这条交接演出——**交接必须能跳过动画直接切换**，
  /// 素材缺失不得卡住交接（§3.10.3b 表「缺素材时」一行）。
  ///
  /// 与 [extraAnimationPathFor] 分开是刻意的：交接不进可播集合（H7），
  /// 调用方拿错方法就拿不到路径，而不是悄悄把交接当成一条动作播出去。
  String? handoffPathFor(String kind) {
    final PackAssetDeclaration? asset = manifest.handoff[kind];
    if (asset == null) return null;
    return '$assetRoot${asset.path}';
  }

  /// 某短事件的完整路径（四类事件反应）。
  String? eventPathFor(String event) {
    final PackAssetDeclaration? asset = manifest.shortEvents[event];
    if (asset == null) return null;
    return '$assetRoot${asset.path}';
  }

  /// 动作池里全部可播动作名。
  List<String> get extraAnimationIds => manifest.extraAnimations.keys.toList();
}

/// 加载结果（成功或失败原因）。
class PackLoadResult {
  const PackLoadResult({this.pack, this.error});

  final LoadedPack? pack;

  /// 加载失败原因（`manifest-missing` / `manifest-invalid-json` /
  /// `manifest-bad-shape` / `asset-missing`）。
  final String? error;

  bool get ok => pack != null;
}

/// 从 Flutter asset bundle 加载 pack。
abstract final class PackLoader {
  /// 加载。
  ///
  /// [assetRoot] 必须以 `/` 结尾（如 `assets/pets/_placeholder/`）。
  ///
  /// **失败不抛**：pack 问题只影响表现，不阻塞对话（§3.10.5 末句）。
  /// 返回 `ok=false` 时调用方应让呈现层整面降 `text`。
  static Future<PackLoadResult> load(
    String assetRoot, {
    AssetBundle? bundle,
    bool Function(String path)? assetExists,
  }) async {
    final AssetBundle b = bundle ?? rootBundle;

    String raw;
    try {
      raw = await b.loadString('${assetRoot}manifest.json');
    } catch (_) {
      return const PackLoadResult(error: 'manifest-missing');
    }

    // 文件存在性：用 Flutter 的 asset 清单判断（生产），或注入的谓词（测试）。
    final Set<String> knownAssets = <String>{};
    if (assetExists == null) {
      try {
        final AssetManifest manifestAssets = await AssetManifest.loadFromAssetBundle(
          b,
        );
        knownAssets.addAll(manifestAssets.listAssets());
      } catch (_) {
        // 加载不到 asset 清单时退化为「按 manifest 声明视为存在」，
        // 由 hash 校验兜底。
      }
    }

    bool exists(String relative) {
      if (assetExists != null) return assetExists('$assetRoot$relative');
      if (knownAssets.isEmpty) return true;
      return knownAssets.contains('$assetRoot$relative');
    }

    return _assemble(assetRoot: assetRoot, raw: raw, exists: exists);
  }

  /// 从 **App 私有目录**加载（外置形态，契约 `01` §1.7.5）。
  ///
  /// [directoryRoot] 是绝对路径（`<filesDir>/pets/<packId>/`，结尾 `/` 可省）。
  /// 产出的 [LoadedPack.assetRoot] 就是它，于是 7 个路径方法给出的都是绝对路径，
  /// 渲染层用 `FileImage` 读（见 `lib/present/pack_paths.dart`）。
  ///
  /// 与 [load] 共用同一套解析与校验，**唯一的差别是 manifest 与文件存在性
  /// 从磁盘读**——两条路的降级次序必须一致，否则「装没装包」会让伙伴表现不同。
  static Future<PackLoadResult> loadDirectory(
    String directoryRoot, {
    bool Function(String path)? assetExists,
  }) async {
    final String root = directoryRoot.endsWith('/')
        ? directoryRoot
        : '$directoryRoot/';

    String raw;
    try {
      raw = await File('${root}manifest.json').readAsString();
    } catch (_) {
      return const PackLoadResult(error: 'manifest-missing');
    }

    bool exists(String relative) {
      if (assetExists != null) return assetExists('$root$relative');
      return File('$root$relative').existsSync();
    }

    return _assemble(assetRoot: root, raw: raw, exists: exists);
  }

  /// 两条加载路径的公共后半段：解析 JSON、解析 manifest、跑校验、组装结果。
  static PackLoadResult _assemble({
    required String assetRoot,
    required String raw,
    required bool Function(String relative) exists,
  }) {
    Map<String, Object?> json;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) {
        return const PackLoadResult(error: 'manifest-bad-shape');
      }
      json = decoded;
    } catch (_) {
      return const PackLoadResult(error: 'manifest-invalid-json');
    }

    final PackManifest? manifest = _parseManifest(json);
    if (manifest == null) {
      return const PackLoadResult(error: 'manifest-bad-shape');
    }

    String? hashOf(String relative) {
      final PackAssetDeclaration? declared = _declaredAsset(manifest, relative);
      // 无法在这里真的算 asset 的 sha256（Flutter 没给算 hash 的 API）。
      // 所以 hash 校验在这里**只做 manifest 内部一致性**：
      // 同一个路径在多处声明时 hash 必须相同。
      // 真实 hash 校验归构建管线（`tools/build_placeholder_pack.py` 一侧）。
      return declared?.sha256Hex;
    }

    final PackValidation validation = PackValidator(
      assetExists: exists,
      assetHash: hashOf,
    ).validate(manifest);

    return PackLoadResult(
      pack: LoadedPack(
        manifest: manifest,
        assetRoot: assetRoot,
        validation: validation,
        degradation: PackDegradation.from(validation),
      ),
    );
  }

  /// 从 manifest 里找到某相对路径的声明（用于 hash 一致性检查）。
  static PackAssetDeclaration? _declaredAsset(
    PackManifest manifest,
    String relative,
  ) {
    if (manifest.avatar.path == relative) return manifest.avatar;
    for (final PackSlotAssets slot in manifest.slotAssets.values) {
      if (slot.animated.path == relative) return slot.animated;
      if (slot.staticFrame?.path == relative) return slot.staticFrame;
    }
    for (final PackAssetDeclaration asset in manifest.emotionAssets.values) {
      if (asset.path == relative) return asset;
    }
    for (final PackAssetDeclaration asset in manifest.shortEvents.values) {
      if (asset.path == relative) return asset;
    }
    // **动作池也要查**（契约 §3.10.3a）。漏了这一处，`PackValidator` 的
    // `_checkExtraAnimations` 会对每个动作报 `assetMissing: 文件读不到
    // （算不出 hash）`——而文件其实都在，只是这个反查表里没登记它们。
    for (final ExtraAnimation anim in manifest.extraAnimations.values) {
      if (anim.asset.path == relative) return anim.asset;
    }
    // **交接演出同样要查**（契约 `03` §3.10.3b）。同一类坑：漏登记会让
    // 校验器对 `handoff/exit.webp` / `handoff/enter.webp` 报
    // `assetMissing（算不出 hash）`，而文件其实在。
    for (final PackAssetDeclaration asset in manifest.handoff.values) {
      if (asset.path == relative) return asset;
    }
    return null;
  }

  /// 解析 manifest JSON。
  static PackManifest? _parseManifest(Map<String, Object?> json) {
    final Object? packId = json['packId'];
    final Object? packVersion = json['packVersion'];
    final Object? contractVersion = json['contractVersion'];
    final Object? stateSlots = json['stateSlots'];
    final Object? emotionIds = json['emotionIds'];
    final Object? avatarJson = json['avatar'];
    if (packId is! String ||
        packVersion is! String ||
        contractVersion is! int ||
        stateSlots is! List ||
        emotionIds is! List ||
        avatarJson is! Map) {
      return null;
    }

    final PackAssetDeclaration? avatar = _parseAsset(avatarJson);
    if (avatar == null) return null;

    // 槽位资源：manifest 里有两个可能的形态
    // （`stateSlots_assets` 对象，或 `stateSlots` 直接给对象）。
    final Map<String, PackSlotAssets> slotAssets = <String, PackSlotAssets>{};
    final Object? rawSlotAssets =
        json['stateSlots_assets'] ?? json['slotAssets'];
    if (rawSlotAssets is Map) {
      for (final MapEntry<Object?, Object?> e in rawSlotAssets.entries) {
        final String slot = e.key.toString();
        final Object? value = e.value;
        if (value is! Map) continue;
        final PackAssetDeclaration? animated = _parseAsset(
          value['animated'] as Map?,
        );
        if (animated == null) continue;
        slotAssets[slot] = PackSlotAssets(
          animated: animated,
          staticFrame: _parseAsset(value['staticFrame'] as Map?),
        );
      }
    }

    // 表情与短事件共用 `assets` 映射，短事件带 `event:` 前缀。
    final Map<String, PackAssetDeclaration> emotionAssets =
        <String, PackAssetDeclaration>{};
    final Map<String, PackAssetDeclaration> shortEvents =
        <String, PackAssetDeclaration>{};
    final Object? rawAssets = json['assets'];
    if (rawAssets is Map) {
      for (final MapEntry<Object?, Object?> e in rawAssets.entries) {
        final String key = e.key.toString();
        final PackAssetDeclaration? asset = _parseAsset(e.value as Map?);
        if (asset == null) continue;
        if (key.startsWith('event:')) {
          shortEvents[key.substring('event:'.length)] = asset;
        } else {
          emotionAssets[key] = asset;
        }
      }
    }

    // 动作池（契约 §3.10.3a）：六槽之外的动作演出。
    // **缺省即不支持**——没有这一段的老 pack 依然合法。
    //
    // 【2026-11-07 修订】**只读** `path`/`sha256`/`loop`/`sourceAction`。
    // 原实现把循环类与一次性类各自的时长键折成一个统一毫秒字段，缺省填
    // 3000——那个常量正是 H3 禁止的「第二个真源」。现在这两个键**连读都不
    // 读**（解析后的模型里没有承载时长的字段），原文键名抄进
    // `extraAnimationRawKeys` 交给校验器判 `extra_duration_declared`
    // （SPEC §7.4.3 / §7.4.7）。
    final Map<String, ExtraAnimation> extraAnimations =
        <String, ExtraAnimation>{};
    final Map<String, Set<String>> extraAnimationRawKeys =
        <String, Set<String>>{};
    final Object? rawExtra = json['extraAnimations'];
    if (rawExtra is Map) {
      for (final MapEntry<Object?, Object?> e in rawExtra.entries) {
        final String id = e.key.toString();
        final Object? value = e.value;
        if (value is! Map) continue;
        final PackAssetDeclaration? asset = _parseAsset(value);
        if (asset == null) continue;
        extraAnimationRawKeys[id] = <String>{
          for (final Object? k in value.keys) k.toString(),
        };
        // 可选时间字段（转换期写入）：形状不对只按缺省处理，不抛异常、不拒包。
        final Object? rawAvailability = value['availability'];
        final Map<String, Object?> availability = rawAvailability is Map
            ? <String, Object?>{
                for (final MapEntry<Object?, Object?> a
                    in rawAvailability.entries)
                  a.key.toString(): a.value,
              }
            : const <String, Object?>{};
        final String mobility =
            value['mobility'] == 'locomotion' ? 'locomotion' : 'stationary';
        // 四值白名单（批 IDLE-LAND）：breath / interlude / show / held。
        // 不认识的（含缺失）一律 held——不进任何自动层，只可被点名。
        final String idleTier = normalizeIdleTier(value['idleTier']);
        // 语义分类（移动类判据的第二来源，设计 §4.3）：真包可能整段没有
        // 这个键（dafeiyu-core），缺失即 null，不拒包。
        final Object? rawCategory = value['category'];
        final String? category = rawCategory is String &&
                rawCategory.trim().isNotEmpty
            ? rawCategory.trim()
            : null;
        extraAnimations[id] = ExtraAnimation(
          id: id,
          asset: asset,
          loop: value['loop'] == true,
          availability: availability,
          mobility: mobility,
          idleTier: idleTier,
          category: category,
        );
      }
    }

    // 交接演出（契约 `03` §3.10.3b）：**可选段**，缺省即空 Map。
    final Map<String, PackAssetDeclaration> handoff =
        <String, PackAssetDeclaration>{};
    final Map<String, Set<String>> handoffRawKeys = <String, Set<String>>{};
    _parseHandoff(json['handoff'], handoff, handoffRawKeys);

    return PackManifest(
      packId: packId,
      packVersion: packVersion,
      contentHash: (json['contentHash'] as String?) ?? '',
      contractVersion: contractVersion,
      displayName: json['displayName'] as String?,
      description: json['description'] as String?,
      actionCount: json['actionCount'] as int?,
      avatar: avatar,
      stateSlots: <String>[for (final Object? s in stateSlots) s.toString()],
      emotionIds: <String>[for (final Object? e in emotionIds) e.toString()],
      slotAssets: slotAssets,
      emotionAssets: emotionAssets,
      shortEvents: shortEvents,
      extraAnimations: extraAnimations,
      extraAnimationRawKeys: extraAnimationRawKeys,
      handoff: handoff,
      handoffRawKeys: handoffRawKeys,
      seatViewport: SeatViewport.tryParse(json['seatViewport']),
      gestures: PackGestures.tryParse(json['gestures']),
      scenePools: _parsePools(json['scenePools']),
      semanticPools: _parsePools(json['semanticPools']),
    );
  }

  static Map<String, List<String>> _parsePools(Object? raw) {
    if (raw is! Map) return const <String, List<String>>{};
    final Map<String, List<String>> out = <String, List<String>>{};
    for (final MapEntry<Object?, Object?> e in raw.entries) {
      final Object? v = e.value;
      if (v is! List) continue;
      final List<String> list = <String>[
        for (final Object? item in v)
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ];
      if (list.isNotEmpty) {
        out[e.key.toString()] = List<String>.unmodifiable(list);
      }
    }
    return Map<String, List<String>>.unmodifiable(out);
  }

  /// 解析 `handoff` 段（契约 `03` §3.10.3b，SPEC §7.1.4）。
  ///
  /// **可选段**：`null` / 不是对象 / 空对象都得到空 Map，**不是错误**——
  /// 没有交接动画时表面直接切换（§7.4.7「`handoff` 段缺失 → 合法」）。
  ///
  /// 原文键必须逐条抄下来，**连解析失败的那些也要抄**：
  /// 多出来的键（如 `extra`）与值不是对象的条目在解析结果里都不存在，
  /// 只查 [PackManifest.handoff] 会让「keys 非 {exit,enter}」这条判据假绿。
  static void _parseHandoff(
    Object? raw,
    Map<String, PackAssetDeclaration> out,
    Map<String, Set<String>> rawKeysOut,
  ) {
    if (raw is! Map) return;
    for (final MapEntry<Object?, Object?> e in raw.entries) {
      final String kind = e.key.toString();
      final Object? value = e.value;
      if (value is! Map) {
        // 仍然登记一个空键集合之外的存在性标记：用键名本身登记，
        // 让校验器知道「原文里有这一条但解析不了」。
        rawKeysOut[kind] = <String>{};
        continue;
      }
      rawKeysOut[kind] = <String>{
        for (final Object? k in value.keys) k.toString(),
      };
      final PackAssetDeclaration? asset = _parseAsset(value);
      if (asset != null) out[kind] = asset;
    }
  }

  static PackAssetDeclaration? _parseAsset(Map? json) {
    if (json == null) return null;
    final Object? path = json['path'];
    final Object? sha = json['sha256'];
    if (path is! String || sha is! String) return null;
    final Object? source = json['sourceAction'];
    return PackAssetDeclaration(
      path: path,
      sha256Hex: sha,
      sourceAction: source is String ? source : null,
    );
  }
}
