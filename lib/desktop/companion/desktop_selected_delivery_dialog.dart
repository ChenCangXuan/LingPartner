import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_loading_state.dart';
import '../desktop_file_browser.dart';
import '../local_rpc_types.dart';
import 'desktop_delivery_review.dart';
import 'desktop_results.dart' show previewDesktopSelection;
import 'desktop_selected_delivery_files.dart';

export 'desktop_delivery_review.dart' show DesktopReviewRequest;

/// 入口传入同一次 work.read 的 workId、version 和完整 text。
Future<bool> selectDesktopDelivery(
  BuildContext context, {
  required String workId,
  required int version,
  required String requestText,
  required Future<RpcValues> Function(String, RpcValues) request,
  DesktopReviewRequest? review,
}) async {
  final paths = await DesktopFileBrowser.choose(
    context,
    DesktopPickMode.attachments,
  );
  if (paths.isEmpty || !context.mounted) return false;
  return await AppCenterDialog.showBuilder<bool>(
        context,
        barrierDismissible: false,
        builder: (_) => _Review(
          workId: workId,
          version: version,
          requestText: requestText,
          request: request,
          review: review,
          paths: paths,
        ),
      ) ??
      false;
}

class _Review extends StatefulWidget {
  const _Review({
    required this.workId,
    required this.version,
    required this.requestText,
    required this.request,
    required this.review,
    required this.paths,
  });

  final String workId, requestText;
  final int version;
  final Future<RpcValues> Function(String, RpcValues) request;
  final DesktopReviewRequest? review;
  final List<String> paths;

  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> {
  late List<String> _paths;
  DesktopSelectedFiles? _selection;
  int? _revision;
  String? _issue;
  bool _checking = true;
  bool _saving = false;
  bool _cancelled = false;
  int _percent = 0;

  @override
  void initState() {
    super.initState();
    _inspect(widget.paths);
  }

  Future<void> _inspect(List<String> paths) async {
    _paths = paths;
    try {
      // version 是写入条件。用户看到的版次来自 rev，暂停和恢复也会改变 version。
      final current = await widget.request('work.read', {
        'workId': widget.workId,
      });
      if (!mounted) return;
      if (current['workId'] != widget.workId ||
          current['version'] != widget.version ||
          current['text'] != widget.requestText ||
          current['rev'] is! int ||
          current['stage'] != 'open' ||
          current['phase'] != 'active' ||
          current['blocked'] == true ||
          current['stopped'] == true ||
          current['missing'] != 1) {
        throw LocalRpcError.conflict;
      }
      _revision = current['rev'] as int;
      _selection = await DesktopSelectedFiles.inspect(
        paths,
        widget.requestText,
      );
    } catch (error) {
      _issue = _message(error);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _reselect() async {
    final paths = await DesktopFileBrowser.choose(
      context,
      DesktopPickMode.attachments,
    );
    if (!mounted || paths.isEmpty) return;
    setState(() {
      _selection = null;
      _issue = null;
      _revision = null;
      _checking = true;
    });
    await _inspect(paths);
  }

  bool _active() => mounted && !_cancelled;

  Future<void> _adopt() async {
    final selection = _selection;
    if (_saving || selection == null || _issue != null) return;
    setState(() {
      _saving = true;
      _percent = 0;
    });
    try {
      await selection.adopt(
        workId: widget.workId,
        version: widget.version,
        revision: _revision!,
        request: widget.request,
        active: _active,
        progress: (sent, total) {
          if (!_active()) return;
          final percent = sent * 100 ~/ total;
          if (_percent != percent) setState(() => _percent = percent);
        },
      );
      if (mounted && !_cancelled) Navigator.of(context).pop(true);
    } catch (error) {
      if (!_active()) return;
      setState(() {
        _issue = _message(error);
        _saving = false;
      });
    }
  }

  String _message(Object error) => switch (error) {
    DesktopSelectionIssue() => error.message,
    LocalRpcError.conflict => '事项或文件已变化，请重新打开事项并核对本版要求。',
    LocalRpcError.invalidParams => '文件未通过核对，请检查格式、正文和表格内容后重选。',
    FileSystemException() => '无法读取所选文件，请检查文件是否仍在原处。',
    _ when _saving && _percent == 100 => '暂时无法确认采纳结果，请先回到事项查看成果。',
    _ => '暂时无法核对这些文件，请检查本机连接后重试。',
  };

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme;
    final ink = context.tokenColors;
    final selection = _selection;
    final revision = _revision;
    final finishing = _saving && _percent == 100;
    return PopScope<bool>(
      canPop: !_saving,
      child: AppCenterDialog(
        title: '确认本版成果',
        showClose: false,
        maxHeightFraction: AppCenterDialog.heightTall,
        actions: AppDialogActions(
          confirmLabel: '采纳为本版成果',
          confirmLoading: _saving,
          confirmLoadingLabel: finishing ? '正在核验' : '正在存入 $_percent%',
          onConfirm: _checking || _saving || _issue != null ? null : _adopt,
          cancelEnabled: !finishing,
          onCancel: () {
            if (_saving && _percent == 100) return;
            _cancelled = true;
            Navigator.of(context).pop(false);
          },
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_issue case final message?) ...[
              Semantics(
                liveRegion: true,
                child: Text(
                  message,
                  style: style.bodyMedium?.copyWith(color: ink.statusError),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            Row(
              children: [
                Expanded(child: Text('本版要求', style: style.titleSmall)),
                if (revision != null)
                  Text(
                    '第 $revision 版',
                    style: style.bodySmall?.copyWith(color: ink.textSecondary),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            SelectableText(widget.requestText, style: style.bodyMedium),
            const SizedBox(height: AppSpacing.md),
            if (_checking)
              const AppLoadingState(message: '正在核对所选文件…')
            else if (revision != null) ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '共 ${_paths.length} 份',
                      style: style.titleSmall,
                    ),
                  ),
                  if (!_saving)
                    AppButton(
                      label: '重新选择',
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.neutralText,
                      onPressed: _reselect,
                    ),
                ],
              ),
              if (selection == null)
                Text(
                  _paths.take(8).map(p.basename).join('、'),
                  style: style.bodyMedium,
                )
              else ...[
                for (final (index, file) in selection.files.indexed)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Tooltip(
                            message: _paths[index],
                            child: Text(file.name, style: style.bodyMedium),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Text(
                          _size(file.size),
                          style: style.bodySmall?.copyWith(
                            color: ink.textSecondary,
                          ),
                        ),
                        if (file.previewable && !_saving) ...[
                          const SizedBox(width: AppSpacing.sm),
                          AppButton(
                            key: ValueKey(('selected.preview', index)),
                            label: '预览',
                            variant: AppButtonVariant.neutralText,
                            size: AppButtonSize.small,
                            onPressed: () {
                              final ext = p.extension(file.name).toLowerCase();
                              previewDesktopSelection(
                                context,
                                name: file.name,
                                text: selection.preview(index),
                                workbook: ext == '.xlsx',
                                markdown: ext == '.md' || ext == '.markdown',
                              );
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                const SizedBox(height: AppSpacing.md),
                if (selection.files.any((file) => !file.previewable))
                  Text(
                    '仅 Excel 工作簿（.xlsx）、Markdown 和纯文本可在这里预览。其他文件可另存后打开。',
                    style: style.bodySmall?.copyWith(color: ink.textSecondary),
                  ),
                if (widget.review != null || selection.canReview) ...[
                  DesktopDeliveryReview(
                    key: ObjectKey(selection),
                    review:
                        widget.review ??
                        (files, rev) => files.review(
                          workId: widget.workId,
                          version: widget.version,
                          revision: rev,
                          request: widget.request,
                          active: () =>
                              _active() &&
                              !_saving &&
                              identical(_selection, files),
                        ),
                    selection: selection,
                    revision: revision,
                    enabled: !_saving,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                Text(
                  '采纳会将副本存入这件事并标记完成。原件不变，发送到手机需另选。',
                  style: style.bodySmall?.copyWith(color: ink.textSecondary),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

String _size(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
