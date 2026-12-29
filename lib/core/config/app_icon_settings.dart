/// “抬眸”应用图标的固定配色选项。
///
/// 资源来自定稿品牌包，`assets/brand/app_icons/LingPartner-icon.json` 是配色与
/// 裁切参数的单一真源。默认黑白，其余四款是用户可在外观设置中选择的备选。
enum AppIconVariant {
  mono('mono', '黑白'),
  paper('paper', '纸白'),
  clay('clay', '陶红'),
  ink('ink', '深墨'),
  night('night', '夜色');

  const AppIconVariant(this.wire, this.label);

  final String wire;
  final String label;

  static const AppIconVariant fallback = AppIconVariant.mono;

  String get previewAsset =>
      'assets/brand/app_icons/LingPartner-$wire-squircle-1024.png';

  static AppIconVariant tryParse(String? value) {
    for (final AppIconVariant variant in values) {
      if (variant.wire == value) return variant;
    }
    return fallback;
  }
}
