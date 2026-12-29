/// 伙伴形象切换、在线下载、本地压缩包导入与容器大小设置页（契约 `01` §1.7.5、`08` §8.13）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../present/pack_installer.dart';
import '../present/pack_loader.dart';
import '../present/pack_paths.dart';
import '../present/pack_prefs.dart';
import '../present/pack_validator.dart' show PackContract, SeatViewport;
import '../present/presence_coordinator.dart';
import '../ui/partner/seat_viewport_frame.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_section_title.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'partner_pack_licenses.dart';
part 'partner_packs_avatar.dart';
part 'partner_packs_legacy_recovery.dart';
/// 本地文件选择器通道（与导出包共用原生通道）。
const MethodChannel _docPickerChannel = MethodChannel(
  'dshpartner/documentPicker',
);

String _formatMegabytes(int bytes) {
  if (bytes <= 0) return '未知大小';
  final double mb = bytes / (1024 * 1024);
  if (mb < 0.1) return '< 0.1 MB';
  return '${mb.toStringAsFixed(1)} MB';
}

/// 多角色形象管理与外观尺寸设置页。
class PartnerPacksPage extends StatefulWidget {
  const PartnerPacksPage({
    super.key,
    this.prefs,
    this.installer,
    this.supportDirProvider,
    this.onPickZipPath,
  });

  final PartnerPackPrefs? prefs;
  final PackInstaller? installer;
  final Future<String> Function()? supportDirProvider;
  final Future<String?> Function()? onPickZipPath;

  @override
  State<PartnerPacksPage> createState() => _PartnerPacksPageState();
}

class _PartnerPacksPageState extends State<PartnerPacksPage> {
  late final PartnerPackPrefs _prefs = widget.prefs ?? PartnerPackPrefs();
  late final PackInstaller _installer = widget.installer ?? PackInstaller();

  String? _supportDir;
  List<InstalledPackInfo> _installed = const <InstalledPackInfo>[];
  Map<String, Map<String, String>> _installedAttribution =
      const <String, Map<String, String>>{};
  final Set<String> _expandedLicensePacks = <String>{};
  PackCatalog? _catalog;
  bool _loadingInstalled = true;
  bool _loadingCatalog = true;
  String? _busyPackId;
  double? _downloadProgress;
  bool _importingZip = false;
  _LegacyWardrobeOffer? _legacyOffer;
  bool _restoringLegacy = false;
  bool _removingPack = false;
  bool get _wardrobeRestoreBlocked =>
      _restoringLegacy || _removingPack || _busyPackId != null || _importingZip;
  int _legacyRead = 0;

  @override
  void initState() {
    super.initState();
    partnerPackConfigNotifier.addListener(_onConfigChanged);
    activeCompanionNotifier.addListener(_onConfigChanged);
    unawaited(_initialLoad());
  }

  @override
  void dispose() {
    partnerPackConfigNotifier.removeListener(_onConfigChanged);
    activeCompanionNotifier.removeListener(_onConfigChanged);
    super.dispose();
  }

  void _onConfigChanged() {
    if (!mounted) return;
    setState(() => _legacyOffer = null);
    unawaited(_refreshLegacyOffer());
  }

  Future<void> _refreshLegacyOffer() async {
    final read = ++_legacyRead;
    final registry = activeCompanionNotifier.value;
    final oldId = partnerPackConfigNotifier.value.activePackId;
    if (_loadingInstalled || oldId == null) return;
    final matches = _installed.where((pack) => pack.packId == oldId).toList();
    if (matches.length != 1 ||
        !await _prefs.canOfferLegacyRecovery(registry.activePersonaKey, registry.revision) ||
        !mounted || read != _legacyRead) {
      return;
    }
    final root = await _getSupportDir();
    final art = await _readLegacyWardrobeArt(root, matches.single);
    if (!mounted || read != _legacyRead || art == null) return;
    var previewReady = true;
    await precacheImage(art.preview, context, onError: (_, _) => previewReady = false);
    if (!mounted || read != _legacyRead || !previewReady) return;
    setState(() => _legacyOffer = (
      persona: registry.activePersonaKey,
      revision: registry.revision,
      pack: matches.single,
      fingerprint: art.fingerprint,
      preview: art.preview,
    ));
  }

  Future<void> _restoreLegacy(_LegacyWardrobeOffer offer) async {
    if (_wardrobeRestoreBlocked) return;
    setState(() => _restoringLegacy = true);
    try {
      final support = await _getSupportDir();
      final saved = await _prefs.restoreLegacyForActiveCompanion(
        offer.pack.packId,
        offer.persona,
        offer.revision,
        verifyPack: () async =>
            (await _readLegacyWardrobeArt(support, offer.pack))?.fingerprint ==
            offer.fingerprint,
      );
      if (!mounted || CompanionProfileStore.activePersonaKey != offer.persona) return;
      if (!saved) {
        if (activeCompanionNotifier.value.revision != offer.revision) return;
        setState(() => _legacyOffer = null);
        AppToast.show(context, message: '未确认恢复，请重新查看形象', type: ToastType.warning);
        await _reloadInstalled();
        return;
      }
      await PresenceCoordinator.active?.switchPackFromConfig(supportDir: support);
      if (mounted && CompanionProfileStore.activePersonaKey == offer.persona &&
          currentCompanionPackId == offer.pack.packId) {
        AppToast.show(context, message: '已为当前伙伴恢复形象', type: ToastType.success);
      }
    } finally {
      if (mounted) setState(() => _restoringLegacy = false);
    }
  }

  Future<String> _getSupportDir() async {
    if (_supportDir != null) return _supportDir!;
    final Future<String> Function()? custom = widget.supportDirProvider;
    final String path = custom != null
        ? await custom()
        : (await getApplicationSupportDirectory()).path;
    _supportDir = path;
    return path;
  }

  Future<void> _initialLoad() async {
    await Future.wait<void>(<Future<void>>[
      _reloadInstalled(),
      _reloadCatalog(),
    ]);
  }

  Future<void> _reloadInstalled() async {
    try {
      final String dir = await _getSupportDir();
      final List<InstalledPackInfo> items = await listInstalledPacks(dir);
      final Map<String, Map<String, String>> attributions =
          <String, Map<String, String>>{};
      for (final InstalledPackInfo info in items) {
        attributions[info.packId] = await readInstalledPackAttribution(
          info.rootDir,
        );
      }
      if (!mounted) return;
      setState(() {
        _installed = items;
        _installedAttribution = attributions;
        _loadingInstalled = false;
        _legacyOffer = null;
      });
      await _refreshLegacyOffer();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingInstalled = false;
      });
    }
  }

  Future<void> _reloadCatalog() async {
    if (mounted) {
      setState(() {
        _loadingCatalog = true;
      });
    }
    try {
      final PackCatalog? cat = await _installer.fetchCatalog();
      if (!mounted) return;
      setState(() {
        _catalog = cat;
        _loadingCatalog = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingCatalog = false;
      });
    }
  }

  Future<void> _activatePack(String packId) async {
    if (_restoringLegacy) return;
    final String persona = CompanionProfileStore.activePersonaKey;
    final String dir = await _getSupportDir();
    if (!await _prefs.setPackForActiveCompanion(packId, expectedPersona: persona)) {
      if (mounted && CompanionProfileStore.activePersonaKey == persona) {
        AppToast.show(context, message: '装扮没有保存，当前形象不变', type: ToastType.warning);
      }
      return;
    }
    await PresenceCoordinator.active?.switchPackFromConfig(supportDir: dir);
    if (!mounted || CompanionProfileStore.activePersonaKey != persona) return;
    AppToast.show(context, message: '已切换当前伙伴形象', type: ToastType.success);
  }

  Future<void> _setSeatSize(PartnerSeatSize size) async {
    await _prefs.setSeatSize(size);
    await PresenceCoordinator.active?.refresh();
  }

  Future<void> _setOverlaySize(PartnerOverlaySize size) async {
    await _prefs.setOverlaySize(size);
    await PresenceCoordinator.active?.refresh();
  }

  Future<void> _downloadAndActivate(PackCatalogEntry entry) async {
    if (_wardrobeRestoreBlocked) return;
    final String persona = CompanionProfileStore.activePersonaKey;
    setState(() {
      _busyPackId = entry.packId;
      _downloadProgress = 0.0;
    });
    try {
      final PackInstallResult res = await _installer.installDescriptor(
        entry.toDescriptor(),
        onProgress: (double p) {
          if (!mounted) return;
          setState(() {
            _downloadProgress = p.clamp(0.0, 1.0);
          });
        },
      );
      if (!mounted) return;
      if (res.ok) {
        final String dir = await _getSupportDir();
        if (!await _prefs.setPackForActiveCompanion(entry.packId, expectedPersona: persona)) {
          await _reloadInstalled();
          if (mounted) AppToast.show(context, message: '装扮已下载，未替换当前伙伴的装扮');
          return;
        }
        await PresenceCoordinator.active?.switchPackFromConfig(supportDir: dir);
        await _reloadInstalled();
        if (!mounted) return;
        AppToast.show(
          context,
          message: '${entry.displayName}已就绪并切换',
          type: ToastType.success,
        );
      } else {
        AppToast.show(
          context,
          message: res.outcome == PackInstallOutcome.integrityError
              ? '资源完整性检查没通过，请重试'
              : '下载未完成，请检查网络后再试',
          type: ToastType.warning,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busyPackId = null;
          _downloadProgress = null;
        });
      }
    }
  }

  Future<void> _deletePack(InstalledPackInfo info) async {
    if (_wardrobeRestoreBlocked) return;
    setState(() => _removingPack = true);
    try {
      await _removePackAfterConfirmation(info);
    } finally {
      if (mounted) setState(() => _removingPack = false);
    }
  }

  Future<void> _removePackAfterConfirmation(InstalledPackInfo info) async {
    if (_resolvedActiveId() == info.packId) {
      AppToast.show(
        context,
        message: '正在使用${info.displayName}，请先切换其它形象再移除',
        type: ToastType.warning,
      );
      return;
    }
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '移除角色包',
      content: '确认移除「${info.displayName}」吗？移除后可重新导入。',
      confirmLabel: '移除',
    );
    if (confirmed != true || !mounted) return;
    final String dir = await _getSupportDir();
    final String? avatarPath = info.avatarPath;
    if (avatarPath != null && avatarPath.isNotEmpty) {
      await FileImage(File(avatarPath)).evict();
    }
    final bool removed = await deleteInstalledPack(dir, info.packId);
    if (!mounted) return;
    if (!removed) {
      AppToast.show(context, message: '移除失败，请稍后再试', type: ToastType.warning);
      return;
    }
    final List<InstalledPackInfo> remaining = await listInstalledPacks(dir);
    final String? activeId = currentCompanionPackId;
    if (activeId == info.packId) {
      await _prefs.setPackForActiveCompanion(null);
      await PresenceCoordinator.active?.switchPackFromConfig(supportDir: dir);
    }
    if (!mounted) return;
    setState(() {
      _installed = remaining;
      _legacyOffer = null;
    });
    unawaited(_refreshLegacyOffer());
    AppToast.show(
      context,
      message: '已移除${info.displayName}',
      type: ToastType.info,
    );
  }

  Future<void> _importLocalZip() async {
    if (_wardrobeRestoreBlocked) return;
    setState(() {
      _importingZip = true;
    });
    try {
      final String persona = CompanionProfileStore.activePersonaKey;
      String? pickedPath;
      if (widget.onPickZipPath != null) {
        pickedPath = await widget.onPickZipPath!();
      } else {
        final Map<dynamic, dynamic>? reply = await _docPickerChannel
            .invokeMapMethod<dynamic, dynamic>('pickPetZip');
        if (reply != null && reply['ok'] == true && reply['path'] is String) {
          pickedPath = reply['path'] as String;
        }
      }
      if (pickedPath == null || pickedPath.isEmpty) {
        return;
      }
      final PackInstallResult res = await _installer.importLocalZip(pickedPath);
      if (!mounted) return;
      if (res.ok && res.packId != null) {
        final String dir = await _getSupportDir();
        if (!await _prefs.setPackForActiveCompanion(res.packId, expectedPersona: persona)) {
          await _reloadInstalled();
          if (mounted) AppToast.show(context, message: '装扮已导入，未替换当前伙伴的装扮');
          return;
        }
        await PresenceCoordinator.active?.switchPackFromConfig(supportDir: dir);
        await _reloadInstalled();
        if (!mounted) return;
        AppToast.show(
          context,
          message: '角色包已导入并设为当前形象',
          type: ToastType.success,
        );
      } else {
        AppToast.show(
          context,
          message: '这个压缩包不是有效的伙伴角色包',
          type: ToastType.warning,
        );
      }
    } catch (_) {
      if (!mounted) return;
      AppToast.show(context, message: '导入没有成功，请重试', type: ToastType.warning);
    } finally {
      if (mounted) {
        setState(() {
          _importingZip = false;
        });
      }
    }
  }

  String? _resolvedActiveId() {
    final String? explicit = currentCompanionPackId;
    if (explicit != null &&
        _installed.any((InstalledPackInfo p) => p.packId == explicit)) {
      return explicit;
    }
    return null;
  }

  InstalledPackInfo? _findInstalled(String packId) {
    for (final InstalledPackInfo p in _installed) {
      if (p.packId == packId) return p;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final PartnerTokenColors tokens = context.tokenColors;
    final PartnerPackConfig cfg = partnerPackConfigNotifier.value;
    final String? activeId = _resolvedActiveId();

    return PartnerPageScaffold(
      pageKey: const ValueKey<String>('partnerPacks.page'),
      title: '伙伴形象与大小',
      body: ListView(
        padding: const EdgeInsets.only(bottom: AppSpacing.xl),
        children: <Widget>[
          const AppSectionTitle('显示大小', variant: AppSectionTitleVariant.accent),
          const SizedBox(height: AppSpacing.sm),
          AppCard(
            inset: AppCardInset.standard,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '对话头像框大小',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '调整聊天顶部与快捷弹窗里的圆形头像大小，角色取景比例保持不变。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                AppSegmentedControl.singleValue<PartnerSeatSize>(
                  key: const ValueKey<String>('partnerPacks.seatSize'),
                  placement: SegmentedPlacement.formField,
                  segments: const <SegmentItem<PartnerSeatSize>>[
                    SegmentItem<PartnerSeatSize>(
                      value: PartnerSeatSize.small,
                      label: '小',
                    ),
                    SegmentItem<PartnerSeatSize>(
                      value: PartnerSeatSize.medium,
                      label: '中',
                    ),
                    SegmentItem<PartnerSeatSize>(
                      value: PartnerSeatSize.large,
                      label: '大',
                    ),
                  ],
                  selectedValue: cfg.seatSize,
                  onValueChanged: (PartnerSeatSize next) =>
                      unawaited(_setSeatSize(next)),
                ),
                const SizedBox(height: AppSpacing.lg),
                Text(
                  '桌面悬浮窗大小',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '调整停留在屏幕边缘的完整形态大小，拖拽时会扑腾回应。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                AppSegmentedControl.singleValue<PartnerOverlaySize>(
                  key: const ValueKey<String>('partnerPacks.overlaySize'),
                  placement: SegmentedPlacement.formField,
                  segments: const <SegmentItem<PartnerOverlaySize>>[
                    SegmentItem<PartnerOverlaySize>(
                      value: PartnerOverlaySize.small,
                      label: '小',
                    ),
                    SegmentItem<PartnerOverlaySize>(
                      value: PartnerOverlaySize.medium,
                      label: '中',
                    ),
                    SegmentItem<PartnerOverlaySize>(
                      value: PartnerOverlaySize.large,
                      label: '大',
                    ),
                  ],
                  selectedValue: cfg.overlaySize,
                  onValueChanged: (PartnerOverlaySize next) =>
                      unawaited(_setOverlaySize(next)),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          _buildInstalledHeader(tokens),
          const SizedBox(height: AppSpacing.sm),
          if (_loadingInstalled)
            const AppCard(
              inset: AppCardInset.standard,
              child: Text('正在检查本地已安装角色…'),
            )
          else if (_installed.isEmpty)
            AppEmptyState(
              compact: true,
              title: '还没有安装角色包',
              description: _installer.hasCatalog
                  ? '可从下方角色商店下载，或导入本地压缩包。'
                  : '当前使用内置形象。选择「从本地导入」即可添加角色包。',
            )
          else
            for (final InstalledPackInfo info in _installed) ...<Widget>[
              _buildInstalledCard(info, activeId, theme, tokens),
              const SizedBox(height: AppSpacing.md),
            ],
          const SizedBox(height: AppSpacing.xl),
          Row(
            children: <Widget>[
              const Expanded(
                child: AppSectionTitle(
                  '在线角色商店',
                  variant: AppSectionTitleVariant.accent,
                ),
              ),
              if (_installer.hasCatalog) AppButton(
                label: '刷新目录',
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                iconData: AppIcons.refresh,
                onPressed: () => unawaited(_reloadCatalog()),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (!_installer.hasCatalog)
            const AppEmptyState(
              compact:true,
              title:'此版本没有在线角色目录',
              description:'可使用上方的本地压缩包导入角色。',
            )
          else if (_loadingCatalog)
            const AppCard(
              inset: AppCardInset.standard,
              child: Text('正在拉取在线角色列表…'),
            )
          else if (_catalog == null || _catalog!.packs.isEmpty)
            const AppEmptyState(
              compact: true,
              title: '暂时拉不到在线角色目录',
              description: '请检查网络后点「刷新目录」，或直接使用上方的本地压缩包导入。',
            )
          else
            for (final PackCatalogEntry entry in _catalog!.packs) ...<Widget>[
              _buildCatalogCard(entry, activeId, theme, tokens),
              const SizedBox(height: AppSpacing.md),
            ],
          _buildLicensingSection(_licenseItems(), theme, tokens),
        ],
      ),
    );
  }

  Widget _buildAttributionDisclosure(
    String packId,
    Map<String, String> attribution,
    ThemeData theme,
    PartnerTokenColors tokens,
  ) {
    final String? source = attribution['source'];
    if (source == null || source.isEmpty) return const SizedBox.shrink();
    final bool expanded = _expandedLicensePacks.contains(packId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        AppButton(
          key: ValueKey<String>('partnerPacks.attribution.toggle.$packId'),
          label: expanded ? '收起来源' : '素材来源',
          variant: AppButtonVariant.ghost,
          size: AppButtonSize.small,
          iconData: expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
          onPressed: () {
            setState(() {
              if (expanded) {
                _expandedLicensePacks.remove(packId);
              } else {
                _expandedLicensePacks.add(packId);
              }
            });
          },
        ),
        if (expanded)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              '来源：$source',
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ),
      ],
    );
  }

  List<Widget> _attributionLines(
    Map<String, String> attribution,
    ThemeData theme,
    PartnerTokenColors tokens,
  ) {
    const Map<String, String> labels = <String, String>{
      'source': '来源',
      'license': '许可',
      'modifications': '改编说明',
      'notice': '上游说明',
    };
    final List<Widget> lines = <Widget>[];
    for (final String key in const <String>[
      'source',
      'license',
      'modifications',
      'notice',
    ]) {
      final String? value = attribution[key];
      if (value == null || value.isEmpty) continue;
      lines.add(
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Text(
            '${labels[key]}：$value',
            style: theme.textTheme.bodySmall?.copyWith(
              color: key == 'notice'
                  ? tokens.textTertiary
                  : tokens.textSecondary,
            ),
          ),
        ),
      );
    }
    return lines;
  }

  Widget _buildLicensingSection(
    List<_PackLicenseItem> items,
    ThemeData theme,
    PartnerTokenColors tokens,
  ) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Column(
      key: const ValueKey<String>('partnerPacks.attribution.section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const SizedBox(height: AppSpacing.xl),
        const AppSectionTitle(
          '素材来源与许可',
          variant: AppSectionTitleVariant.accent,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          '这些角色形象来自第三方创作者，仅供个人自用；使用与分享请遵守每项署名与许可。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        for (final _PackLicenseItem item in items) ...<Widget>[
          AppCard(
            key: ValueKey<String>('partnerPacks.attribution.${item.packId}'),
            inset: AppCardInset.standard,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.displayName,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: tokens.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                ..._attributionLines(item.attribution, theme, tokens),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
        ],
      ],
    );
  }

  Widget _buildCatalogCard(
    PackCatalogEntry entry,
    String? activeId,
    ThemeData theme,
    PartnerTokenColors tokens,
  ) {
    final InstalledPackInfo? local = _findInstalled(entry.packId);
    final bool sameVersion =
        local != null &&
        local.packVersion == entry.packVersion &&
        (entry.contentHash.isEmpty || local.contentHash == entry.contentHash);
    final bool isActive = sameVersion && activeId == entry.packId;
    final bool isDownloading = _busyPackId == entry.packId;
    final int percent = ((_downloadProgress ?? 0.0) * 100).round();

    return AppCard(
      key: ValueKey<String>('partnerPacks.catalog.${entry.packId}'),
      inset: AppCardInset.standard,
      selection: isActive ? AppCardSelection.active : AppCardSelection.none,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              _buildAvatar(
                context,
                local?.avatarPath,
                entry.previewUrl,
                entry.displayName,
                tokens,
                viewport: local?.seatViewport,
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      entry.displayName,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: tokens.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    partnerRichMarkdownText(
                      context,
                      entry.description.isNotEmpty
                          ? entry.description
                          : '${entry.actionCount} 个动作 · ${_formatMegabytes(entry.zipBytes)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      '${entry.actionCount} 个丰富动作 · 压缩包 ${_formatMegabytes(entry.zipBytes)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: tokens.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              if (isActive)
                Text(
                  '使用中',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: SemanticColors.statusSuccessOf(context),
                  ),
                )
              else if (sameVersion)
                AppButton(
                  label: '切换',
                  variant: AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  onPressed: _busyPackId != null
                      ? null
                      : () => unawaited(_activatePack(entry.packId)),
                )
              else
                AppButton(
                  label: local != null ? '更新' : '下载',
                  variant: AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  loading: isDownloading,
                  loadingLabel: '$percent%',
                  onPressed: _busyPackId != null
                      ? null
                      : () => unawaited(_downloadAndActivate(entry)),
                ),
            ],
          ),
          _buildAttributionDisclosure(
            entry.packId,
            entry.attribution,
            theme,
            tokens,
          ),
          if (isDownloading) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            LinearProgressIndicator(value: _downloadProgress),
          ],
        ],
      ),
    );
  }
}
