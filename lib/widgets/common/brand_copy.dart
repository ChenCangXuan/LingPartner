/// L1 品牌标识文案池（2026-11-11 从旧工程原样搬入）。
///
/// ## 只保留更新链路真正用到的那几项
///
/// 旧工程的 `BrandCopy` 服务整个应用（关于页、FAB、承诺文案……），本工程
/// 没有那些页面。这里只保留**更新链路引用到的**字段，其余删除——留着它们
/// 只会让「这份文件到底覆盖什么」变得不可判（与 `check_orphans` 的判据一致）。
///
/// 字段值全部与旧工程逐字一致，只有 `productName` / `productSubName` 按
/// 本工程品牌改写（产品名是项目事实，不是可搬的逻辑）。
class BrandCopy {
  BrandCopy._();

  // 主标识
  static const String productName = '伙伴';
  static const String productSubName = 'DSHPartner';
}
