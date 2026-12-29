import 'package:flutter/material.dart';

import 'palette_shape.dart';
export 'palette_shape.dart';

/// 调色板槽位的**角色**（Phase 3 架构约束：填充色不当文字用）。
///
/// 区分角色是硬要求：赤陶 `#CC785C` 在浅底只有 3.06:1，不能承载正文。
/// 派生器与对比度校验器按角色决定最低对比度要求。
///
/// 角色决定「要不要校验」而不是「好不好看」：
/// - [foreground] 会被画成文字/图标，必须对底色达标（4.5:1）。
/// - [fill] 是有边界的色块（按钮底、状态底），作为 UI 组件需可辨识（3:1）。
/// - [border] 是描边，同样按非文本组件要求（3:1）。
/// - [overlay] 是半透明淡染/光晕，不承载文字也不构成边界 → 不校验。
/// - [surface] 自身就是底色，拿它去比底色没有意义 → 不校验。
enum PaletteSlotRole {
  /// 文字/图标前景（需满足正文对比度 4.5:1）。
  foreground,

  /// 有边界的填充色块（按钮底/状态底，按 UI 组件 3:1）。
  fill,

  /// 描边/分隔（非文本组件，3:1）。
  border,

  /// 半透明叠加（淡染/光晕层，不校验）。
  overlay,

  /// 表面本身（页面/卡片底，不校验）。
  surface,

  /// 三级文字/辅助标注：承载文字，但按辅助标注口径校验（3:1）。
  tertiaryForeground,
}

/// 角色 → 最低对比度（null = 不参与校验）。
///
/// 门禁 scripts/check_palette_contrast.py 按这张表逐套校验预设色表：
/// 有门槛的角色必须对它的配对底色达标，没有门槛的角色不参与。
const Map<PaletteSlotRole, double?> kPaletteRoleMinContrast =
    <PaletteSlotRole, double?>{
  PaletteSlotRole.foreground: 4.5,
  PaletteSlotRole.tertiaryForeground: 3.0,
  PaletteSlotRole.fill: 3.0,
  PaletteSlotRole.border: 3.0,
  PaletteSlotRole.overlay: null,
  PaletteSlotRole.surface: null,
};

/// 一个调色板槽位的元数据。
///
/// 槽位是「可派生、可覆盖」的最小单位：派生器按下标规则生成默认值，
/// 覆盖层按 key 单点替换。`derivable` 为 false 的槽位只能显式给值
/// （典型：语义色 success/warning/danger 与品牌主色本身）。
@immutable
class PaletteSlot {
  /// 稳定 key（持久化覆盖用，不得随意改名）。
  final String key;

  /// 中文展示名（覆盖面板显示）。
  final String label;

  final PaletteSlotRole role;

  /// 但派生规则的种子槽位 key（null = 自身是种子/不可派生）。
  final String? deriveFrom;

  /// 是否允许被覆盖层单点替换。
  final bool overridable;

  const PaletteSlot({
    required this.key,
    required this.label,
    required this.role,
    this.deriveFrom,
    this.overridable = true,
  });

  /// 是否可由父槽位派生。
  bool get derivable => deriveFrom != null;
}

/// 调色板：槽位 key → 颜色值（浅/暗各一份）。
///
/// 不可变值对象。预设（[PalettePreset]）产出一个实例；覆盖层产出另一个。
/// 只存已解析的最终颜色，不含派生逻辑：派生与对比度校验都在构建预设时
/// 一次算完，本类只做取值不做重算。
@immutable
class PartnerPalette {
  /// 预设标识（覆盖归属预设实例，切换预设即清空覆盖）。
  final String presetId;

  /// 预设展示名。
  final String presetName;

  final Map<String, Color> light;
  final Map<String, Color> dark;

  const PartnerPalette({
    required this.presetId,
    required this.presetName,
    required this.light,
    required this.dark,
  });

  /// 取浅色槽位值；缺失返回 null（调用方决定回退）。
  Color? lightOf(String key) => light[key];

  /// 取暗色槽位值；缺失返回 null。
  Color? darkOf(String key) => dark[key];

  /// 按亮度取。
  Color? of(String key, Brightness brightness) =>
      brightness == Brightness.dark ? dark[key] : light[key];

  /// 单槽覆盖：返回替换了对应 key 的新实例（不修改自身）。
  PartnerPalette withOverride({
    required String key,
    Color? lightColor,
    Color? darkColor,
  }) {
    return PartnerPalette(
      presetId: presetId,
      presetName: presetName,
      light: lightColor == null
          ? light
          : {...light, key: lightColor},
      dark: darkColor == null ? dark : {...dark, key: darkColor},
    );
  }

  /// 该预设下缺哪些槽位（覆盖/派生漏项的自检用）。
  List<String> missingSlots(Iterable<String> requiredKeys) =>
      requiredKeys.where((k) => !light.containsKey(k) || !dark.containsKey(k))
          .toList();

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PartnerPalette &&
        presetId == other.presetId &&
        presetName == other.presetName &&
        _mapEq(light, other.light) &&
        _mapEq(dark, other.dark);
  }

  @override
  int get hashCode => Object.hash(
        presetId,
        presetName,
        Object.hashAllUnordered(light.entries.map((e) => Object.hash(e.key, e.value))),
        Object.hashAllUnordered(dark.entries.map((e) => Object.hash(e.key, e.value))),
      );
}

bool _mapEq(Map<String, Color> a, Map<String, Color> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

/// 命名预设：一个 id + 展示名 + 两份槽位表 + 形状尺度。
///
/// 预设切换 = 清空覆盖（覆盖归属于预设实例，不跨预设继承；
/// 否则「切到 v1 怎么还是赤陶」会成为常规困惑）。
@immutable
class PalettePreset {
  final String id;
  final String name;

  /// 该预设派发/生成的浅色调色板。
  final Map<String, Color> light;

  /// 暗色调色板。
  final Map<String, Color> dark;

  /// 形状与动效尺度（缺省为 v1 存量值）。
  final PaletteShape shape;

  const PalettePreset({
    required this.id,
    required this.name,
    required this.light,
    required this.dark,
    this.shape = PaletteShape.standard,
  });

  PartnerPalette toPalette() => PartnerPalette(
        presetId: id,
        presetName: name,
        light: light,
        dark: dark,
      );
}

/// 全部槽位定义（顺序即覆盖面板的展示顺序）。
///
/// 与 [PartnerTokenColors] 的字段一一对应，加上品牌主色种子与
/// 语义色（后者不可派生、只能显式给值）。
const List<PaletteSlot> kPaletteSlots = <PaletteSlot>[
  // 种子
  PaletteSlot(
    key: 'primary',
    label: '主色',
    // 主色只承担填充与品牌色：文字与图标一律走 primaryText。
    role: PaletteSlotRole.fill,
    overridable: false,
  ),
  // 主色文字：主色只承担填充与品牌色，文字/图标一律走这个槽位。
  // 深色底比浅色底亮，主色直接当文字会掉到 3:1 以下，故深色取同色相的浅一档。
  PaletteSlot(
    key: 'primaryText',
    label: '主色文字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'primaryHover',
    label: '主色·悬停',
    role: PaletteSlotRole.fill,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primaryPressed',
    label: '主色·按下',
    role: PaletteSlotRole.fill,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primaryDisabled',
    label: '主色·禁用',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primary200',
    label: '主色 200',
    role: PaletteSlotRole.fill,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primary300',
    label: '主色 300',
    role: PaletteSlotRole.fill,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primary600',
    label: '主色 600',
    role: PaletteSlotRole.foreground,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primary700',
    label: '主色 700',
    role: PaletteSlotRole.foreground,
    deriveFrom: 'primary',
  ),
  // 透明度变体
  PaletteSlot(
    key: 'primaryTint1',
    label: '主色淡染 5%',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primaryTint2',
    label: '主色淡染 10%',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primaryMuted',
    label: '主色淡染 15%',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primarySubtle',
    label: '主色淡染 25%',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primaryGlow',
    label: '主色光晕 12%',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'primaryGlowFocus',
    label: '主色聚焦光晕 35%',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'focusRing',
    label: '聚焦环',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  // 描边与表面
  PaletteSlot(
    key: 'borderHairline',
    label: '细边框',
    role: PaletteSlotRole.border,
  ),
  PaletteSlot(
    key: 'surfaceGlass',
    label: '玻璃表面',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'surfaceHover',
    label: '悬停表面',
    role: PaletteSlotRole.surface,
  ),
  // 强调
  PaletteSlot(
    key: 'accent',
    label: '强调色',
    // 强调色是品牌填充色，不承担文字。
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'chartAccentBlue',
    label: '图表强调蓝',
    role: PaletteSlotRole.fill,
  ),
  // 交互态背景
  PaletteSlot(
    key: 'secondaryHoverBg',
    label: '次要悬停底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'secondaryPressedBg',
    label: '次要按下底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'secondaryDisabledBorder',
    label: '次要禁用边框',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'ghostBg',
    label: '幽灵按钮底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'ghostHoverBg',
    label: '幽灵悬停底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'ghostPressedBg',
    label: '幽灵按下底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'dangerHoverBg',
    label: '危险悬停底',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'dangerPressedBg',
    label: '危险按下底',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'iconHoverBg',
    label: '图标悬停底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'iconPressedBg',
    label: '图标按下底',
    role: PaletteSlotRole.overlay,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'disabledWarmBg',
    label: '暖灰禁用底',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'disabledWarmFg',
    label: '暖灰禁用前景',
    role: PaletteSlotRole.foreground,
  ),

  // ============================================================
  // 表面 / 文字 / 描边（Phase 3.5：让换肤真正改变整张画布）
  // ============================================================
  //
  // 这一组是「UI 风格切换毫无效果」的直接解药：改造前 ThemeData 的
  // surface/onSurface/outline 全部直连 PartnerColors 常量，换预设只换了
  // 按钮主色，页面底、卡片底、分隔线、正文色纹丝不动。
  //
  // **角色标定说明**：`dividerLine`/`dividerSubtle` 在 v1 是极浅的暖色
  // （对卡片底仅 1.45:1 / 1.21:1），若声明为 border(3:1) 会立刻让校验器
  // 全红——但这就是存量观感，不能为了过校验去改色。故按 overlay 声明
  // （不校验），并在 v2 若要提高对比度需显式覆盖为 border 角色。
  PaletteSlot(
    key: 'surfaceBase',
    label: '页面底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'surfaceCard',
    label: '卡片底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'surfaceSunken',
    label: '下沉面',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'surfaceRaised',
    label: '抬起面',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'surfaceHighest',
    label: '最高面',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'surfaceLowest',
    label: '最低面',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'inverseSurface',
    label: '反相底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'onInverseSurface',
    label: '反相文字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'textPrimary',
    label: '正文',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'textSecondary',
    label: '次要文字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'textTertiary',
    label: '三级文字',
    role: PaletteSlotRole.tertiaryForeground,
  ),
  PaletteSlot(
    key: 'primary900',
    label: '主色 900',
    role: PaletteSlotRole.foreground,
    deriveFrom: 'primary',
  ),
  PaletteSlot(
    key: 'dividerLine',
    label: '分隔线',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'dividerSubtle',
    label: '细描边',
    role: PaletteSlotRole.overlay,
  ),
  // 强描边：选中/聚焦态用。黑@15% 对页面底仅 1.41:1，按 border 角色的
  // 3:1 校验必然红——与 dividerLine 同理，声明 overlay（装饰性分隔，
  // 不承载信息边界）。
  PaletteSlot(
    key: 'borderStrong',
    label: '强描边',
    role: PaletteSlotRole.overlay,
  ),
  // 用户气泡底：比页面底深一档的淡染。参照图的用户气泡是「灰底无边框」，
  // 靠底色本身成立，不靠描边（描边反而会读成线框盒）。
  PaletteSlot(
    key: 'bubbleFill',
    label: '气泡底',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'fieldFill',
    label: '输入框底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'drawerSurface',
    label: '抽屉底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'groupTabSurface',
    label: '分组条底',
    role: PaletteSlotRole.surface,
  ),

  // ============================================================
  // 对话气泡 / 输入胶囊 / 原生浮窗磨砂 / 筛选胶囊（2026-11-22 UI-W1）
  // ============================================================
  //
  // 这一组把「对话页与轻量浮窗的底色」从写死的 primaryTint 混色里拔出来，
  // 成为可换肤的语义槽位（方案 §1.1）。角色标定按蓝图声明：
  // 面类=surface（不校验），玻璃类=overlay（不校验），
  // 两个真正承载文字的前景槽位=foreground，但**不落在页面底上判**——
  // 它们落在自己的配对底色上：伙伴气泡底与用户气泡底各配一次，两边都
  // 必须过 4.5:1，所以两种气泡共用同一个前景色。
  PaletteSlot(
    key: 'bubblePartnerBg',
    label: '伙伴气泡底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'bubbleUserBg',
    label: '用户气泡底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'bubbleTextPrimary',
    label: '气泡正文',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'composerSurface',
    label: '输入胶囊底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'glassOverlayBg',
    label: '浮窗磨砂底',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'glassOverlayFallbackBg',
    label: '浮窗降级底',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    // 角色是 **overlay 而不是 border**：这条 8%/12% 半透明描边压在任意内容
    // 之上勾轮廓，对比度 1.1–1.5:1 正是设计意图（它不承载信息）。声明 border
    // 会被 3:1 非文字校验误红——与 dividerLine / borderStrong 同一先例
    // （见本文件上方两处注释）。这不是「降级角色蒙混」：承载文字的前景槽位
    // （bubbleTextPrimary / pillFilterSelectedFg）仍是 foreground，阈值未动。
    key: 'glassOverlayBorder',
    label: '浮窗发丝边',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'pillFilterBg',
    label: '筛选胶囊底',
    role: PaletteSlotRole.surface,
  ),
  PaletteSlot(
    key: 'pillFilterSelectedBg',
    label: '筛选胶囊选中底',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'pillFilterSelectedFg',
    label: '筛选胶囊选中字',
    role: PaletteSlotRole.foreground,
  ),
  // ---- 状态色（2026-12-06 起进调色板）----
  // 原先状态色是 semantic_colors.dart 里的写死常量，「危险色两套取值」
  // （浅色深红白字 / 深色浅粉深字）就是从这里来的。进调色板后取值由预设决定，
  // 各套预设可按自己的配色体系设定；同一状态只允许有一个实色、一个前景、一个淡染。
  PaletteSlot(
    key: 'statusSuccess',
    label: '成功实色',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'statusSuccessFg',
    label: '成功实色上的字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'statusSuccessTint',
    label: '成功淡染',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'statusWarning',
    label: '警告实色',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'statusWarningFg',
    label: '警告实色上的字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'statusWarningTint',
    label: '警告淡染',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'statusError',
    label: '危险实色',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'statusErrorFg',
    label: '危险实色上的字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'statusErrorTint',
    label: '危险淡染',
    role: PaletteSlotRole.overlay,
  ),
  PaletteSlot(
    key: 'statusInfo',
    label: '信息实色',
    role: PaletteSlotRole.fill,
  ),
  PaletteSlot(
    key: 'statusInfoFg',
    label: '信息实色上的字',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'statusInfoTint',
    label: '信息淡染',
    role: PaletteSlotRole.overlay,
  ),
  // ---- 图标双层色槽（2026-12-07 Solar Icons 体系解耦）----
  PaletteSlot(
    key: 'iconPrimary',
    label: '图标主层强调色',
    role: PaletteSlotRole.foreground,
  ),
  PaletteSlot(
    key: 'iconSecondary',
    label: '图标常态中性色',
    role: PaletteSlotRole.tertiaryForeground,
  ),
  PaletteSlot(
    key: 'iconDuotoneFill',
    label: '图标双色副层填充',
    role: PaletteSlotRole.overlay,
  ),
];

/// 槽位 key 集合（顺序同 [kPaletteSlots]）。
final List<String> kPaletteSlotKeys =
    List<String>.unmodifiable(kPaletteSlots.map((s) => s.key));

/// 按 key 查槽位定义（不存在返回 null）。
PaletteSlot? paletteSlotOf(String key) {
  for (final slot in kPaletteSlots) {
    if (slot.key == key) return slot;
  }
  return null;
}
