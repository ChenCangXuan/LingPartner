part of 'partner_packs_page.dart';

extension _PartnerPackLicenses on _PartnerPacksPageState {
  List<_PackLicenseItem> _licenseItems() {
    final Set<String> seen = <String>{};
    final List<_PackLicenseItem> items = <_PackLicenseItem>[];
    for (final InstalledPackInfo info in _installed) {
      final Map<String, String> attr =
          _installedAttribution[info.packId] ?? const <String, String>{};
      if (attr.isNotEmpty && seen.add(info.packId)) {
        items.add(_PackLicenseItem(info.packId, info.displayName, attr));
      }
    }
    for (final PackCatalogEntry entry
        in _catalog?.packs ?? const <PackCatalogEntry>[]) {
      if (entry.attribution.isNotEmpty && seen.add(entry.packId)) {
        items.add(
          _PackLicenseItem(entry.packId, entry.displayName, entry.attribution),
        );
      }
    }
    return items;
  }
}

/// 页底「素材来源与许可」一卡的数据（只承载展示，不参与安装）。
class _PackLicenseItem {
  const _PackLicenseItem(this.packId, this.displayName, this.attribution);

  final String packId;
  final String displayName;
  final Map<String, String> attribution;
}
