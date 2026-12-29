/// 资料库卡片密度令牌（对标 [TaskCardTokens]）。
///
/// 用于 [FileLibraryGridItem] 的精致高信息密度结构化呈现。
class FileLibraryCardTokens {
  FileLibraryCardTokens._();

  // 卡片内边距（缩略图下方的信息区）
  static const double cardPaddingH = 8.0;
  static const double cardPaddingV = 6.0;

  // 缩略图原比例 clamp 范围（防极端比例破坏瀑布流，覆盖所有常用比例）
  // 0.60/2.00：放宽以容纳经 ImageProcessor trim 后的长图/横长图比例，
  // 配合 grid_item 的 ImageProcessor.process(trim:true) 使用。
  static const double thumbAspectMin = 0.60;  // 5:3 竖长图下限
  static const double thumbAspectMax = 2.00;  // 2:1 横长图上限
  static const double thumbAspectFallback = 0.75; // 未知比例降级 3:4

  // 标题
  static const double titleFontSize = 13.0;
  static const double titleLineHeight = 1.25;
  static const int titleMaxLines = 2;
  static const double titlePillGap = 4.0;

  // Pill（复用 task_card 风格）
  static const double pillFontSize = 9.0;
  static const double pillPaddingH = 4.0;
  static const double pillPaddingV = 0.5;
  static const double pillSpacing = 3.0;
  static const double pillRunSpacing = 1.0;
  static const double pillMetaGap = 4.0;

  // 元信息行
  static const double metaFontSize = 10.0;
  static const double metaIconSize = 10.0;
  static const double metaGap = 4.0;

  // 角标（冷层 + PDF 共用）
  static const double badgePaddingH = 4.0;
  static const double badgePaddingV = 2.0;
  static const double badgeFontSize = 9.0;
}
