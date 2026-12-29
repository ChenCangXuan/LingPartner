// 纸与圆石几何的唯一数值表。
//
// 契约 `08` §8.11 规定全站几何只走 `PaletteShape.standard`：三套调色板预设只切
// 色彩槽位，几何圆角锁定不变。本文件把那份几何的数值抽成顶层常量，让
// `PaletteShape` 与旧 `AppRadius` 兼容层都从这里取值——同一套几何不再有两份
// 可以各自漂移的数字。
//
// 阶梯按「面的角色」分配，不按嵌套深度递减：
//   xs  2   气泡尖角 / 极小元素
//   sm  4   微胶囊、标签、列表行、图标容器
//   md  6   图标按钮、对话框内块
//   lg  8   小按钮、层级树行、面板内分组块
//   xl  12  卡片
//   2xl 16  输入框、用户气泡、浮卡
//   3xl 24  弹层外轮廓
//
// 另有四个由尺寸决定、任何预设下都不该变的值：胶囊 999、圆形 50、
// 极细指示条 1、装饰指示条 1.5。

/// 气泡尖角 / 极小元素圆角。
const double kRadiusXs = 2;

/// 微胶囊、标签、列表行、图标容器圆角。
const double kRadiusSm = 4;

/// 图标按钮与对话框内块圆角。
const double kRadiusMd = 6;

/// 小按钮、层级树行、面板内分组块圆角。
const double kRadiusLg = 8;

/// 卡片圆角。
const double kRadiusXl = 12;

/// 输入框、用户气泡、浮卡圆角。
const double kRadius2xl = 16;

/// 弹层外轮廓圆角。
const double kRadius3xl = 24;

/// 卡片外轮廓（与 [kRadiusXl] 同值，语义独立）。
const double kShapeCard = 12;

/// 浮层外轮廓（与 [kRadius3xl] 同值，语义独立）。
const double kShapeOverlay = 24;

/// 胶囊 / 标签圆角。
const double kShapeChip = 8;

/// 卡片嵌套圆角步长（外层 = 内层 + 步长）。
const double kShapeNestingStep = 4;

/// 胶囊 / 药丸形圆角（徽章、进度条、开关）。
const double kShapePill = 999;

/// 圆形圆角（头像、圆形状态点）。
const double kShapeCircle = 50;

/// 极细指示条圆角（高度不超过 1.5，圆角已是半圆）。
const double kShapeMicro = 1;

/// 装饰指示条圆角（3×16 等）。
const double kShapeQuarter = 1.5;
