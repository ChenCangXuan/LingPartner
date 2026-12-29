import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/logging/app_logger.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../services/app_update_service.dart';
import '../../../services/update/update_state_manager.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../../../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/smooth_corner.dart';
enum _UpdateState {
  available,
  downloading,
  ready,
  error,
  noPermission,
  installing,
}

class UpdateDialog extends StatefulWidget {
  final UpdateStateManager manager;
  final UpdateInfo updateInfo;

  const UpdateDialog({
    super.key,
    required this.manager,
    required this.updateInfo,
  });

  static Future<void> show(
    BuildContext context, {
    required UpdateStateManager manager,
    required UpdateInfo updateInfo,
  }) {
    return AppCenterDialog.showBuilder<void>(
      context,
      builder: (BuildContext ctx) =>
          UpdateDialog(manager: manager, updateInfo: updateInfo),
    );
  }

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog>
    with WidgetsBindingObserver {
  _UpdateState _state = _UpdateState.available;
  double _progress = 0;
  String? _downloadedPath;
  String? _errorMessage;
  late final VoidCallback _stateListener;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _stateListener = () {
      if (!mounted) return;
      final s = widget.manager.state;
      setState(() {
        switch (s.stage) {
          case UpdateStage.idle:
            _state = _UpdateState.available;
            _errorMessage = s.error;
            break;
          case UpdateStage.downloading:
            _state = _UpdateState.downloading;
            _progress = s.progress;
            break;
          case UpdateStage.ready:
            if (s.error != null && s.error!.contains('安装权限')) {
              _state = _UpdateState.noPermission;
            } else {
              _state = _UpdateState.ready;
            }
            _downloadedPath = s.apkPath;
            _progress = 1.0;
            break;
          case UpdateStage.installing:
            _state = _UpdateState.installing;
            break;
          case UpdateStage.checking:
            _state = _UpdateState.downloading;
            break;
        }
      });
    };
    widget.manager.stateNotifier.addListener(_stateListener);
    // 初始时若 manager 已有进度，立即同步
    if (widget.manager.state.stage == UpdateStage.downloading) {
      _state = _UpdateState.downloading;
      _progress = widget.manager.state.progress;
    } else if (widget.manager.state.stage == UpdateStage.ready) {
      _state = _UpdateState.ready;
      _downloadedPath = widget.manager.state.apkPath;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _state == _UpdateState.noPermission) {
      _checkInstallPermissionWithRetry();
    }
  }

  Future<void> _checkInstallPermissionWithRetry() async {
    final service = widget.manager.appUpdateService;
    const maxRetries = 6;
    for (var i = 0; i < maxRetries; i++) {
      if (i > 0) {
        await Future.delayed(const Duration(milliseconds: 400));
      }
      if (!mounted) return;
      final canInstall = await service.canRequestInstall();
      if (canInstall) {
        if (mounted) {
          setState(() {
            _state = _UpdateState.ready;
          });
          await _installApk();
        }
        return;
      }
    }
  }

  @override
  void dispose() {
    widget.manager.stateNotifier.removeListener(_stateListener);
    WidgetsBinding.instance.removeObserver(this);
    // 不再 cancel 下载，由 UpdateStateManager 持有
    super.dispose();
  }

  Future<void> _startDownload() async {
    AppLogger.instance.i(
      '更新对话框: 用户点击"立即更新"，开始下载 v${widget.updateInfo.version}',
      tag: LogTag.update,
    );
    setState(() {
      _state = _UpdateState.downloading;
      _progress = 0;
      _errorMessage = null;
    });
    final path = await widget.manager.startDownload(
      source: UpdateSource.manual,
      info: widget.updateInfo,
    );
    if (!mounted) return;
    if (path == null) {
      AppLogger.instance.w('更新对话框: 下载失败', tag: LogTag.update);
      setState(() {
        _state = _UpdateState.error;
        _errorMessage = widget.manager.state.error ?? '下载失败，请重试';
      });
      return;
    }
    _downloadedPath = path;
    await _installApk();
  }

  Future<void> _installApk() async {
    if (_downloadedPath == null) return;
    AppLogger.instance.i('更新对话框: 用户点击"安装"', tag: LogTag.update);
    final ok = await widget.manager.startInstall(
      info: widget.updateInfo,
      apkPath: _downloadedPath!,
    );
    if (!mounted) return;
    if (!ok) {
      final err = widget.manager.state.error;
      if (err != null && err.contains('安装权限')) {
        setState(() => _state = _UpdateState.noPermission);
      }
    }
  }

  void _cancelDownload() {
    AppLogger.instance.i('更新对话框: 用户取消下载', tag: LogTag.update);
    if (widget.manager.state.source == UpdateSource.manual) {
      widget.manager.cancelDownload();
    } else {
      // auto 源不允许取消
      setState(() {
        _state = _UpdateState.downloading;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCenterDialog(
      // 标题只写版本号；构建号放副标题，避免「v1.2.3 (45)」在窄屏折行时把
      // 括号与数字拆到两行。
      title: '发现新版本 v${widget.updateInfo.version}',
      subtitle: '构建号 ${widget.updateInfo.buildNumber}',
      maxHeightFraction: AppCenterDialog.heightDetail,
      // 动作区固定在卡片底部：更新内容再长，按钮也不会被顶出可视区。
      actions: Row(
        children: <Widget>[
          Expanded(
            child: AppButton(
              // 退路动作走中性层：不推进任何事（契约 08 §8.12b.1）。
              variant: AppButtonVariant.neutral,
              size: AppButtonSize.medium,
              width: AppButtonWidth.fill,
              corner: AppButtonCorner.dialog,
              label: _state == _UpdateState.downloading
                  ? (widget.manager.state.source == UpdateSource.auto
                        ? '后台下载'
                        : '取消')
                  : '稍后',
              onPressed: () {
                if (_state == _UpdateState.downloading) {
                  if (widget.manager.state.source == UpdateSource.manual) {
                    _cancelDownload();
                  } else {
                    Navigator.of(context).pop();
                  }
                } else {
                  Navigator.of(context).pop();
                }
              },
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(child: _buildPrimaryButton()),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.updateInfo.changelog.isNotEmpty) ...<Widget>[
            // 更新说明自带标题（`## 本次更新内容`），这里不再叠一层小标题，
            // 否则同屏出现两个意思一样的标题。
            partnerRichMarkdownText(
              context,
              widget.updateInfo.changelog,
              style: context.textTheme.bodyMedium,
            ),
          ],
          if (_state == _UpdateState.downloading) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            ClipSmoothRect(
              borderRadius: BorderRadius.circular(context.shape.pill),
              child: LinearProgressIndicator(
                value: _progress > 0 ? _progress : null,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              '提示：可关闭此窗口，下载会在后台继续。完成后会有通知提醒。',
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              _progress > 0
                  ? '${(_progress * 100).toStringAsFixed(0)}%'
                  : '下载中',
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textTertiary,
              ),
            ),
          ],
          if (_state == _UpdateState.error) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Text(
              _errorMessage ?? '出了点问题，请稍后重试',
              style: context.textTheme.bodyMedium?.copyWith(
                color: SemanticColors.statusErrorFgOf(context),
              ),
            ),
          ],
          if (_state == _UpdateState.noPermission) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Text(
              '需要授予安装权限，请在系统设置中允许安装未知来源应用',
              style: context.textTheme.bodyMedium?.copyWith(
                color: SemanticColors.statusErrorFgOf(context),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPrimaryButton() {
    switch (_state) {
      case _UpdateState.available:
      case _UpdateState.error:
        return AppButton(
          variant: AppButtonVariant.primary,
          size: AppButtonSize.medium,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          label: '立即更新',
          onPressed: _startDownload,
        );
      case _UpdateState.downloading:
        return const AppButton(
          variant: AppButtonVariant.primary,
          size: AppButtonSize.medium,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          label: '下载中',
          onPressed: null,
        );
      case _UpdateState.ready:
        return AppButton(
          variant: AppButtonVariant.primary,
          size: AppButtonSize.medium,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          label: '安装',
          onPressed: _installApk,
        );
      case _UpdateState.noPermission:
        return AppButton(
          variant: AppButtonVariant.primary,
          size: AppButtonSize.medium,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          label: '去设置',
          onPressed: () async {
            await widget.manager.appUpdateService.requestInstallPermission();
          },
        );
      case _UpdateState.installing:
        return const AppButton(
          variant: AppButtonVariant.primary,
          size: AppButtonSize.medium,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          label: '安装中',
          onPressed: null,
        );
    }
  }
}
