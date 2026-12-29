part of '../desktop_window.dart';

enum _LocationAction { pick, create }

extension _DesktopSetup on _PartnerWindowState {
  bool get _inConversation =>
      _section == DesktopSection.partner &&
      !_confirming &&
      ModalRoute.of(context)?.isCurrent == true;

  Future<void> _connect({bool create = false, bool reopening = false}) {
    if (_busy) return Future<void>.value();
    _repairing = _needsRecovery;
    final opening = _opening = _openStorage(create, reopening);
    return opening.whenComplete(() {
      if (_opening == opening) {
        _opening = null;
        if (mounted && _repairing) _update(() => _repairing = false);
      }
    });
  }

  Future<void> _openStorage(bool create, bool reopening) async {
    Future<void>? attached;
    await _perform(() async {
      final DesktopNotesConnection connection;
      try {
        connection = _window ??=
            await (widget.connect?.call() ?? WindowsLaunch.connect());
      } on Object catch (error) {
        widget.dataStartup?.record(StorageStage.open, error);
        rethrow;
      }
      if (!mounted) {
        connection.disconnect();
        return;
      }
      final startup = widget.dataStartup;
      var stage = create
          ? (_upgrade ? StorageStage.upgrade : StorageStage.create)
          : StorageStage.open;
      try {
        if (create && _upgrade) {
          if (_upgradePreview == null) return;
          await connection.confirmUpgrade();
          _preview = null;
          _upgradePreview = null;
          _upgrade = false;
          _choosing = false;
          _choosing = !await connection.open();
        } else {
          _choosing = !await connection.open(create: create);
        }
        if ((reopening || _hadStorage) && _choosing && startup != null) {
          _choosing = false;
          throw const StorageFailure('wrong-root');
        }
        if (!create && _choosing && startup != null) {
          stage = StorageStage.initialize;
          await startup.initialize(connection);
          _choosing = false;
        }
        if (!_choosing) {
          _hadStorage = true;
          startup?.record(reopening ? StorageStage.reconnect : stage);
        }
      } on Object catch (problem) {
        startup?.record(stage, problem);
        if (problem is! StorageFailure &&
            startup != null &&
            !connection.ready) {
          connection.disconnect();
          _window = null;
          _choosing = false;
          throw const StorageFailure('connection-lost');
        }
        rethrow;
      }
      if (!mounted) return;
      _afterShellConnected();
      if (!_choosing && widget.live != null) {
        attached = widget.live!.attach(connection);
        if (_returnAfterSetup) {
          _section = DesktopSection.partner;
          _returnAfterSetup = false;
        }
      }
      if (!_choosing && _section == DesktopSection.notes) await _list();
    });
    // Navigation stays available while the conversation loads. Only the
    // sender needs to wait for the saved profile, model and chat version.
    await attached;
  }

  Future<void> _setupFirstSend(DesktopNotesConnection connection) async {
    final parentContext = context;
    var approved = false;
    await _perform(() async {
      DirectoryPreview? preview;
      while (mounted && connection == _window && _inConversation) {
        if (!parentContext.mounted) return;
        final action = await _locationDialog(parentContext, preview);
        if (!mounted ||
            action == null ||
            connection != _window ||
            !_inConversation) {
          return;
        }
        if (action == _LocationAction.create) {
          approved = preview != null && preview.available >= preview.peak;
          return;
        }
        final folder = await _selectFolder();
        if (!mounted ||
            connection != _window ||
            folder == null ||
            folder.trim().isEmpty) {
          return;
        }
        // The service binds creation to the last preview on this connection.
        // A previous preview in Settings must no longer offer confirmation.
        _preview = null;
        preview = await connection.preview(folder);
        if (preview.destination.trim().isEmpty || preview.peak < 0) {
          throw const StorageFailure('path-unusable');
        }
      }
    });
    if (!mounted ||
        !approved ||
        !_inConversation ||
        _window != connection ||
        !_choosing ||
        _upgrade ||
        _ready) {
      throw DesktopSendNotice(_error ?? '没有创建资料目录，草稿已保留。');
    }
    await _connect(create: true);
    if (!_ready || _error != null) {
      throw DesktopSendNotice(_error ?? '未能打开本机资料，草稿已保留。');
    }
  }
}

Future<_LocationAction?> _locationDialog(
  BuildContext context,
  DirectoryPreview? preview,
) => AppCenterDialog.showBuilder<_LocationAction>(
  context,
  builder: (dialog) {
    final enough = preview == null || preview.available >= preview.peak;
    void finish([_LocationAction? action]) {
      if (ModalRoute.of(dialog)?.isCurrent == true) {
        Navigator.of(dialog).pop(action);
      }
    }

    return AppCenterDialog(
      formWidth: true,
      title: preview == null ? '选择本机资料位置' : '确认本机资料位置',
      actions: AppDialogActions(
        confirmLabel: preview == null ? '选择文件夹' : '确认创建并继续',
        onConfirm: !enough
            ? null
            : () => finish(
                preview == null ? _LocationAction.pick : _LocationAction.create,
              ),
        onCancel: () => finish(),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (preview == null)
            const Text('请选择一个已有文件夹。灵伙伴会在里面新建专用目录，保存对话、交办和笔记。')
          else ...[
            const Text('将在这里创建资料目录'),
            const SizedBox(height: AppSpacing.sm),
            SelectableText(preview.destination),
            const SizedBox(height: AppSpacing.sm),
            Text(
              '可用 ${preview.available ~/ 1048576} MB，至少需要 ${(preview.peak / 1048576).ceil()} MB。',
            ),
            if (!enough) const Text('空间不足，请换一个文件夹。'),
            AppButton(
              label: '换个文件夹',
              variant: AppButtonVariant.neutralText,
              onPressed: () => finish(_LocationAction.pick),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          const Text('确认位置并连接模型后，刚才的消息会自动发送。'),
        ],
      ),
    );
  },
);
