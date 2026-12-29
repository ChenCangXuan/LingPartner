import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';

import 'app_spacing.dart';
import 'calendar_tokens.dart';
import 'semantic_colors.dart';
import 'partner_theme.dart';
import 'partner_token_colors.dart';
import 'palette/palette_slots.dart';
import 'partner_typography.dart';
import 'smooth_corner.dart';

/// Partner 3.0 ThemeData 工厂方法。
///
/// 提供 light() / dark() 两个完整主题，基于 ColorScheme.fromSeed 再 override。
class PartnerThemeData {
  PartnerThemeData._();

  static ThemeData? _lightCache;
  static ThemeData? _darkCache;
  static String? _lightCacheKey;
  static String? _darkCacheKey;

  /// 浅色主题。
  ///
  /// [tokens] 为 null 时用 v1 印章青蓝（零视觉变化的存量行为）。
  /// 传入预设 token 后，ColorScheme 的主色/容器色也一并跟随——否则换肤只改
  /// ThemeExtension，ColorScheme 仍出旧主色，界面会花。
  static ThemeData light({PartnerTokenColors? tokens, PaletteShape? shape}) {
    final effective = tokens ?? PartnerTokenColors.light;
    final effectiveShape = shape ?? PaletteShape.standard;
    final key = _tokenCacheKey(effective) + _shapeCacheKey(effectiveShape);
    if (_lightCache != null && _lightCacheKey == key) return _lightCache!;
    _lightCache = _buildLightTheme(effective, effectiveShape);
    _lightCacheKey = key;
    return _lightCache!;
  }

  /// 暗色主题。语义同 [light]。
  static ThemeData dark({PartnerTokenColors? tokens, PaletteShape? shape}) {
    final effective = tokens ?? PartnerTokenColors.dark;
    final effectiveShape = shape ?? PaletteShape.standard;
    final key = _tokenCacheKey(effective) + _shapeCacheKey(effectiveShape);
    if (_darkCache != null && _darkCacheKey == key) return _darkCache!;
    _darkCache = _buildDarkTheme(effective, effectiveShape);
    _darkCacheKey = key;
    return _darkCache!;
  }

  /// 缓存键：**全量指纹**。
  ///
  /// 不能只取几个代表色：覆盖面板允许改任意 overridable 槽位，若键没覆盖到
  /// 被改的槽位，就会命中旧缓存并原样返回—表现为「改了颜色但界面不动」，
  /// 正是换肤失效的成因。`PartnerTokenColors` 没有 `==`/`hashCode`，
  /// 故按槽位表逐项拼键（`toSlotMap` 是字段与 key 的唯一定义处）。
  static String _tokenCacheKey(PartnerTokenColors t) => t
      .toSlotMap()
      .entries
      .map((e) => '${e.key}:${e.value.toARGB32()}')
      .join('|');

  /// 形状键同样覆盖 `PaletteShape` 全字段——少一个字段就会在只改该字段时
  /// 复用旧 ThemeData（`nestingStep`/`listItemGap` 是后加的，最容易漏；
  /// v3 新增的七档圆角阶梯同理）。
  static String _shapeCacheKey(PaletteShape s) =>
      '${s.card}-${s.overlay}-${s.chip}-${s.nestingStep}-'
      '${s.pageTransition.inMilliseconds}-${s.listItem.inMilliseconds}-'
      '${s.listItemGap.inMilliseconds}-'
      '${s.radiusXs}-${s.radiusSm}-${s.radiusMd}-${s.radiusLg}-'
      '${s.radiusXl}-${s.radius2xl}-${s.radius3xl}';

  static ThemeData _buildLightTheme(
    PartnerTokenColors tokens,
    PaletteShape shape,
  ) {
    final colorScheme =
        ColorScheme.fromSeed(
          seedColor: tokens.primary,
          brightness: Brightness.light,
        ).copyWith(
          primary: tokens.primary,
          onPrimary: Colors.white,
          // 表面 / 文字 / 描边：全部走 token，预设能改到画布本身。
          // 改造前这里直连 `PartnerColors.*` 常量，换预设只换按钮主色，
          // 页面底/卡片底/分隔线/正文纹丝不动——换肤看起来「毫无效果」。
          primaryContainer: tokens.primaryTint2,
          onPrimaryContainer: tokens.primary900,
          // 状态色（success/error）已进调色板（2026-12-06）：取值由预设决定，
          // 主题装配不再按亮度二选一，也不再直引旧代 `PartnerColors.*` 常量
          // （那是换肤时「颜色改了但界面不动」的另一条通道）。一律经
          // `SemanticColors.*For(tokens)` 派生，取值收敛在主题层一处。
          //
          // secondary 家族改用调色板的 `accent`：accent 随预设走（v3 = 赤陶），
          // 是唯一一个「属于预设观感」的强调槽位。info 语义另有 infoOf 承载。
          //
          // secondary 家族改用调色板的 `accent`：accent 随预设走（v3 = 赤陶），
          // 是唯一一个「属于预设观感」的强调槽位。info 语义另有 infoOf 承载。
          secondary: tokens.accent,
          onSecondary: Colors.white,
          secondaryContainer: tokens.accent.withValues(alpha: 0.15),
          onSecondaryContainer: tokens.primary900,
          tertiary: SemanticColors.successFor(tokens),
          onTertiary: SemanticColors.onSuccessFor(tokens),
          error: SemanticColors.errorFor(tokens),
          onError: SemanticColors.onErrorFor(tokens),
          errorContainer: tokens.statusErrorTint,
          onErrorContainer: SemanticColors.errorFor(tokens),
          surface: tokens.surfaceCard,
          onSurface: tokens.textPrimary,
          surfaceContainerLowest: tokens.surfaceLowest,
          surfaceContainerLow: tokens.surfaceSunken,
          surfaceContainer: tokens.fieldFill,
          surfaceContainerHigh: tokens.surfaceRaised,
          surfaceContainerHighest: tokens.surfaceHighest,
          onSurfaceVariant: tokens.textSecondary,
          outline: tokens.dividerLine,
          outlineVariant: tokens.dividerSubtle,
          inverseSurface: tokens.inverseSurface,
          onInverseSurface: tokens.onInverseSurface,
          inversePrimary: tokens.primary900,
          shadow: Colors.black,
          scrim: Colors.black,
        );

    return _buildTheme(colorScheme, Brightness.light, tokens, shape: shape);
  }

  static ThemeData _buildDarkTheme(
    PartnerTokenColors tokens,
    PaletteShape shape,
  ) {
    final colorScheme =
        ColorScheme.fromSeed(
          seedColor: tokens.primary,
          brightness: Brightness.dark,
        ).copyWith(
          primary: tokens.primary,
          onPrimary: const Color(0xFF1A2630),
          // 表面 / 文字 / 描边走 token（同浅色说明）。
          primaryContainer: tokens.surfaceHighest,
          onPrimaryContainer: tokens.primary900,
          // 状态色同浅色说明：走 `SemanticColors.*For(tokens)`，不直引旧代常量；
          // secondary 家族走随预设变化的 accent。
          secondary: tokens.accent,
          onSecondary: const Color(0xFF1A2630),
          secondaryContainer: tokens.accent.withValues(alpha: 0.15),
          onSecondaryContainer: tokens.primary900,
          tertiary: SemanticColors.successFor(tokens),
          onTertiary: SemanticColors.onSuccessFor(tokens),
          error: SemanticColors.errorFor(tokens),
          onError: SemanticColors.onErrorFor(tokens),
          errorContainer: tokens.statusErrorTint,
          onErrorContainer: SemanticColors.errorFor(tokens),
          surface: tokens.surfaceCard,
          onSurface: tokens.textPrimary,
          surfaceContainerLowest: tokens.surfaceLowest,
          surfaceContainerLow: tokens.surfaceSunken,
          surfaceContainer: tokens.fieldFill,
          surfaceContainerHigh: tokens.surfaceRaised,
          surfaceContainerHighest: tokens.surfaceHighest,
          onSurfaceVariant: tokens.textSecondary,
          outline: tokens.dividerLine,
          outlineVariant: tokens.dividerSubtle,
          inverseSurface: tokens.inverseSurface,
          onInverseSurface: tokens.onInverseSurface,
          inversePrimary: tokens.primary900,
          shadow: Colors.black,
          scrim: Colors.black,
        );

    return _buildTheme(colorScheme, Brightness.dark, tokens, shape: shape);
  }

  // ============================================================
  // 通用构建
  // ============================================================

  static ThemeData _buildTheme(
    ColorScheme colorScheme,
    Brightness brightness,
    PartnerTokenColors tokens, {
    PaletteShape shape = PaletteShape.standard,
  }) {
    final isDark = brightness == Brightness.dark;

    return ThemeData(
      disabledColor: tokens.disabledWarmFg,
      useMaterial3: true,
      brightness: brightness,
      colorScheme: colorScheme,
      fontFamily: PartnerTypography.fontFamilySans,
      fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
      extensions: <ThemeExtension<dynamic>>[
        tokens,
        shape,
        isDark
            ? CalendarTokens.dark(tokens: tokens)
            : CalendarTokens.light(tokens: tokens),
      ],
      textTheme: isDark
          ? PartnerTypography.buildDarkTextTheme(tokens)
          : PartnerTypography.buildLightTextTheme(tokens),
      // 页面底必须与卡片底分开：此前从未设置，Flutter 默认取
      // colorScheme.surface（= surfaceCard），导致页面底与卡片底完全同色，
      // 「卡片浮不起来」的根因就在这里。
      scaffoldBackgroundColor: tokens.surfaceBase,

      // 页面底色与路由转场必须同色：转场那一层不属于任何页面，取错令牌会在
      // 每次切页时先闪一层别的颜色再落回页面底（v2 下表现为先纯白、后奶白）。
      // 默认 Android 转场是 PredictiveBackPageTransitionsBuilder()，未传
      // fallbackColor 时回落 FadeForwards(backgroundColor: null) → 铺
      // ColorScheme.surface（= surfaceCard = #FFFFFF）约 450ms。见契约 08 §8.11。
      pageTransitionsTheme: PageTransitionsTheme(
        builders: <TargetPlatform, PageTransitionsBuilder>{
          TargetPlatform.android: PredictiveBackPageTransitionsBuilder(
            fallbackColor: tokens.surfaceBase,
          ),
          TargetPlatform.windows: ZoomPageTransitionsBuilder(
            backgroundColor: tokens.surfaceBase,
          ),
          TargetPlatform.linux: ZoomPageTransitionsBuilder(
            backgroundColor: tokens.surfaceBase,
          ),
          TargetPlatform.fuchsia: ZoomPageTransitionsBuilder(
            backgroundColor: tokens.surfaceBase,
          ),
          TargetPlatform.iOS: const CupertinoPageTransitionsBuilder(),
          TargetPlatform.macOS: const CupertinoPageTransitionsBuilder(),
        },
      ),

      // --- AppBar ---
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        // 44：参照体系顶栏高度。此前全仓未设，默认 kToolbarHeight=56。
        toolbarHeight: 44,
        // 顶栏与页面底同色（契约 08 §8.11，2026-11-22 裁定）：仍走内建
        // `AppBar` 的页面（笔记编辑页等）因此与统一顶栏观感一致，不另开一档。
        backgroundColor: tokens.surfaceBase,
        foregroundColor: colorScheme.onSurface,
        surfaceTintColor: Colors.transparent,
        // 不再画底边线：整屏同色，硬横线已废除。
        // Flutter 3.41 M3 AppBar 默认 actionsPadding = EdgeInsets.zero，
        // 导致直接 AppBar(actions: [...]) 的页面最右侧按钮贴边。
        // 统一为 8px 边距（与 AppBarActionsLayout 防贴边 padding 一致）。
        actionsPadding: const EdgeInsetsDirectional.only(end: 8.0),
      ),

      // --- Card ---
      cardTheme: CardThemeData(
        elevation: 0,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.card),
          // 唯一描边档（方案 §2.1）：此前是 outlineVariant@0.5，与组件层的
          // borderSubtle(0.08) 不一致，两套描边并存。
          side: BorderSide(color: tokens.dividerLine, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        color: colorScheme.surface,
      ),

      // --- FloatingActionButton ---
      // 56x56 平面大圆石造型（fabPebble = 23dp，0.410 边长超椭圆比例），与底栏 36x36 小圆石上下呼应且零阴影。
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: colorScheme.primary,
        foregroundColor: colorScheme.onPrimary,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.fabPebble),
        ),
        elevation: 0,
        focusElevation: 0,
        hoverElevation: 0,
        highlightElevation: 0,
        disabledElevation: 0,
        sizeConstraints: const BoxConstraints.tightFor(
          width: PartnerTheme.fabSize,
          height: PartnerTheme.fabSize,
        ),
      ),

      // --- BottomNavigationBar ---
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        type: BottomNavigationBarType.fixed,
        backgroundColor: colorScheme.surfaceContainerLowest,
        selectedItemColor: tokens.primaryText,
        unselectedItemColor: colorScheme.onSurfaceVariant,
        elevation: 0,
      ),

      // --- NavigationBar (M3) ---
      navigationBarTheme: NavigationBarThemeData(
        height: PartnerTheme.bottomNavHeight,
        backgroundColor: colorScheme.surfaceContainerLowest,
        indicatorColor: colorScheme.primaryContainer,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        elevation: 0,
      ),

      // --- NavigationRail ---
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: colorScheme.surfaceContainerLowest,
        indicatorColor: colorScheme.primaryContainer,
        elevation: 0,
      ),

      // --- Input ---
      inputDecorationTheme: InputDecorationTheme(
        // 无填充：参照体系的输入框是「面底 + 描边」，填充色会让它与卡片底
        // 糊在一起。app_input 的双层外壳自己负责底色。
        filled: false,
        border: SmoothOutlineInputBorder(
          borderRadius: BorderRadius.circular(shape.input),
          borderSide: BorderSide(color: tokens.dividerLine),
        ),
        enabledBorder: SmoothOutlineInputBorder(
          borderRadius: BorderRadius.circular(shape.input),
          borderSide: BorderSide(color: tokens.dividerLine),
        ),
        // focus 只加深描边、不变色不加粗（设计文档 §2.6）：
        // 参照体系里输入框聚焦不出现主题色边框与光晕，只有 0.10→0.15。
        focusedBorder: SmoothOutlineInputBorder(
          borderRadius: BorderRadius.circular(shape.input),
          borderSide: BorderSide(color: tokens.borderStrong),
        ),
        errorBorder: SmoothOutlineInputBorder(
          borderRadius: BorderRadius.circular(shape.input),
          borderSide: BorderSide(color: colorScheme.error),
        ),
        focusedErrorBorder: SmoothOutlineInputBorder(
          borderRadius: BorderRadius.circular(shape.input),
          borderSide: BorderSide(color: colorScheme.error, width: 2),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        // 提示文字令牌：无此定义时回落 bodyLarge(16) 过大；
        // 按字阶降两档至 bodySmall(13)，全局输入框（智能录入/墨理对话等）统一生效。
        hintStyle: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          height: 1.3,
          color: isDark
              ? colorScheme.onSurfaceVariant.withValues(alpha: .6)
              : tokens.textTertiary,
        ),
      ),

      // --- FilledButton ---
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          shape: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(shape.pill),
          ),
          minimumSize: const Size(36, 36),
          tapTargetSize: MaterialTapTargetSize.padded,
          textStyle: const TextStyle(
            fontFamily: PartnerTypography.fontFamilySans,
            fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
            fontSize: PartnerTypography.uiBase,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),

      // --- OutlinedButton ---
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          shape: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(shape.pill),
          ),
          minimumSize: const Size(36, 36),
          tapTargetSize: MaterialTapTargetSize.padded,
          side: BorderSide(color: colorScheme.outline),
          disabledForegroundColor: colorScheme.onSurface.withValues(
            alpha: 0.38,
          ),
          textStyle: const TextStyle(
            fontFamily: PartnerTypography.fontFamilySans,
            fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
            fontSize: PartnerTypography.uiBase,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),

      // --- TextButton ---
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          shape: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(shape.pill),
          ),
          minimumSize: const Size(36, 36),
          tapTargetSize: MaterialTapTargetSize.padded,
          textStyle: const TextStyle(
            fontFamily: PartnerTypography.fontFamilySans,
            fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
            fontSize: PartnerTypography.uiBase,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),

      // --- IconButton ---
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: colorScheme.onSurfaceVariant,
          backgroundColor: Colors.transparent,
          hoverColor: colorScheme.primary.withValues(alpha: 0.05),
          focusColor: colorScheme.primary.withValues(alpha: 0.08),
          highlightColor: colorScheme.primary.withValues(alpha: 0.10),
          disabledForegroundColor: colorScheme.onSurface.withValues(
            alpha: 0.38,
          ),
          minimumSize: const Size(32, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: EdgeInsets.zero,
          shape: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(shape.pill),
          ),
        ),
      ),

      // --- Divider ---
      dividerTheme: DividerThemeData(
        color: tokens.dividerLine,
        // 厚度走全站分隔线令牌：裸写 0.5 会让主题层成为漏网的硬编码源。
        thickness: AppSpacing.dividerWidth,
      ),

      // --- Dialog ---
      dialogTheme: DialogThemeData(
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.overlay),
        ),
        backgroundColor: colorScheme.surface,
      ),

      // --- Chip ---
      chipTheme: ChipThemeData(
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.radiusSm),
        ),
        // 选中态不铺主色淡染（方案 §2.6）：ChoiceChip 成组出现，选一个就
        // 亮一块粉底，整行变成彩色。改用中性 hover 底表达选中，彩色留给
        // 状态点/图标/主按钮。
        selectedColor: tokens.surfaceHover,
        backgroundColor: tokens.surfaceSunken,
        side: BorderSide(color: tokens.dividerLine),
      ),

      // --- Checkbox ---
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colorScheme.primary;
          }
          return Colors.transparent;
        }),
        checkColor: WidgetStateProperty.all(colorScheme.onPrimary),
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.radiusXs),
        ),
      ),

      // --- Radio ---
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colorScheme.primary;
          }
          return colorScheme.onSurfaceVariant;
        }),
      ),

      // --- Slider ---
      sliderTheme: SliderThemeData(
        activeTrackColor: colorScheme.primary,
        thumbColor: colorScheme.primary,
        inactiveTrackColor: tokens.dividerLine,
        overlayColor: colorScheme.primary.withValues(alpha: 0.12),
        trackHeight: 4,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
      ),

      // --- ProgressIndicator ---
      progressIndicatorTheme: ProgressIndicatorThemeData(
        linearTrackColor: tokens.surfaceSunken,
        circularTrackColor: tokens.surfaceSunken,
        color: colorScheme.primary,
      ),

      // --- SnackBar ---
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.radius2xl),
        ),
        backgroundColor: colorScheme.inverseSurface,
        // toast 文案是中文。声明 mono 会让中文 fallback 到系统字体
        // （等宽代码体不含汉字字形），与同屏其它文字割裂。
        contentTextStyle: TextStyle(
          color: colorScheme.onInverseSurface,
          fontFamily: PartnerTypography.fontFamilySans,
          fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
          fontSize: PartnerTypography.bodySmall,
          fontWeight: FontWeight.w400,
        ),
      ),

      // --- Tooltip ---
      tooltipTheme: TooltipThemeData(
        decoration: smoothDecoration(
          color: colorScheme.inverseSurface,
          radius: shape.radiusSm,
        ),
        textStyle: TextStyle(
          fontFamily: PartnerTypography.fontFamilySans,
          fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
          fontSize: PartnerTypography.bodySmall,
          color: colorScheme.onInverseSurface,
        ),
      ),

      // --- BottomSheet ---
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: colorScheme.surface,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(shape.overlay),
          ),
        ),
        showDragHandle: true,
      ),

      // --- TabBar ---
      tabBarTheme: TabBarThemeData(
        indicatorColor: colorScheme.primary,
        labelColor: tokens.primaryText,
        unselectedLabelColor: colorScheme.onSurfaceVariant,
        indicatorSize: TabBarIndicatorSize.label,
        labelStyle: PartnerTypography.tabLabelSelected.copyWith(
          color: tokens.primaryText,
        ),
        unselectedLabelStyle: PartnerTypography.tabLabelUnselected.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
      ),

      // --- PopupMenu ---
      popupMenuTheme: PopupMenuThemeData(
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.radius2xl),
        ),
        color: tokens.surfaceCard,
        // 参照体系浮卡用 shadowMd 量级；Material 的 elevation 走的是另一套
        // 阴影，两者叠加会过重，故 elevation 归零、由组件层 AppElevation 承担。
        elevation: 0,
      ),

      // --- SegmentedButton ---
      //
      // 选中态必须显式给色，否则落 Material3 默认的
      // `colorScheme.secondaryContainer`——那是「绕过项目风格」的通道之一
      // （图一「定时」选中段的旧代青蓝块就出自这里）。
      // 口径与 `AppSegmentedControl` 一致：选中 = surfaceCard 底 +
      // dividerLine 描边；未选中透明（露出 surfaceSunken 轨道）。
      //
      // 不能用 `SegmentedButton.styleFrom`：它只接受静态 Color，无法按
      // 选中态分流，选中/未选中会拿到同一个值。故直接构造 ButtonStyle。
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          shape: WidgetStatePropertyAll(
            SmoothRectangleBorder(
              // 分段控件与列表行同档（8），此前是 radiusSm(4) 与组件层不一致。
              borderRadius: BorderRadius.circular(shape.radiusLg),
            ),
          ),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return tokens.surfaceCard;
            }
            return Colors.transparent;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return tokens.textPrimary;
            }
            return tokens.textSecondary;
          }),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return BorderSide(color: tokens.dividerLine);
            }
            return BorderSide(color: tokens.dividerSubtle);
          }),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return tokens.iconPressedBg;
            }
            if (states.contains(WidgetState.hovered)) {
              return tokens.iconHoverBg;
            }
            return Colors.transparent;
          }),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(
              fontFamily: PartnerTypography.fontFamilySans,
              fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
              fontSize: PartnerTypography.uiBase,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ),

      // --- Switch ---
      //
      // 此前未配置，Switch 会落 Material3 默认：选中轨道取
      // `colorScheme.secondary`、未选中取 `surfaceContainerHighest`，
      // 与项目的「彩色只用于状态点/图标/主按钮」口径不一致。
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colorScheme.onPrimary;
          }
          return tokens.textTertiary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colorScheme.primary;
          }
          return tokens.surfaceSunken;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          return tokens.dividerLine;
        }),
        materialTapTargetSize: MaterialTapTargetSize.padded,
      ),

      // --- MenuAnchor / DropdownMenu 浮层 ---
      //
      // 此前未配置：MenuAnchor 的菜单面落 Material3 默认（elevation 3 +
      // surfaceTint 混色），与本项目「零阴影 + 描边承载边界」冲突。
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(tokens.surfaceCard),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(0),
          shape: WidgetStatePropertyAll(
            SmoothRectangleBorder(
              borderRadius: BorderRadius.circular(shape.radius2xl),
              side: BorderSide(color: tokens.dividerLine),
            ),
          ),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(vertical: AppSpacing.xs),
          ),
        ),
      ),

      // --- SearchBar / SearchAnchor ---
      //
      // 此前未配置：SearchBar 默认填充 `surfaceContainerHighest` + 28 圆角，
      // 在项目的白底卡片上会变成一块灰胶囊。按项目输入框口径统一：
      // fieldFill 底 + dividerLine 描边 + input 圆角。
      searchBarTheme: SearchBarThemeData(
        backgroundColor: WidgetStatePropertyAll(tokens.fieldFill),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(0),
        shadowColor: const WidgetStatePropertyAll(Colors.transparent),
        side: WidgetStatePropertyAll(BorderSide(color: tokens.dividerLine)),
        shape: WidgetStatePropertyAll(
          SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(shape.input),
          ),
        ),
        textStyle: WidgetStatePropertyAll(
          TextStyle(
            fontFamily: PartnerTypography.fontFamilySans,
            fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
            fontSize: PartnerTypography.uiBase,
            color: tokens.textPrimary,
          ),
        ),
        hintStyle: WidgetStatePropertyAll(
          TextStyle(
            fontFamily: PartnerTypography.fontFamilySans,
            fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
            fontSize: PartnerTypography.uiBase,
            color: tokens.textTertiary,
          ),
        ),
      ),

      // --- ListTile ---
      expansionTileTheme: ExpansionTileThemeData(
        backgroundColor: Colors.transparent,
        collapsedBackgroundColor: Colors.transparent,
        textColor: tokens.textPrimary,
        collapsedTextColor: tokens.textPrimary,
        iconColor: tokens.textSecondary,
        collapsedIconColor: tokens.textSecondary,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.listItemRadius),
        ),
        collapsedShape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.listItemRadius),
        ),
        tilePadding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        childrenPadding: const EdgeInsets.only(bottom: AppSpacing.sm),
      ),
      scrollbarTheme: ScrollbarThemeData(
        radius: Radius.circular(shape.radiusMd),
        thickness: WidgetStateProperty.resolveWith(
          (states) =>
              states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.dragged)
              ? AppSpacing.sm
              : AppSpacing.xs,
        ),
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => tokens.textSecondary.withValues(
            alpha: states.contains(WidgetState.dragged)
                ? .60
                : states.contains(WidgetState.hovered)
                ? .45
                : .24,
          ),
        ),
      ),
      listTileTheme: ListTileThemeData(
        horizontalTitleGap: AppSpacing.md,
        minVerticalPadding: AppSpacing.sm,
        iconColor: tokens.textSecondary,
        textColor: tokens.textPrimary,
        selectedColor: tokens.primaryText,
        selectedTileColor: tokens.primaryTint2,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.listItemRadius),
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      ),

      // --- DatePicker ---
      datePickerTheme: DatePickerThemeData(
        backgroundColor: tokens.surfaceCard,
        // 去掉整块主色头（与「彩色只用于状态点/图标/主按钮」冲突）。
        headerBackgroundColor: tokens.surfaceCard,
        headerForegroundColor: tokens.textPrimary,
        dayOverlayColor: WidgetStateProperty.all(colorScheme.primaryContainer),
        todayBackgroundColor: WidgetStateProperty.all(
          colorScheme.primaryContainer,
        ),
        todayForegroundColor: WidgetStateProperty.all(tokens.primaryText),
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(shape.overlay),
        ),
      ),

      dropdownMenuTheme: DropdownMenuThemeData(
        inputDecorationTheme: InputDecorationTheme(
          border: SmoothOutlineInputBorder(
            borderRadius: BorderRadius.circular(shape.radiusLg),
            borderSide: BorderSide(color: tokens.dividerLine, width: 1.0),
          ),
        ),
      ),
    );
  }
}
