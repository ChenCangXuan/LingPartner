part of 'partner_packs_page.dart';

typedef _LegacyWardrobeOffer = ({
  String persona,
  int revision,
  InstalledPackInfo pack,
  String fingerprint,
  ImageProvider<Object> preview,
});

final _wardrobeId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$');

// Decoded pixel width for the cached preview, not its layout width.
const int _legacyWardrobePreviewDecodeWidthPx = 144;

/// Use the same loader as the actual conversation, overlay and lock-screen
/// snapshot. A legacy static-only pack may work; an image shown by the wardrobe
/// alone is not proof that the runtime can open the package.
Future<({String fingerprint, ImageProvider<Object> preview})?>
_readLegacyWardrobeArt(String supportDir, InstalledPackInfo pack) async {
  final id = pack.packId;
  if (!_wardrobeId.hasMatch(id) || pack.avatarPath == null) return null;
  try {
    final support = await Directory(supportDir).resolveSymbolicLinks();
    final root = p.join(support, 'pets', id);
    if (!p.equals(p.normalize(pack.rootDir), p.join(supportDir, 'pets', id)) ||
        !p.equals(await Directory(root).resolveSymbolicLinks(), root)) {
      return null;
    }
    bool isRegularOwnedFile(String path) {
      final clean = p.normalize(path);
      if (!p.isWithin(root, clean)) return false;
      final file = File(clean);
      try {
        return file.existsSync() &&
            p.equals(file.resolveSymbolicLinksSync(), clean);
      } on FileSystemException {
        return false;
      }
    }

    final manifest = File(p.join(root, 'manifest.json'));
    if (!isRegularOwnedFile(manifest.path) ||
        await manifest.length() > 2 * 1024 * 1024) {
      return null;
    }
    final manifestBytes = await manifest.readAsBytes();
    final manifestHash = sha256.convert(manifestBytes);
    final loaded = (await PackLoader.loadDirectory(
      root,
      assetExists: isRegularOwnedFile,
    )).pack;
    if (loaded == null ||
        loaded.manifest.packId != id ||
        loaded.manifest.contractVersion !=
            PackContract.supportedContractVersion ||
        loaded.isPlaceholder ||
        loaded.degradation.surfaceTier == 'text') {
      return null;
    }
    final preview = File(p.normalize(loaded.avatarPath));
    final scannedPreview = File(pack.avatarPath!);
    final relativePreview = p.relative(preview.path, from: root);
    // Android can name the same support directory through /data/user/0 or
    // /data/data. Match the same relative entry under both roots, but confirm
    // the actual paths and keep rejecting links inside the canonical pack.
    if (!isRegularOwnedFile(preview.path) ||
        !p.equals(
          p.normalize(scannedPreview.path),
          p.normalize(p.join(pack.rootDir, relativePreview)),
        ) ||
        !p.equals(await scannedPreview.resolveSymbolicLinks(), preview.path) ||
        !p.equals(
          await File(loaded.avatarPath).resolveSymbolicLinks(),
          preview.path,
        ) ||
        await preview.length() > 8 * 1024 * 1024) {
      return null;
    }
    final pixels = await preview.readAsBytes();
    final avatarHash = sha256.convert(pixels);
    if (avatarHash.toString() !=
            loaded.manifest.avatar.sha256Hex.toLowerCase() ||
        sha256.convert(await manifest.readAsBytes()) != manifestHash) {
      return null;
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width < 1 ||
            descriptor.height < 1 ||
            descriptor.width > 4096 ||
            descriptor.height > 4096) {
          return null;
        }
        final codec = await descriptor.instantiateCodec(targetWidth: 48);
        try {
          final first = await codec.getNextFrame();
          first.image.dispose();
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
    // The preview and confirmation use these exact image bytes, never a
    // previously cached FileImage for a path that could have been replaced.
    return (
      fingerprint: '$manifestHash:$avatarHash',
      preview: ResizeImage(
        MemoryImage(pixels),
        width: _legacyWardrobePreviewDecodeWidthPx,
      ),
    );
  } catch (_) {
    return null;
  }
}

extension _LegacyInstalledPackCard on _PartnerPacksPageState {
  Widget _buildInstalledHeader(PartnerTokenColors tokens) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            constraints.maxWidth < 340 &&
            MediaQuery.textScalerOf(context).scale(14) >= 21;
        final importAction = AppButton(
          key: const ValueKey<String>('partnerPacks.importZip'),
          label: compact ? '导入 ZIP' : '从本地导入 (.zip)',
          variant: AppButtonVariant.secondary,
          size: AppButtonSize.small,
          iconData: AppIcons.folderUp,
          loading: _importingZip,
          loadingLabel: '导入中',
          onPressed: _restoringLegacy ? null : _importLocalZip,
        );
        if (!compact) {
          return Row(
            children: [
              const Expanded(
                child: AppSectionTitle(
                  '已安装的角色',
                  variant: AppSectionTitleVariant.accent,
                ),
              ),
              importAction,
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Row(
                children: [
                  Container(
                    width: PartnerTheme.indicatorBarWidth,
                    height: PartnerTheme.indicatorBarHeight,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primary,
                      borderRadius: BorderRadius.circular(
                        PartnerTheme.indicatorBarRadius,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      '已安装的角色',
                      style: PartnerTypography.sectionTitle.copyWith(
                        color: tokens.textSecondary,
                        fontSize: PartnerTypography.bodyMedium,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: importAction,
            ),
          ],
        );
      },
    );
  }

  Widget _buildInstalledCard(
    InstalledPackInfo info,
    String? activeId,
    ThemeData theme,
    PartnerTokenColors tokens,
  ) {
    final candidate = _legacyOffer;
    final offer = candidate?.pack.packId == info.packId ? candidate : null;
    final name = activeCompanionNotifier.value.activeProfile.displayName;
    final badgeStyle = theme.textTheme.bodySmall?.copyWith(
      color: tokens.textSecondary,
    );
    Widget content({required bool stacked}) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          info.displayName,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: tokens.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          '${info.actionCount} 个动作 · ${_formatMegabytes(info.totalBytes)}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: tokens.textSecondary,
          ),
        ),
        if (offer != null && !stacked) ...[
          const SizedBox(height: AppSpacing.xs),
          Text('旧版保存形象 · 仅用于$name', style: badgeStyle),
        ],
        const SizedBox(height: AppSpacing.xs),
        _buildAttributionDisclosure(
          info.packId,
          _installedAttribution[info.packId] ?? const <String, String>{},
          theme,
          tokens,
        ),
      ],
    );
    final preview = _buildAvatar(
      context,
      info.avatarPath,
      null,
      info.displayName,
      tokens,
      viewport: info.seatViewport,
      fixedPreview: offer?.preview,
    );
    final Widget actions = info.packId == activeId
        ? Text(
            '使用中',
            style: theme.textTheme.labelSmall?.copyWith(
              color: SemanticColors.statusSuccessOf(context),
            ),
          )
        : Wrap(
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.xs,
            alignment: WrapAlignment.end,
            children: [
              if (offer != null)
                Semantics(
                  container: true,
                  label: '恢复形象，仅应用于当前伙伴$name',
                  button: true,
                  enabled: !_wardrobeRestoreBlocked,
                  excludeSemantics: true,
                  onTap: _wardrobeRestoreBlocked
                      ? null
                      : () => unawaited(_restoreLegacy(offer)),
                  child: AppButton(
                    label: '恢复形象',
                    variant: AppButtonVariant.primary,
                    size: AppButtonSize.small,
                    loading: _restoringLegacy,
                    loadingLabel: '恢复中',
                    onPressed: _wardrobeRestoreBlocked
                        ? null
                        : () => unawaited(_restoreLegacy(offer)),
                  ),
                )
              else
                AppButton(
                  label: '启用',
                  variant: AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  onPressed: () => unawaited(_activatePack(info.packId)),
                ),
              AppButton(
                label: '移除',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: _restoringLegacy
                    ? null
                    : () => unawaited(_deletePack(info)),
              ),
            ],
          );
    return AppCard(
      key: ValueKey<String>('partnerPacks.installed.${info.packId}'),
      inset: AppCardInset.standard,
      selection: info.packId == activeId
          ? AppCardSelection.active
          : AppCardSelection.soft,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final below =
              offer != null &&
              (constraints.maxWidth < 350 ||
                  MediaQuery.textScalerOf(context).scale(14) >= 21);
          final upper = Row(
            children: [
              preview,
              const SizedBox(width: AppSpacing.md),
              Expanded(child: content(stacked: below)),
              if (!below) ...[const SizedBox(width: AppSpacing.sm), actions],
            ],
          );
          return below
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    upper,
                    const SizedBox(height: AppSpacing.sm),
                    Text('旧版保存形象', style: badgeStyle),
                    Text('用于$name', style: badgeStyle),
                    const SizedBox(height: AppSpacing.sm),
                    actions,
                  ],
                )
              : upper;
        },
      ),
    );
  }
}
