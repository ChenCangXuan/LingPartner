/// 外观设置的持久化（契约 `07` §7.1.1 D1；验收 S20）。
///
/// ## 为什么需要它
///
/// 用户 2026-11-08 当面问：「连个深浅色都不给人选，开发了这么久，整个 UI
/// 到底有没有体系？」
///
/// 查证结果：`lib/app/app.dart` 有 `theme` 与 `darkTheme` 两套完整主题，
/// 但**没有 `themeMode` 参数** —— MaterialApp 默认 `ThemeMode.system`，所以
/// 深色跟随系统其实生效，用户**不能选**而已。
///
/// 同时三套调色板预设 v1/v2/v3 里只有 v3 被 `PartnerTokenColors` 取用，
/// 且 light/dark **硬钉 `kV3Preset`**。
/// 即：换肤体系建好了三层，产品层一个入口都没有，而且取色被钉死。
///
/// ## 存什么
///
/// - `themeMode`：`system` / `light` / `dark`（三选，与 SymNex 一致）
/// - `palettePresetId`：`v1` / `v2` / `v3`（调色板预设）
///
/// 两项都是**非敏感偏好**，走 SharedPreferences 明文。
/// 默认 `light`：这是信息密度很高的工具界面，浅色是设计基准；
/// 「跟随系统」仍作为可选项保留在设置页。
library;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_icon_settings.dart';
import '../theme/palette/palette_presets.dart';

/// 全局外观状态（本工程不引 riverpod，用 `ValueNotifier` 做最小可观测源）。
///
/// ## 为什么是全局单例
///
/// `MaterialApp` 在 `app.dart` 的根，设置页在 `home_shell.dart` 的子树里，
/// 两者之间隔着导航栈。本工程没有依赖注入容器，也没有 riverpod，硬要把
/// 设置对象从根一路传进设置页会污染 5 个中间组件的构造签名。
///
/// 一个 `ValueNotifier` 是这里最小的正确形态：根 `addListener` 重建主题，
/// 设置页 `value =` 改外观。它只在**外观**这一件事上全局，不承载业务状态。
final ValueNotifier<AppearanceSettings> appearanceNotifier =
    ValueNotifier<AppearanceSettings>(AppearanceSettings());

/// 主题模式（三值闭集）。
enum AppearanceThemeMode {
  system('system', '跟随系统'),
  light('light', '浅色'),
  dark('dark', '深色');

  const AppearanceThemeMode(this.wire, this.label);

  /// 稳定键（持久化与自动化用）。
  final String wire;

  /// 界面文案。
  final String label;

  static AppearanceThemeMode? tryParse(String? value) {
    for (final AppearanceThemeMode m in values) {
      if (m.wire == value) return m;
    }
    return null;
  }
}

/// 应用图标切换后的真实结果。
enum AppIconUpdateOutcome {
  applied,
  saveFailed,
  applyFailedRestored,
  applyFailedNotRestored,
  applyFailedUnconfirmed,
  unavailable,
}

/// 应用图标写入、系统切换与失败恢复的统一提交结果。
class AppIconUpdateResult {
  const AppIconUpdateResult({
    required this.outcome,
    required this.requested,
    this.previous,
    this.confirmed,
  });

  final AppIconUpdateOutcome outcome;
  final AppIconVariant requested;
  final AppIconVariant? previous;

  /// 从存储确认到的最新外观；无法确认时为 null。
  final AppearanceSettings? confirmed;
}

/// 外观设置的值对象 + 持久化。
class AppearanceSettings {
  AppearanceSettings({
    SharedPreferences? prefs,
    this.themeMode = AppearanceThemeMode.light,
    this.palettePresetId = kDefaultPalettePresetId,
    this.appIcon = AppIconVariant.mono,
  }) : _injected = prefs;

  /// 默认调色板预设。
  ///
  /// ## 2026-11-10 从 `v3` 改为 `v2`
  ///
  /// 用户参照图（SymNex 清单页）的页面底色实测是 **rgb(249,248,244)**，
  /// 而 `v2` 的 `surfaceBase = #FAF8F5` = rgb(250,248,245)——差 1，属 PNG
  /// 压缩误差；`v3` 的 `surfaceBase = #F8F8F8` = rgb(248,248,248)，是**纯中性灰**。
  ///
  /// 这就是用户反复说的「雾蒙蒙」「颜色还是没调整对」的根因：
  /// **不是色值写错，是默认预设选错了**。v3 的中性灰底会让整屏发闷，
  /// 而参照图的暖米底（v2）才有那种「纸感」。
  ///
  /// ## 会不会让老用户觉得「一觉醒来颜色全变了」
  ///
  /// 会。但这是**用户明确要求的对齐**（参照图就是 v2），且：
  /// - 已保存偏好的用户不受影响（`load()` 优先读盘）；
  /// - 只有从未选过预设的新装/清数据才落 v2。
  ///
  /// 旧注释说「保持 v3 以免升级时颜色突变」——那个理由在「已经明确要
  /// 对齐参照图」之后不再成立。
  ///
  /// 现在委托 [PalettePresets.defaultId]：默认预设只有一处真源，改默认预设
  /// 不再需要同时改三个文件。
  static const String kDefaultPalettePresetId = PalettePresets.defaultId;

  /// 主题模式在 SharedPreferences 里的键。
  static const String kThemeModeKey = 'appearance.themeMode';

  /// 调色板预设在 SharedPreferences 里的键。
  static const String kPalettePresetKey = 'appearance.palettePreset';

  /// 应用图标在 SharedPreferences 里的键。
  static const String kAppIconKey = 'appearance.appIcon';

  final SharedPreferences? _injected;

  // 不让晚到的跨字段写回覆盖另一字段，也不在页面销毁时取消已受理的写入。
  static Future<void>? _writes;
  static final Expando<bool> _needsReload = Expando<bool>();

  AppearanceThemeMode themeMode;
  String palettePresetId;
  AppIconVariant appIcon;

  /// 复制一份改过的值（**不碰盘**）。
  ///
  /// ## 为什么必须有它（2026-11-09 第二轮，用户实测反馈「切换无效果」）
  ///
  /// 修前设置页写的是：
  ///
  /// ```dart
  /// AppearanceSettings get _a => appearanceNotifier.value;
  /// await _a.setThemeMode(m);        // 原地 mutate 同一个实例
  /// appearanceNotifier.value = _a;   // 赋回同一个实例
  /// ```
  ///
  /// `ValueNotifier` 的 setter 判的是 `newValue == oldValue`；同一个实例恒等，
  /// **于是通知器一次都不触发**，`app.dart` 的监听器不重建，
  /// `MaterialApp.themeMode` 永远停在旧值。
  ///
  /// 证据：用户截图 `docs/evidence/user-feedback-2026-11-09-r2/3-*.png`
  /// 的背景是 `#161616`（v3 深色 `surfaceBase`），而他当时选的是「浅色」。
  ///
  /// 修法不是「加一次 setState」——那只能骗过设置页自己，其它任何读
  /// `themeMode` 的地方仍然拿不到新值。正确形态是**不可变值 + 换实例**：
  /// `copyWith` 产出新对象，赋值必然触发通知。
  AppearanceSettings copyWith({
    AppearanceThemeMode? themeMode,
    String? palettePresetId,
    AppIconVariant? appIcon,
  }) {
    return AppearanceSettings(
      prefs: _injected,
      themeMode: themeMode ?? this.themeMode,
      palettePresetId: palettePresetId ?? this.palettePresetId,
      appIcon: appIcon ?? this.appIcon,
    );
  }

  /// 值相等（`ValueNotifier` 用它判「要不要通知」）。
  ///
  /// 有了它，`copyWith` 产出的新实例在**值没变**时也不会触发多余重建；
  /// 值变了则必然触发。两者合起来才是「切换即生效、重复点同值不抖动」。
  @override
  bool operator ==(Object other) =>
      other is AppearanceSettings &&
      other.themeMode == themeMode &&
      other.palettePresetId == palettePresetId &&
      other.appIcon == appIcon;

  @override
  int get hashCode => Object.hash(themeMode, palettePresetId, appIcon);

  Future<SharedPreferences> _prefs() async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读设置。**没配过返回默认值**（不是返回 null）。
  ///
  /// 与 `RouterSettings.readConfig()` 的语义差别：模型配置没配过时
  /// 必须返回 null（因为「没配」是一个必须被识别的状态，界面要提示去配）；
  /// 而外观「没配过」等价于「用默认外观」，不需要区分。
  /// ## 2026-11-11 修：读盘必须返回**新实例**，不能原地改 `this`
  ///
  /// 用户报「外观设置为浅色，每次软件更新后（即每次重启应用）界面仍是深色，
  /// 但设置页里明明还显示浅色」。
  ///
  /// 根因不是读盘读错了，而是**读到了却没通知**：
  /// `appearanceNotifier` 的初始值就是一个 `AppearanceSettings()` 实例，
  /// `app.dart` 的 `initState` 调的正是 `_appearance.load()` ——
  /// 修前 `load()` 把结果写回 `this` 再 `return this`，于是
  /// `appearanceNotifier.value = loaded` 赋的是**同一个对象**。
  /// `ValueNotifier` 的 setter 判 `newValue == oldValue`（本类重载了 `==`，
  /// 同一个对象必然相等）→ 直接 return，**一次监听都不发** →
  /// `MaterialApp` 不重建 → `themeMode` 永远停在构造时的默认值
  /// `ThemeMode.system`。手机是深色模式时整屏就是深色，而设置页读的是
  /// 被 `load()` 原地改过的那个对象，于是显示「浅色」。两者对不上。
  ///
  /// 为什么只在重启后出现：运行中用户手动切换走的是 `setThemeMode` →
  /// `copyWith` 产出新实例，赋值必然不等、必然通知，所以当场切换是好的。
  ///
  /// 修法与 [copyWith] 同一条纪律：**不可变值 + 换实例**。
  Future<AppearanceSettings> load() async {
    final SharedPreferences p = await _prefs();
    return _readFrom(p);
  }

  /// 重新进入外观时等所有已受理的写入结束，不显示还没落盘的缓存值。
  Future<AppearanceSettings> loadCommitted() => _enqueue(() async {
    final AppearanceSettings loaded = await load();
    _publish(loaded);
    return loaded;
  });

  /// 写主题模式。返回提交时的最新实例，并通知应用使用该状态。
  ///
  /// 修前的签名叫 `Future<void>` 且原地改字段，调用方只能写
  /// `notifier.value = 同一个实例` → 不通知 → 界面不动。返回新实例后，
  /// 写入和通知由共享队列提交，页面不能再把稍早的返回值覆盖到通知器。
  Future<AppearanceSettings> setThemeMode(AppearanceThemeMode mode) =>
      _saveString(kThemeModeKey, mode.wire);

  /// 写调色板预设。语义同 [setThemeMode]。
  Future<AppearanceSettings> setPalettePreset(String presetId) =>
      _saveString(kPalettePresetKey, PalettePresets.byId(presetId).id);

  /// 写应用图标选择。写入与通知在同一次队列提交里完成。
  Future<AppearanceSettings> setAppIcon(AppIconVariant icon) =>
      _saveString(kAppIconKey, icon.wire);

  /// 保存图标并通过系统入口切换；失败时在同一队列里恢复原图标。
  ///
  /// 后续主题、调色板或图标选择都排在本次切换之后，避免平台回调写回
  /// 旧快照。内部只调用不排队的读写函数，防止等自己造成死锁。
  Future<AppIconUpdateResult> applyAppIcon(
    AppIconVariant icon, {
    required Future<void> Function(AppIconVariant icon) apply,
  }) => _enqueue(() async {
    final SharedPreferences p;
    try {
      p = await _prefs();
    } on Object {
      return AppIconUpdateResult(
        outcome: AppIconUpdateOutcome.unavailable,
        requested: icon,
      );
    }

    AppearanceSettings? before;
    try {
      before = await _readFrom(p);
    } on Object {
      before = await _confirmAfterFailure(p);
    }
    if (before == null) {
      return AppIconUpdateResult(
        outcome: AppIconUpdateOutcome.unavailable,
        requested: icon,
      );
    }
    _publish(before);
    final AppIconVariant previous = before.appIcon;

    final AppearanceSettings saved;
    try {
      saved = await _writeStored(p, kAppIconKey, icon.wire);
    } on Object {
      final AppearanceSettings? confirmed = await _confirmAfterFailure(p);
      if (confirmed != null) _publish(confirmed);
      return AppIconUpdateResult(
        outcome: AppIconUpdateOutcome.saveFailed,
        requested: icon,
        previous: previous,
        confirmed: confirmed,
      );
    }

    try {
      await apply(icon);
    } on Object {
      if (previous == icon) {
        _publish(saved);
        return AppIconUpdateResult(
          outcome: AppIconUpdateOutcome.applyFailedRestored,
          requested: icon,
          previous: previous,
          confirmed: saved,
        );
      }

      try {
        final AppearanceSettings restored = await _writeStored(
          p,
          kAppIconKey,
          previous.wire,
        );
        _publish(restored);
        return AppIconUpdateResult(
          outcome: AppIconUpdateOutcome.applyFailedRestored,
          requested: icon,
          previous: previous,
          confirmed: restored,
        );
      } on Object {
        final AppearanceSettings? confirmed = await _confirmAfterFailure(p);
        if (confirmed != null) _publish(confirmed);
        final AppIconUpdateOutcome outcome;
        if (confirmed == null) {
          outcome = AppIconUpdateOutcome.applyFailedUnconfirmed;
        } else if (confirmed.appIcon == previous) {
          outcome = AppIconUpdateOutcome.applyFailedRestored;
        } else {
          outcome = AppIconUpdateOutcome.applyFailedNotRestored;
        }
        return AppIconUpdateResult(
          outcome: outcome,
          requested: icon,
          previous: previous,
          confirmed: confirmed,
        );
      }
    }

    _publish(saved);
    return AppIconUpdateResult(
      outcome: AppIconUpdateOutcome.applied,
      requested: icon,
      previous: previous,
      confirmed: saved,
    );
  });

  static Future<T> _enqueue<T>(Future<T> Function() action) {
    final Future<void> previous = _writes ?? Future<void>.value();
    final Future<T> result = previous.then((_) => action());
    final Future<void> finished = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _writes = finished;
    finished.then((_) {
      if (identical(_writes, finished)) _writes = null;
    });
    return result;
  }

  Future<AppearanceSettings> _saveString(String key, String value) =>
      _enqueue(() async {
        final SharedPreferences p = await _prefs();
        try {
          final AppearanceSettings saved = await _writeStored(p, key, value);
          _publish(saved);
          return saved;
        } on Object {
          final AppearanceSettings? confirmed = await _confirmAfterFailure(p);
          if (confirmed != null) _publish(confirmed);
          rethrow;
        }
      });

  Future<AppearanceSettings> _readFrom(SharedPreferences p) async {
    if (_needsReload[p] == true) {
      await p.reload();
      _needsReload[p] = false;
    }
    return AppearanceSettings(
      prefs: _injected,
      themeMode:
          AppearanceThemeMode.tryParse(p.getString(kThemeModeKey)) ??
          AppearanceThemeMode.light,
      palettePresetId: PalettePresets.byId(p.getString(kPalettePresetKey)).id,
      appIcon: AppIconVariant.tryParse(p.getString(kAppIconKey)),
    );
  }

  Future<AppearanceSettings> _writeStored(
    SharedPreferences p,
    String key,
    String value,
  ) async {
    if (_needsReload[p] == true) {
      await p.reload();
      _needsReload[p] = false;
    }
    try {
      if (!await p.setString(key, value)) {
        throw StateError('外观设置未写入');
      }
    } catch (_) {
      // 旧 Preferences API 先更新内存再写平台；失败必须恢复实际持久值。
      _needsReload[p] = true;
      try {
        await p.reload();
        _needsReload[p] = false;
      } on Object {
        // 保持未读；下一次读取/保存必须先重新加载，不沿用被污染的缓存。
      }
      rethrow;
    }
    return _readFrom(p);
  }

  Future<AppearanceSettings?> _confirmAfterFailure(SharedPreferences p) async {
    try {
      return await _readFrom(p);
    } on Object {
      return null;
    }
  }

  static void _publish(AppearanceSettings settings) {
    appearanceNotifier.value = settings;
  }
}
