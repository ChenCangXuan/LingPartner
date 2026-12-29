/// 席位素材的**逐素材**渲染调参（用户 2026-11-06 要求）。
///
/// ## 它解决什么
///
/// 每个素材的构图都不一样：`idle` 是趴桌、`building` 是搬东西、`sleeping`
/// 是蜷着。同一组缩放/偏移套到所有素材上必然只有一两张是对的。所以参数必须
/// **跟着每一个素材单独存**——用户原话：「这些数据全都直接跟随着每一个指定的
/// 素材」。
///
/// ## 键的形态
///
/// | 键 | 含义 | 例 |
/// |---|---|---|
/// | `slot.<槽名>` | 六槽之一的槽位图 | `slot.idle`、`slot.listening` |
/// | `extra.<动作名>` | 动作池里的一条动作 | `extra.building`、`extra.idle-look` |
///
/// 前缀让「谁的数据」永远无歧义（槽与动作是两个闭集，但将来可能重名）。
///
/// ## 保存
///
/// 调参结果写进 App 私有目录的 `seat_art_tuning.json`。保存后面板显示文件
/// 绝对路径与 JSON 全文——用户照着报数，或直接从设备把文件读回来。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 一个素材的摆放参数。
@immutable
class ArtPlacement {
  const ArtPlacement({this.scale = 1.0, this.offsetX = 0, this.offsetY = 0});

  /// 缩放倍数（1.0 = 素材原样铺满容器）。
  final double scale;

  /// 水平偏移（**dp**，正数向右）。
  ///
  /// **为什么用 dp 而不是比例**：手动校准要的是「再往右一点」这种绝对手感；
  /// 比例会随容器尺寸变化，同一个数值在不同屏幕上挪的距离不一样。
  final double offsetX;

  /// 垂直偏移（**dp**，正数向下）。
  final double offsetY;

  /// 是否是默认值（未调过）。
  bool get isDefault => scale == 1.0 && offsetX == 0 && offsetY == 0;

  ArtPlacement copyWith({double? scale, double? offsetX, double? offsetY}) =>
      ArtPlacement(
        scale: scale ?? this.scale,
        offsetX: offsetX ?? this.offsetX,
        offsetY: offsetY ?? this.offsetY,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'scale': double.parse(scale.toStringAsFixed(3)),
    'x': double.parse(offsetX.toStringAsFixed(1)),
    'y': double.parse(offsetY.toStringAsFixed(1)),
  };

  static ArtPlacement fromJson(Map<String, Object?> json) => ArtPlacement(
    scale: (json['scale'] as num?)?.toDouble() ?? 1.0,
    offsetX: (json['x'] as num?)?.toDouble() ?? 0,
    offsetY: (json['y'] as num?)?.toDouble() ?? 0,
  );

  @override
  bool operator ==(Object other) =>
      other is ArtPlacement &&
      other.scale == scale &&
      other.offsetX == offsetX &&
      other.offsetY == offsetY;

  @override
  int get hashCode => Object.hash(scale, offsetX, offsetY);

  @override
  String toString() =>
      'scale=${scale.toStringAsFixed(2)} x=${offsetX.toStringAsFixed(1)} '
      'y=${offsetY.toStringAsFixed(1)}';
}

/// 键的构造与解析（唯一实现，别在别处拼字符串）。
abstract final class ArtKeys {
  static const String slotPrefix = 'slot.';
  static const String extraPrefix = 'extra.';

  static String forSlot(String slotWire) => '$slotPrefix$slotWire';

  static String forAction(String action) => '$extraPrefix$action';

  /// 从键里取槽名（不是槽位键时返回 null）。
  static String? slotOf(String key) =>
      key.startsWith(slotPrefix) ? key.substring(slotPrefix.length) : null;

  /// 从键里取动作名（不是动作键时返回 null）。
  static String? actionOf(String key) =>
      key.startsWith(extraPrefix) ? key.substring(extraPrefix.length) : null;

  /// 人读的名字（面板显示用）。
  static String display(String key) {
    final String? slot = slotOf(key);
    if (slot != null) return '槽位图 · $slot';
    final String? action = actionOf(key);
    if (action != null) return '动作 · $action';
    return key;
  }
}

/// 进程内单例（面板写、席位读）。
///
/// **为什么是全局而不是构造参数**：调参面板是覆盖在页面上的一层，与席位
/// 在 widget 树上不是父子关系；一层层传要穿过整条页面结构，而它本质上是
/// 「全局调试开关」，单例是准确的表达。
class SeatArtTuningStore {
  SeatArtTuningStore();

  static SeatArtTuningStore? _instance;

  static SeatArtTuningStore get instance => _instance ??= SeatArtTuningStore();

  /// 缩放范围（再小看不出是谁，再大只剩一块色块）。
  static const double minScale = 0.4;
  static const double maxScale = 3.0;

  /// 偏移的绝对上限（dp）。容器 100dp，超过半直径素材基本已挪出容器。
  static const double maxOffset = 60;

  /// 缩放步进（面板左右按钮每次加减的量）。
  ///
  /// 0.05 是「能看出差别、又不至于点十几次」的折中；精确值仍可直接填数字。
  static const double scaleStep = 0.05;

  /// 单次点按的步长（dp）。
  ///
  /// **1dp 而不是 2**（用户 2026-11-06 裁定）：手动校准要的是「再挪一像素
  /// 试试」这种精度，2dp 一跳太粗，调细处只能靠反复试凑。
  static const double step = 1;

  /// 落盘文件名。
  static const String fileName = 'seat_art_tuning.json';

  /// 逐素材参数（键见 [ArtKeys]）。
  final ValueNotifier<Map<String, ArtPlacement>> placements =
      ValueNotifier<Map<String, ArtPlacement>>(const <String, ArtPlacement>{});

  /// 面板里**手动选中并停在屏幕上**的素材键（null = 自动）。
  ///
  /// 非 null 时席位固定显示这一条，待机轮播与短事件都不覆盖它
  /// （用户：「我选了某一个动作，它别给我自动切走就行」）。
  final ValueNotifier<String?> manualArtKey = ValueNotifier<String?>(null);

  /// 动作图是否**垫一层席位底图**（叠层参考模式）。
  ///
  /// ## 为什么默认关（用户 2026-11-07 裁定）
  ///
  /// 用户原话：「前边定下来的那些可播放且显然是叠了两层在显示的，不过叠着
  /// 显示也可以作为一个参考模式做成功能，但应该可指定叠某个在下方，可关闭叠底。
  /// 现在纯粹是个 bug。」
  ///
  /// 关掉时行为是**替换**：有动作就只画动作图，没有就只画槽位图。这正是
  /// `seat_extra_playback.dart` 文件头「四条纪律」第 4 条原本写下的语义——
  /// 代码却一直在 `Stack`，于是 `vanish`（末帧全透明）会把下面的席位图
  /// 透出来，看起来像两个影子叠着。
  ///
  /// 打开时是**叠层参考**：动作图盖在席位图上，用于观察素材与底图的相对位置
  /// （例如核对 `appear` 的特效是否刚好覆盖住席位）。
  ///
  /// **不持久化**：这是调试期观感开关，不是素材参数；重启回到默认（关）。
  final ValueNotifier<bool> underlayEnabled = ValueNotifier<bool>(false);

  /// 上一次保存的绝对路径（保存后填，供面板显示）。
  final ValueNotifier<String?> lastSavedPath = ValueNotifier<String?>(null);

  bool _loaded = false;

  /// 取某素材的摆放参数（没有就是默认）。
  ArtPlacement forKey(String key) =>
      placements.value[key] ?? const ArtPlacement();

  /// 直接设置某素材的整组参数。
  void setPlacement(String key, ArtPlacement placement) {
    final ArtPlacement old = forKey(key);
    if (old == placement) return; // 滑杆高频回调不能打满整页重建
    final Map<String, ArtPlacement> next = Map<String, ArtPlacement>.from(
      placements.value,
    );
    if (placement.isDefault) {
      next.remove(key);
    } else {
      next[key] = placement;
    }
    placements.value = next;
  }

  /// 改缩放。
  void setScale(String key, double scale) => setPlacement(
    key,
    forKey(key).copyWith(scale: scale.clamp(minScale, maxScale)),
  );

  /// 按步长挪（[dx]/[dy] 以 dp 为单位）。
  void nudge(String key, double dx, double dy) {
    final ArtPlacement p = forKey(key);
    final double nx = (p.offsetX + dx).clamp(-maxOffset, maxOffset);
    final double ny = (p.offsetY + dy).clamp(-maxOffset, maxOffset);
    if (nx == p.offsetX && ny == p.offsetY) return;
    setPlacement(key, p.copyWith(offsetX: nx, offsetY: ny));
  }

  /// 只复位缩放。
  void resetScale(String key) =>
      setPlacement(key, forKey(key).copyWith(scale: 1.0));

  /// 只复位偏移。
  void resetOffset(String key) =>
      setPlacement(key, forKey(key).copyWith(offsetX: 0, offsetY: 0));

  /// 复位单个素材（删掉它的条目）。
  void resetKey(String key) => setPlacement(key, const ArtPlacement());

  /// 复位全部（含回到自动播放）。
  void resetAll() {
    placements.value = const <String, ArtPlacement>{};
    manualArtKey.value = null;
  }

  /// 把某一素材的**缩放**复制到指定的全部键（用户 2026-11-06 要求）。
  ///
  /// 用户原话：「缩放比率加一个按钮，可以应用到全部。这样我一个参数好用
  /// 我就可以复制了。」
  ///
  /// **只复制缩放，不动 offset**：每张图的角色位置不同，偏移必须各调各的；
  /// 缩放是「角色占多大」的相对量，才值得批量套用。
  ///
  /// [targets] 是目标键集合（通常是「全部已声明素材」）。源键不在其中也会
  /// 被写入——调参的人点的是「用这个倍率」，不该因为漏了源键而少写一条。
  void applyScaleToAll(String sourceKey, Iterable<String> targets) {
    final double scale = forKey(sourceKey).scale;
    if (scale == 1.0 && !placements.value.containsKey(sourceKey)) return;
    final Map<String, ArtPlacement> next = Map<String, ArtPlacement>.from(
      placements.value,
    );
    for (final String key in targets) {
      final ArtPlacement old = next[key] ?? const ArtPlacement();
      final ArtPlacement updated = old.copyWith(scale: scale);
      if (updated.isDefault) {
        next.remove(key);
      } else {
        next[key] = updated;
      }
    }
    placements.value = next;
  }

  /// 手动选一条动作（停在屏幕上，可调它的参数）。null = 回到自动。
  void selectAction(String? action) => manualArtKey.value =
      (action == null || action.isEmpty) ? null : ArtKeys.forAction(action);

  /// 手动选一槽的槽位图（停在屏幕上，可调它的参数）。
  void selectSlot(String slotWire) =>
      manualArtKey.value = ArtKeys.forSlot(slotWire);

  /// 回到自动播放。
  void backToAuto() => manualArtKey.value = null;

  /// 导出 JSON（面板展示与落盘共用同一份，不写两套）。
  ///
  /// 键按字母序排列：`Map` 插入序会随点击顺序漂移，排序后两次导出可逐字比对。
  String exportJson() {
    final List<String> keys = placements.value.keys.toList()..sort();
    return const JsonEncoder.withIndent('  ').convert(<String, Object?>{
      'version': 1,
      'note':
          '席位素材逐素材调参（debug）。键：slot.<槽名> / extra.<动作名>；'
          'scale 为素材缩放，x/y 为 dp 偏移（正=右/下）。',
      'placements': <String, Object?>{
        for (final String k in keys) k: placements.value[k]!.toJson(),
      },
    });
  }

  /// 保存到 App 私有目录，返回文件绝对路径。
  ///
  /// **失败不抛**：调试设施坏在写盘上不该让页面崩；null 由面板提示。
  Future<String?> save() async {
    try {
      final Directory dir = await getApplicationSupportDirectory();
      final File file = File('${dir.path}/$fileName');
      await file.writeAsString(exportJson(), flush: true);
      lastSavedPath.value = file.path;
      return file.path;
    } catch (_) {
      return null;
    }
  }

  /// 从磁盘恢复（幂等；没有文件就保持空表）。
  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final Directory dir = await getApplicationSupportDirectory();
      final File file = File('${dir.path}/$fileName');
      if (!await file.exists()) return;
      final Object? raw = jsonDecode(await file.readAsString());
      if (raw is! Map<String, Object?>) return;
      final Object? body = raw['placements'];
      if (body is! Map<String, Object?>) return;
      final Map<String, ArtPlacement> restored = <String, ArtPlacement>{};
      for (final MapEntry<String, Object?> e in body.entries) {
        final Object? v = e.value;
        if (v is Map<String, Object?>) {
          restored[e.key] = ArtPlacement.fromJson(v);
        }
      }
      if (restored.isNotEmpty) placements.value = restored;
      lastSavedPath.value = file.path;
    } catch (_) {
      // 文件坏了就当没有——调试设施不因历史脏数据阻断启动。
    }
  }

  /// 仅供测试：解除单例绑定。
  @visibleForTesting
  void disposeForTest() {
    if (identical(_instance, this)) _instance = null;
    placements.dispose();
    manualArtKey.dispose();
    underlayEnabled.dispose();
    lastSavedPath.dispose();
  }
}
