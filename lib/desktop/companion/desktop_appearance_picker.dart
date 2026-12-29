part of 'desktop_identity.dart';

/// Installed images work offline. A catalog tap downloads only the chosen pack.
class _DressPicker extends StatefulWidget {
  const _DressPicker(this.selected, this.preview, this.confirm, this.cancel);
  final String selected;
  final ValueChanged<String> preview;
  final VoidCallback confirm, cancel;
  @override
  State<_DressPicker> createState() => _DressPickerState();
}

class _DressPickerState extends State<_DressPicker> {
  final _installer = PackInstaller();
  List<PackCatalogEntry> _catalog = const [];
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    if (_installer.hasCatalog) {
      _load();
    }
  }

  @override
  void dispose() {
    _installer.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final catalog = await _installer.fetchCatalog();
      if (catalog == null) {
        throw const FormatException();
      }
      _catalog = catalog.packs;
    } catch (_) {
      _notice = '暂时无法读取商店，仍可选用已安装形象。';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _install(PackCatalogEntry entry) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final result = await _installer.installDescriptor(entry.toDescriptor());
      if (!result.ok) {
        throw const FormatException();
      }
      await DesktopIdentity.reloadImages();
      if (!mounted) {
        return;
      }
      if (!DesktopIdentity._installed.containsKey(entry.packId)) {
        throw const FormatException();
      }
      widget.preview(entry.packId);
    } catch (_) {
      _notice = '形象没有装好，请稍后重试。';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final installed = DesktopIdentity._installed;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_notice != null) DesktopPreferenceNotice(_notice!, error: true),
        if (!_busy && installed.isEmpty && _catalog.isEmpty)
          DesktopPreferenceNotice(
            _installer.hasCatalog ? '还没有安装形象。' : '尚未配置形象商店。本机安装的形象会显示在这里。',
          ),
        for (final item in installed.values)
          ListTile(
            key: ValueKey('desktop.pack.${item.packId}'),
            leading: DesktopIdentity._portrait(item, size: AppSpacing.space12),
            title: Text(item.displayName),
            selected: item.packId == widget.selected,
            trailing: item.packId == widget.selected
                ? const Icon(AppIcons.check)
                : null,
            onTap: _busy ? null : () => widget.preview(item.packId),
          ),
        for (final item in _catalog)
          if (!installed.containsKey(item.packId))
            ListTile(
              title: Text(item.displayName),
              subtitle: Text(
                '下载到本机 · ${(item.zipBytes / 1048576).toStringAsFixed(1)} MB',
              ),
              trailing: const Icon(AppIcons.download),
              onTap: _busy ? null : () => _install(item),
            ),
        const SizedBox(height: AppSpacing.md),
        AppDialogActions(
          cancelLabel: '返回',
          onCancel: widget.cancel,
          cancelEnabled: !_busy,
          confirmLabel: '用这个形象',
          onConfirm: !_busy && installed.containsKey(widget.selected)
              ? widget.confirm
              : null,
        ),
      ],
    );
  }
}
