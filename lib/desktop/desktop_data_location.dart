part of 'desktop_window.dart';

extension _DesktopDataLocation on _PartnerWindowState {
  bool get _needsRecovery =>
      widget.dataStartup != null &&
      !_ready &&
      (_choosing || _upgrade || _error != null || _repairing);

  Widget _withDataStatus(bool wide, Widget body) => Stack(
    fit: StackFit.expand,
    children: [
      Visibility(
        visible: !_relocating && !_needsRecovery,
        maintainState: true,
        child: ExcludeFocus(
          excluding: _relocating || _needsRecovery,
          child: body,
        ),
      ),
      if (_relocating)
        const Scaffold(body: Center(child: Text('正在核对并迁移数据，请保持窗口开启…')))
      else if (_needsRecovery)
        Scaffold(
          body: DesktopWorkspaceSurface(wide: wide, child: _recoveryPage()),
        ),
    ],
  );

  Widget _recoveryPage() => Column(
    children: [
      if (_busy) const LinearProgressIndicator(),
      Expanded(child: _setupPage()),
      if (!_busy && widget.dataStartup != null)
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.lg),
          child: AppButton(
            icon: AppIcons.diagnostics,
            variant: AppButtonVariant.neutralText,
            label: '查看存储诊断',
            onPressed: _showStorageLog,
          ),
        ),
    ],
  );

  Future<void> _showStorageLog() async {
    final report = widget.dataStartup?.diagnostics() ?? '';
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '存储诊断',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('最近的打开、创建与迁移结果。仅记录时间、步骤和结果代码。'),
          const SizedBox(height: AppSpacing.lg),
          SelectableText(report.isEmpty ? '还没有记录' : report),
        ],
      ),
    );
  }

  Future<void> _previewLocation() async {
    final parent = _directory.text.trim();
    _preview = null;
    _upgradePreview = null;
    if (parent.isEmpty) throw const StorageFailure('invalid-path');
    try {
      if (_upgrade) {
        _upgradePreview = await _window!.previewUpgrade(parent);
        _preview = _upgradePreview!.location;
      } else {
        _preview = await _window!.preview(parent);
      }
      widget.dataStartup?.record(StorageStage.preview);
    } on Object catch (error) {
      widget.dataStartup?.record(StorageStage.preview, error);
      if (error is StorageFailure || widget.dataStartup == null) rethrow;
      _window?.disconnect();
      _window = null;
      _choosing = _upgrade = false;
      throw const StorageFailure('connection-lost');
    }
  }

  bool get _unsavedForMove =>
      _dirty ||
      _pending != null ||
      _partnerPage.currentState?.hasDraft == true ||
      _discussionStore.hasDrafts ||
      _personalPage.currentState?.hasDraft == true ||
      _personalPage.currentState?.saving == true ||
      _workPage.currentState?.hasDrafts == true ||
      _workPage.currentState?.saving == true ||
      _nextDraft?.isNotEmpty == true;

  bool get _activeForMove =>
      widget.live?.pending == true || widget.live?.office?.tools.busy == true;

  Future<void> _showDataLocation() async {
    final connection = _window;
    if (connection is! DesktopStorageControl ||
        _busy ||
        !_ready ||
        _confirming) {
      return;
    }
    final storage = connection as DesktopStorageControl;
    final current = storage.dataDirectory;
    final action = await AppCenterDialog.showBuilder<String>(
      context,
      builder: (dialog) => AppCenterDialog(
        formWidth: true,
        title: '数据位置',
        actions: AppDialogActions(
          confirmLabel: '更改位置',
          onConfirm: () => Navigator.pop(dialog, 'choose'),
          onCancel: () => Navigator.pop(dialog),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('对话、待办、笔记和附件保存在这台电脑上。更改位置不会移动工作区的项目文件。'),
            const SizedBox(height: AppSpacing.lg),
            SelectableText(current),
            if (widget.dataStartup != null) ...[
              const SizedBox(height: AppSpacing.md),
              AppButton(
                icon: AppIcons.diagnostics,
                label: '查看存储诊断',
                variant: AppButtonVariant.neutralText,
                onPressed: () => Navigator.pop(dialog, 'log'),
              ),
            ],
          ],
        ),
      ),
    );
    if (!mounted || action == null || connection != _window) return;
    if (action == 'log') return _showStorageLog();
    if (_unsavedForMove || _activeForMove) {
      _update(
        () => _error = _unsavedForMove
            ? '请先保存或处理未完成的草稿，再更改数据位置。'
            : '伙伴还在工作，请等当前工作完成后再更改位置。',
      );
      return;
    }
    final folder = await _selectFolder();
    if (folder == null || !mounted || connection != _window || _busy) return;
    DirectoryPreview? preview;
    await _perform(() async {
      try {
        preview = await storage.previewMove(folder);
        widget.dataStartup?.record(StorageStage.movePreview);
      } on Object catch (error) {
        widget.dataStartup?.record(StorageStage.movePreview, error);
        rethrow;
      }
    });
    if (!mounted || connection != _window || preview == null) return;
    final target = preview!;
    final fits = target.available >= target.peak;
    final approved = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (dialog) => AppCenterDialog(
        formWidth: true,
        title: fits ? '迁移本机数据' : '空间不足',
        actions: AppDialogActions(
          confirmLabel: '开始迁移',
          onConfirm: fits ? () => Navigator.pop(dialog, true) : null,
          onCancel: () => Navigator.pop(dialog, false),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(target.destination),
            const SizedBox(height: AppSpacing.md),
            Text(
              '可用 ${target.available ~/ 1048576} MB，至少需要 ${(target.peak / 1048576).ceil()} MB。',
            ),
            const SizedBox(height: AppSpacing.lg),
            Text(
              fits
                  ? '迁移期间会暂时断开手机。核对副本后自动连接新位置，原目录保留，之后只向新位置写入。'
                  : '请换一个空间充足的文件夹。',
            ),
          ],
        ),
      ),
    );
    if (approved != true || !mounted || _busy || connection != _window) return;
    if (_unsavedForMove || _activeForMove) {
      _update(() => _error = '有新的草稿或正在进行的工作，请处理后重试。');
      return;
    }
    await _moveData(storage, target.destination);
  }

  Future<void> _moveData(DesktopStorageControl storage, String target) async {
    _update(() => _relocating = true);
    try {
      await _perform(() async {
        try {
          await storage.confirmMove();
          widget.dataStartup?.record(StorageStage.move);
        } on Object catch (error) {
          widget.dataStartup?.record(StorageStage.move, error);
          rethrow;
        }
      });
      if (!mounted || _ready) return;
      final message = _error;
      // Always ask the service which root was committed, including on loss of
      // the move receipt. Never recreate the requested target from the UI.
      _resetSetup();
      _items.clear();
      _edit(null, '', '', 0);
      _section = DesktopSection.settings;
      await _connect(reopening: true);
      if (!mounted || !_ready) return;
      final active = (_window as DesktopStorageControl).dataDirectory;
      if (active == target) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('数据已迁移，正在使用新位置。原目录已保留。')));
      } else {
        _update(() => _error = message ?? '未切换到所选位置，请查看当前数据位置。');
      }
    } finally {
      if (mounted) _update(() => _relocating = false);
    }
  }
}
