import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';

/// 伙伴资源包（pack）契约（契构 §7.2）。
///
/// 版本化资源包位于 `assets/pets/<packId>/`，资源身份是
/// `(packId, packVersion, contentHash)`。**packVersion 不可变**：内容变了必须
/// 升版，否则历史会话按旧版本回放会拿到改过的资源，原意被悄悄改写。
///
/// A 只冻结 schema，交付 `placeholder-test`；生产 pack
/// `dafeiyu-core` 由 B 建设——两者用同一套结构，B 不改 schema。
///
/// 校验不在这里：真门禁是 `lib/present/pack_validator.dart::PackValidator`
/// 与 `tools/build_pet_pack.py`。批 W5-3 删掉了本文件里那套零消费方的
/// `PartnerPackValidator`（详见文件末的分工说明）。
class PartnerPackManifest {
  /// 呈现契约兼容版本（manifest 与消费端对齐的契约版本号）。
  static const contractVersion = 1;

  final String packId;
  final String packVersion;

  /// 入选并纳入包内的实际二进制按稳定顺序计算的哈希。
  final String contentHash;

  /// 头像文件相对路径（App 席位、气泡、提醒、息屏卡同源使用）。
  final String avatar;

  /// 静态形象文件相对路径（static 档与缺资源的兜底）。
  final String staticImage;

  /// 六状态槽 → 资源相对路径。**六个槽必须齐全**（生产 pack）。
  final Map<String, PartnerPackAsset> stateSlots;
  final Map<String, String> staticStateSlots;

  /// 短事件（success/failure/reminder/greeting）→ 资源。
  final Map<String, PartnerPackAsset> shortEvents;

  /// 表情 id → 表情定义（含语义标签）。
  final Map<String, PartnerPackEmotion> emotions;

  /// 来源元数据（生成方式、模型/日期、署名）。
  final Map<String, dynamic> attribution;

  /// 圆形席位与行内表情共用的固定基准裁切参数（缩放倍数、锚点 X/Y）。
  final double seatViewportScale;
  final double seatViewportAnchorX;
  final double seatViewportAnchorY;

  /// 语义标签 -> 动作 ID 列表一对多池（来自外部包 `semanticPools`）。
  final Map<String, List<String>> semanticPools;

  const PartnerPackManifest({
    required this.packId,
    required this.packVersion,
    required this.contentHash,
    required this.avatar,
    required this.staticImage,
    required this.stateSlots,
    this.staticStateSlots = const <String, String>{},
    required this.shortEvents,
    required this.emotions,
    this.attribution = const {},
    this.seatViewportScale = 1.0,
    this.seatViewportAnchorX = 0.5,
    this.seatViewportAnchorY = 0.5,
    this.semanticPools = const {},
  });

  bool get hasSeatViewport =>
      (seatViewportScale - 1.0).abs() > 1e-4 ||
      (seatViewportAnchorX - 0.5).abs() > 1e-4 ||
      (seatViewportAnchorY - 0.5).abs() > 1e-4;

  /// 解析 manifest（同时兼容旧静态测试形态与多角色外部包形态）。
  factory PartnerPackManifest.fromJson(Map<String, dynamic> json) {
    final Map<String, PartnerPackAsset> slots = _stateSlotAssets(json);
    final Object? rawVp = json['seatViewport'];
    final double vpScale = rawVp is Map && rawVp['scale'] is num
        ? (rawVp['scale'] as num).toDouble().clamp(0.5, 4.0)
        : 1.0;
    final double vpAnchorX = rawVp is Map && rawVp['anchorX'] is num
        ? (rawVp['anchorX'] as num).toDouble().clamp(0.0, 1.0)
        : 0.5;
    final double vpAnchorY = rawVp is Map && rawVp['anchorY'] is num
        ? (rawVp['anchorY'] as num).toDouble().clamp(0.0, 1.0)
        : 0.5;
    final Map<String, List<String>> semPools = <String, List<String>>{};
    final Object? rawSem = json['semanticPools'];
    if (rawSem is Map) {
      for (final MapEntry<Object?, Object?> e in rawSem.entries) {
        if (e.value is! List) continue;
        final List<String> items = <String>[
          for (final Object? x in (e.value as List))
            if (x is String && x.trim().isNotEmpty) x.trim(),
        ];
        if (items.isNotEmpty) {
          semPools[e.key.toString()] = List<String>.unmodifiable(items);
        }
      }
    }

    return PartnerPackManifest(
      packId: json['packId'] as String? ?? '',
      packVersion: json['packVersion']?.toString() ?? '',
      contentHash: json['contentHash'] as String? ?? '',
      avatar: _pathOf(json['avatar']),
      staticImage: _staticImageOf(json),
      stateSlots: slots,
      staticStateSlots: _staticStateSlotPaths(json),
      shortEvents: _shortEventsOf(json),
      emotions: _emotionAssetsOf(json),
      attribution: json['attribution'] is Map
          ? Map<String, dynamic>.from(json['attribution'] as Map)
          : const {},
      seatViewportScale: vpScale,
      seatViewportAnchorX: vpAnchorX,
      seatViewportAnchorY: vpAnchorY,
      semanticPools: Map<String, List<String>>.unmodifiable(semPools),
    );
  }

  /// 取一个「可以是字符串、也可以是 `{path: ...}` 对象」的路径。
  ///
  /// `avatar` 在构建期形态里是对象（带 sha256 与 sourceAction），
  /// 在更早的手写形态里是纯字符串。两种都要吃。
  static String _pathOf(Object? raw) {
    if (raw is String) return raw;
    if (raw is Map && raw['path'] is String) return raw['path'] as String;
    return '';
  }

  /// 静态形象路径。
  ///
  /// 生产 manifest **没有**顶层 `static` 键：静态档读的是各槽的 `staticFrame`。
  /// 因此兜底取 `stateSlots_assets.idle.staticFrame.path`——那正是「空闲时的静态形象」，
  /// 与 `static` 的语义一致（契约 `03` §3.10.3「静态帧 = 该槽动画的首帧整帧」）。
  static Map<String, String> _staticStateSlotPaths(Map<String, dynamic> json) {
    final Object? declared = json['stateSlots_assets'];
    if (declared is! Map) return const <String, String>{};
    return <String, String>{
      for (final entry in declared.entries)
        if (entry.key is String && entry.value is Map &&
            _pathOf(entry.value['staticFrame']).isNotEmpty)
          entry.key as String: _pathOf(entry.value['staticFrame']),
    };
  }

  static String _staticImageOf(Map<String, dynamic> json) {
    final Object? direct = json['static'];
    if (direct is String && direct.isNotEmpty) return direct;
    if (direct is Map && direct['path'] is String) {
      return direct['path'] as String;
    }
    final Object? slots = json['stateSlots_assets'];
    if (slots is Map) {
      final Object? idle = slots['idle'];
      if (idle is Map) {
        final Object? frame = idle['staticFrame'];
        if (frame is Map && frame['path'] is String) {
          return frame['path'] as String;
        }
      }
    }
    return '';
  }

  /// 六槽资源。
  ///
  /// `stateSlots` 是**数组**时，真正的资源在 `stateSlots_assets` 下，
  /// 取每槽的 `animated`（没有 animated 时退 `staticFrame`）。
  /// 是 Map 时按旧形态直接解析。
  static Map<String, PartnerPackAsset> _stateSlotAssets(
    Map<String, dynamic> json,
  ) {
    final Object? raw = json['stateSlots'];
    if (raw is Map) return _assetMap(raw);

    final Map<String, PartnerPackAsset> out = <String, PartnerPackAsset>{};
    final Object? declared = json['stateSlots_assets'];
    if (declared is Map) {
      for (final MapEntry<Object?, Object?> e in declared.entries) {
        final Object? node = e.value;
        if (node is! Map) continue;
        final Object? anim = node['animated'];
        final Object? frame = node['staticFrame'];
        final Object? picked = (anim is Map && anim['path'] is String)
            ? anim
            : (frame is Map && frame['path'] is String ? frame : null);
        if (picked is Map) {
          out[e.key.toString()] = PartnerPackAsset.fromJson(
            Map<String, dynamic>.from(picked),
          );
        }
      }
    }
    return out;
  }

  /// 短事件资源（`success/failure/reminder/greeting`）。
  ///
  /// 生产 manifest 把它们放在 `assets` 里并加 `event:` 前缀，
  /// 这里剥掉前缀后作为键。
  static Map<String, PartnerPackAsset> _shortEventsOf(
    Map<String, dynamic> json,
  ) {
    const String prefix = 'event:';
    final Map<String, PartnerPackAsset> out = <String, PartnerPackAsset>{};

    // 旧形态：顶层 `shortEvents` 直接是映射。
    final Object? legacy = json['shortEvents'];
    if (legacy is Map) {
      for (final MapEntry<Object?, Object?> e in legacy.entries) {
        final String key = e.key.toString();
        if (e.value is String) {
          out[key] = PartnerPackAsset(path: e.value! as String);
        } else if (e.value is Map) {
          out[key] = PartnerPackAsset.fromJson(
            Map<String, dynamic>.from(e.value! as Map),
          );
        }
      }
      return out;
    }

    // 生产形态：在 `assets` 下带前缀。
    final Object? assets = json['assets'];
    if (assets is Map) {
      for (final MapEntry<Object?, Object?> e in assets.entries) {
        final String key = e.key.toString();
        if (!key.startsWith(prefix)) continue;
        if (e.value is! Map) continue;
        out[key.substring(prefix.length)] = PartnerPackAsset.fromJson(
          Map<String, dynamic>.from(e.value! as Map),
        );
      }
    }
    return out;
  }

  /// 表情与短事件共用 `assets` 映射，短事件带 `event:` 前缀。
  ///
  /// 生产 manifest 没有顶层 `emotions` 键——表情就在 `assets` 里，
  /// 语义标签在条目的 `label` 字段（`PartnerPackEmotion.fromJson` 已在读它）。
  static Map<String, PartnerPackEmotion> _emotionAssetsOf(
    Map<String, dynamic> json,
  ) {
    final Object? legacy = json['emotions'];
    if (legacy is Map) return _emotionMap(legacy);

    final Map<String, PartnerPackEmotion> out = <String, PartnerPackEmotion>{};
    final Object? assets = json['assets'];
    if (assets is Map) {
      for (final MapEntry<Object?, Object?> e in assets.entries) {
        final String key = e.key.toString();
        if (key.startsWith('event:')) continue; // 事件归 shortEvents
        if (e.value is! Map) continue;
        out[key] = PartnerPackEmotion.fromJson(
          Map<String, dynamic>.from(e.value as Map),
        );
      }
    }
    return out;
  }

  Map<String, dynamic> toJson() => {
    'contractVersion': contractVersion,
    'packId': packId,
    'packVersion': packVersion,
    'contentHash': contentHash,
    'avatar': avatar,
    'static': staticImage,
    'stateSlots': {
      for (final entry in stateSlots.entries) entry.key: entry.value.toJson(),
    },
    'shortEvents': {
      for (final entry in shortEvents.entries) entry.key: entry.value.toJson(),
    },
    'emotions': {
      for (final entry in emotions.entries) entry.key: entry.value.toJson(),
    },
    'attribution': attribution,
  };

  static Map<String, PartnerPackAsset> _assetMap(Object? raw) {
    if (raw is! Map) return const {};
    final result = <String, PartnerPackAsset>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is String) {
        result[entry.key.toString()] = PartnerPackAsset(path: value);
      } else if (value is Map) {
        result[entry.key.toString()] = PartnerPackAsset.fromJson(
          Map<String, dynamic>.from(value),
        );
      }
    }
    return result;
  }

  static Map<String, PartnerPackEmotion> _emotionMap(Object? raw) {
    if (raw is! Map) return const {};
    return {
      for (final entry in raw.entries)
        entry.key.toString(): PartnerPackEmotion.fromJson(
          entry.value is Map
              ? Map<String, dynamic>.from(entry.value as Map)
              : const {},
        ),
    };
  }
}

/// 一个资源文件（可选几何/时长信息）。
class PartnerPackAsset {
  final String path;

  /// 帧宽高（动画资源用）。
  final int? width;
  final int? height;

  /// 时长（毫秒，动画资源用）。
  final int? durationMs;

  const PartnerPackAsset({
    required this.path,
    this.width,
    this.height,
    this.durationMs,
  });

  factory PartnerPackAsset.fromJson(Map<String, dynamic> json) =>
      PartnerPackAsset(
        path: json['path'] as String? ?? '',
        width: (json['width'] as num?)?.toInt(),
        height: (json['height'] as num?)?.toInt(),
        durationMs: (json['durationMs'] as num?)?.toInt(),
      );

  Map<String, dynamic> toJson() => {
    'path': path,
    if (width != null) 'width': width,
    if (height != null) 'height': height,
    if (durationMs != null) 'durationMs': durationMs,
  };
}

/// 表情定义（段尾 inline 表情的唯一资源）。
class PartnerPackEmotion {
  final String path;

  /// 语义标签（资源缺失时回退为文本标签，历史回放按它保持一致）。
  final String label;

  const PartnerPackEmotion({required this.path, required this.label});

  factory PartnerPackEmotion.fromJson(Map<String, dynamic> json) =>
      PartnerPackEmotion(
        path: json['path'] as String? ?? '',
        label: json['label'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {'path': path, 'label': label};
}

/// pack 全局状态槽闭集（契约 §7.2：「全局状态槽是闭集，manifest 只能声明其
/// 成员，不得创造槽位」）。
class PartnerPackStateSlots {
  PartnerPackStateSlots._();

  /// 六槽，按优先级从低到高覆盖。
  static const idle = 'idle';
  static const listening = 'listening';
  static const thinking = 'thinking';
  static const speaking = 'speaking';
  static const executing = 'executing';
  static const waitingConfirmation = 'waiting_confirmation';

  static const all = [
    idle,
    listening,
    thinking,
    speaking,
    executing,
    waitingConfirmation,
  ];

  /// 优先级（越大越覆盖）。roam 是 idle 的本地行为变体，不是新槽。
  static int priorityOf(String slot) {
    final index = all.indexOf(slot);
    return index < 0 ? -1 : index;
  }
}

/// 生产 pack 必须覆盖的基础表情（契约 §7.2：八个是下限，可扩）。
class PartnerPackBaseEmotions {
  PartnerPackBaseEmotions._();

  static const neutral = 'neutral';
  static const happy = 'happy';
  static const sad = 'sad';
  static const surprised = 'surprised';
  static const thinking = 'thinking';
  static const sleepy = 'sleepy';
  static const cheering = 'cheering';
  static const sorry = 'sorry';

  static const required = [
    neutral,
    happy,
    sad,
    surprised,
    thinking,
    sleepy,
    cheering,
    sorry,
  ];
}

/// 两套 pack 清单类型的分工（与 `lib/present/action_path.dart` 文件头那张表一致）。
///
/// | 类型 | 层 | 装什么 |
/// |---|---|---|
/// | `PartnerPackManifest`（本文件） | `core/partner/` | **显示模型**：头像、六槽、8 个表情、4 个事件。**没有动作池** |
/// | `PackManifest`（`lib/present/pack_loader.dart`） | `present/` | **完整模型**：上面那些 + 动作池 + handoff + 降级结论 |
///
/// 两者**消费方不交叉**，两条实测事实（`test/core/pack_manifest_single_source_test.dart`
/// 会重新验一遍）：① `lib/present/` 下没有任何文件 import 本文件——`PackManifest`
/// 解析 manifest.json 走自己的 `_parseManifest`；② `lib/core/` 下没有任何文件
/// 使用 `PackManifest` 这个类型。要「任意一条动作」必须拿 `present/` 的那份，
/// 本文件只够判「是不是 8 个表情之一」。
///
/// 批 W5-3 删掉了这里的 `PartnerPackValidation` / `PartnerPackIssue` /
/// `PartnerPackValidator` 三个类型：全仓零消费方（含 `test/` 与 `tools/`），
/// 真门禁是 `lib/present/pack_validator.dart::PackValidator` 加
/// `tools/build_pet_pack.py`。唯一还被外部按名字引用的
/// `PartnerPackValidator.computeContentHash` 搬成了本文件顶层函数
/// [computePackContentHash]，算法逐字节不变。

/// 计算 pack 内容哈希：对入选文件的「相对路径 + 内容字节」按路径排序后
/// 逐个喂入 sha256。同版本重复构建必须一致（契约 `07` §7.2）。
///
/// **算法口径（三处必须逐字节同构）**：路径升序 → 每条注入
/// `utf8(相对路径) + 0x00 + 内容字节 + 0x00` → 整体 sha256 的小写十六进制。
///
/// | 实现 | 形态 | 用在 |
/// |---|---|---|
/// | 本函数 | 内容全进内存 | 构建期与测试 |
/// | `lib/present/pack_installer.dart::_contentHashOfDir` | 流式（`File.openRead` 分块喂 digest） | 安装期算 65 MB 的包，峰值只占一个文件 |
/// | `tools/build_pet_pack.py::content_hash_of` | Python | 打包含 |
///
/// 两者结果必须一致：`test/core/pack_manifest_single_source_test.dart` 有断言。
String computePackContentHash(Map<String, List<int>> filesByRelativePath) {
  final paths = filesByRelativePath.keys.toList()..sort();
  // 累加全部字节再一次算：路径与内容之间用 0 分隔，避免 "ab"/"c" 与
  // "a"/"bc" 拼出同一串字节。
  final buffer = BytesBuilder(copy: false);
  for (final path in paths) {
    buffer.add(utf8.encode(path));
    buffer.addByte(0);
    buffer.add(filesByRelativePath[path]!);
    buffer.addByte(0);
  }
  return sha256.convert(buffer.takeBytes()).toString();
}
