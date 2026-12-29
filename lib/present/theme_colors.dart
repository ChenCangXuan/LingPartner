/// 下发给原生侧的主题色（契约 `07` §7.1.1 D1/D2）。
///
/// ## 为什么需要这个文件
///
/// 2026-11-03 实测发现：原生轻量层（`PartnerComposer.kt`）里写死了八个色值，
/// 与真实设计令牌**一个都对不上**——
///
/// | 原生写死 | 意图 | 真实令牌 |
/// |---|---|---|
/// | `0xFFFFFBF8` | surface | `0xFFFBF7EE`（暖米） |
/// | `0xFFF5EFEA` | bar | `0xFFF5EFE4` |
/// | `0xFF356B65` | seat | 蓝绿；令牌主色是 `0xFF537D96` |
///
/// 所以原生那一屏是**冷白现代风**，Flutter 那一屏是**暖米手账风**——同一个
/// 产品里两套观感，而任何门禁都发现不了（D1 只扫 Dart）。
///
/// ## 为什么不能"再抄一份正确常量"进 Kotlin
///
/// 设计令牌是 **OKLCH 派生**的：从种子色按固定 L/C 偏移算出整套
/// surface/text/tint，用户换调色板时全部数值都会变。抄常量只是把
/// "现在对、换配色后错"推迟到下一次。
///
/// 正确形态是：Dart 算 → 随快照下发 → Kotlin 只应用。
/// 这与 §7.2「Kotlin 是应用者不是推导者」是同一条纪律。
///
/// ## 2026-11-22 修：断链（UI-W1 §4.1）
///
/// 修前本类把令牌**写死 `PartnerTokenColors.v1Light`**：用户在设置页切调色板
/// 或切深色，Flutter 那一屏立刻变，原生轻量层却永远是 v1 亮色——「切了主题
/// 只有一半生效」。根因不是没下发，而是**下发的源不是当前生效主题**。
///
/// 现在 [currentTokens] 复刻 `app.dart` 解析 `MaterialApp` 主题的同一口径：
/// `appearanceNotifier` 的 `palettePresetId` → `PalettePresets.byId` →
/// 按 `themeMode`（`system` 时读平台亮度）取 light/dark 槽位表 →
/// `PartnerTokenColors.fromSlotMap`。两条链路因此同源，换肤零色差。
///
/// **还有一条同样重要的纪律**：光改取值还不够，得让原生**知道该重推**。
/// 见 `presence_coordinator.dart` 里对 `appearanceNotifier` 的监听——主题一变
/// 立刻 `refresh()`，不等下一个 2 秒轮询。
library;

import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';

import '../core/config/appearance_settings.dart';
import '../core/theme/palette/palette_presets.dart';
import '../core/theme/palette/palette_slots.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/speak_card_tokens.dart';

/// 一组语义色。值是 `#AARRGGBB` 字符串（Kotlin `Color.parseColor` 可直接吃）。
abstract final class PresentThemeColors {
  /// 当前生效的令牌（与 `MaterialApp` 用的是同一份）。
  ///
  /// 深色判定必须与 `app.dart` 完全一致，否则会出现「Flutter 深、原生浅」的
  /// 半屏割裂：`light`/`dark` 是用户显式选择，`system` 跟随平台亮度。
  static PartnerTokenColors currentTokens() {
    final AppearanceSettings settings = appearanceNotifier.value;
    return tokensFor(settings);
  }

  /// 指定外观设置对应的令牌（供测试注入，运行期用 [currentTokens]）。
  static PartnerTokenColors tokensFor(AppearanceSettings settings) {
    final PalettePreset preset = PalettePresets.byId(settings.palettePresetId);
    final bool dark = isDarkFor(settings);
    return PartnerTokenColors.fromSlotMap(
      dark ? preset.dark : preset.light,
      presetId: preset.id,
    );
  }

  /// 当前是否深色（口径同 `MaterialApp.themeMode`）。
  static bool isDarkNow() => isDarkFor(appearanceNotifier.value);

  /// 指定外观设置下是否深色。
  ///
  /// `system` 分支读 [PlatformDispatcher.instance] 的 `platformBrightness`——
  /// 这正是 `MaterialApp` 解析 `ThemeMode.system` 时用的同一来源，且**不需要
  /// `WidgetsBinding` 已初始化**（纯 Dart 单测里没有 binding，走
  /// `WidgetsBinding.instance` 会直接抛 `Binding has not yet been initialized`）。
  static bool isDarkFor(AppearanceSettings settings) {
    switch (settings.themeMode) {
      case AppearanceThemeMode.light:
        return false;
      case AppearanceThemeMode.dark:
        return true;
      case AppearanceThemeMode.system:
        return PlatformDispatcher.instance.platformBrightness ==
            Brightness.dark;
    }
  }

  /// 按当前生效主题取一整套。
  static Map<String, String> fromCurrent() => fromTokens(currentTokens());

  /// 由一组令牌产出下发键值表。
  ///
  /// ## 键名是**协议**，不是本地命名
  ///
  /// 每个键都在 Kotlin 侧有唯一读取处（`PartnerComposer.applyTheme` 的
  /// `pick(...)`、`PartnerComposerWindow` 的窗口底色、`PresentBridge`
  /// 的磨砂层），改名等于让原生静默回落默认色。**只许追加，不许改既有键**。
  ///
  /// 前 8 个键是既有协议（原生已读）；后 10 个是 2026-11-22 新增的
  /// 「对话气泡 / 输入胶囊 / 磨砂浮窗 / 筛选胶囊」槽位（蓝图 §1.1）。
  static Map<String, String> fromTokens(PartnerTokenColors t) {
    return <String, String>{
      // 页面底色（气泡之间的背景）。
      for (final slot in SpeakCardTheme.palette(t).entries)
        slot.key: _hex(slot.value),
      'surface': _hex(t.surfaceCard),
      // 悬浮卡不另立亮暗色板。随全局主题快照下发与应用页相同的语义色槽。
      'dividerSubtle': _hex(t.dividerSubtle),
      'borderHairline': _hex(t.borderHairline),
      'surfaceRaised': _hex(t.surfaceRaised),
      // 底部输入区底色（略深一档，让输入区与消息区分开）。
      'bar': _hex(t.surfaceSunken),
      // 席位圆底色（与完整对话页席位圆底同源：`surfaceCard`，不再衬底主色红圈）。
      'seat': _hex(t.surfaceCard),
      // 主文字。
      'textPrimary': _hex(t.textPrimary),
      // 次要文字（hint、加载行）。
      'textSecondary': _hex(t.textSecondary),
      // 伙伴气泡（比背景略深）。
      'partnerBubble': _hex(t.surfaceRaised),
      // 用户气泡（主色浅调 10%，一眼区分发言方）。
      'userBubble': _hex(t.primaryTint2),
      // 用户气泡里的文字（浅底上要够深）。
      'userText': _hex(t.textPrimary),
      // ---- 2026-11-22 UI-W1 新增十槽位 ----
      // 对话气泡成对底色（蓝图 §1.1）：伙伴/用户各一，替代「用 surfaceRaised
      // 与 primaryTint2 凑」的旧口径。
      'bubblePartnerBg': _hex(t.bubblePartnerBg),
      'bubbleUserBg': _hex(t.bubbleUserBg),
      // 气泡文字主色（落在上面两种气泡底上都实测达标，是逐个配对校出来的）。
      'bubbleTextPrimary': _hex(t.bubbleTextPrimary),
      // 输入胶囊底色（比页面底再提一档，让胶囊浮起来）。
      'composerSurface': _hex(t.composerSurface),
      // 原生磨砂浮层：半透明底、降级不透明底、0.5dp 描边。
      'glassOverlayBg': _hex(t.glassOverlayBg),
      'glassOverlayFallbackBg': _hex(t.glassOverlayFallbackBg),
      'glassOverlayBorder': _hex(t.glassOverlayBorder),
      // 筛选胶囊：常态底、选中底、选中前景。
      'pillFilterBg': _hex(t.pillFilterBg),
      'pillFilterSelectedBg': _hex(t.pillFilterSelectedBg),
      'pillFilterSelectedFg': _hex(t.pillFilterSelectedFg),
      // ---- 2026-11-22 UI-W2 新增四槽位（蓝图 §4.1）----
      // 整页底色（与 surface 区分：surface 是气泡之间的底，surfaceBase 是页底；
      // 原生磨砂层取它才与 Flutter 那一屏同色）。
      'surfaceBase': _hex(t.surfaceBase),
      // 强调色与落在强调实底上的前景（发送钮点亮、空态图标）。
      'accentPrimary': _hex(t.primary),
      // 由**入参**令牌判断深浅，不用全局 isDarkNow()：注入非当前主题的
      // 令牌时（tokensFor(settings) 路径）全局值会与这套色错配。
      'accentOnPrimary': t.surfaceBase.computeLuminance() < 0.5
          ? '#FF1A2630'
          : '#FFFFFFFF',
      // 三级文本（空态图标、禁用态提示）。
      'textTertiary': _hex(t.textTertiary),
    };
  }

  /// `Color` → `#AARRGGBB`。
  ///
  /// **必须带 alpha**：Kotlin 侧用 `Color.parseColor`，不带 alpha 的 `#RRGGBB`
  /// 会被当成不透明——而用户气泡是带透明度的浅调，丢 alpha 会让它变成实心块。
  /// 磨砂层的 `0xCC`/`0xED` 透明度同样靠这一条活着。
  static String _hex(Color color) {
    final int argb = color.toARGB32();
    return '#${argb.toRadixString(16).padLeft(8, '0').toUpperCase()}';
  }
}
