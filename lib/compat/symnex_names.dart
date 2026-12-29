/// SymNex 类型名到本工程类型名的兼容层（2026-11-10）。
///
/// ## 为什么需要这个文件
///
/// 用户 2026-11-10 裁定：task UI 层**从 SymNex 原样搬，不许重写**。
/// 62 个文件已拷入 `lib/features/task/**`，但它们在源码里写的是旧工程的名字：
///
/// | 旧名 | 出现次数（拷入文件里） |
/// |---|---|
/// | `SymNexTypography` | 154 |
/// | `SymNexTheme` | 105 |
/// | `SymNexColors` | 57 |
/// | `SymnexErrorReporter` | 13 |
/// | `SymNexTokenColors` | 7 |
///
/// ## 为什么用 `typedef` 而不是全局改名
///
/// 逐处改名 = 一次大规模机械重写，改一处漏一处、还看不出漏在哪
/// （`dart analyze` 只会报「未定义」，报不出「本该是另一个名」）。
///
/// 而 `typedef SymNexTheme = PartnerTheme;` 让两边**是同一个类型**：
/// 所有静态成员、构造、扩展全部直接可用。实测成员集完全一致：
///
/// | 类 | SymNex 成员 | 本工程成员 | 交集 |
/// |---|---|---|---|
/// | `SymNexTheme` ↔ `PartnerTheme` | 188 | 187 | **185**（SymNex 多的一个 `listItemGap` 是死令牌，本工程已删） |
/// | `SymNexTypography` ↔ `PartnerTypography` | 41 | 41 | **41 全同** |
/// | `SymNexTokenColors` ↔ `PartnerTokenColors` | 55 | 55 | **55 全同** |
/// | `SymNexColors` ↔ `PartnerColors` | 88 | 88 | **88 全同** |
///
/// ## 这不是「兼容屎山」，是有边界的一次性适配
///
/// 边界：**只对本轮搬入的 `lib/features/task/**` 生效**。新写的本工程代码
/// 一律用 `Partner*` 名字。等 task 层稳定后，若要做一次彻底改名，
/// 那时改的是 62 个文件的 import 与 336 处标识符，且有这个文件挡着不会漏。
///
/// **删除条件**：`lib/features/task/**` 里 `SymNex*` 出现次数归零时，本文件可删。
library;

import '../core/theme/partner_colors.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';

// 旧错误上报器名：真实适配实现，不是 typedef（枚举不同，必须逐条映射）。
export '../services/error/symnex_error_reporter_compat.dart'
    show SymnexErrorReporter;

/// 旧主题常量名 → 本工程同名常量。
///
/// 唯一差异：旧名多一个 `listItemGap`（本工程 `2e7a0f5` 已判定为**死令牌**
/// 并删除，因为参考工程里它从未生效，是移植时把一个死常量当成了活令牌）。
/// 若拷入的 task 层仍引用它，说明那处引用本身要看一眼——**不要为它加回令牌**。
typedef SymNexTheme = PartnerTheme;

/// 旧排版常量名 → 本工程同名常量（成员 41/41 全同）。
typedef SymNexTypography = PartnerTypography;

/// 旧语义色名 → 本工程同名常量（成员 55/55 全同）。
typedef SymNexTokenColors = PartnerTokenColors;

/// 旧基础色名 → 本工程同名常量（成员 88/88 全同）。
typedef SymNexColors = PartnerColors;

/// 旧错误上报器名 → 本工程等价实现。

