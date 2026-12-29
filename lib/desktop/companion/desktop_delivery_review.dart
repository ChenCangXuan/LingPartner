import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_loading_state.dart';
import '../local_rpc_types.dart' show LocalRpcError;
import 'desktop_selected_delivery_files.dart';

typedef DesktopReviewRequest = Future<String> Function(
  DesktopSelectedFiles selection,
  int revision,
);

const _disclosure = '复核会将本版要求、文件名和正文发给当前对话模型，只读核对，不会自动采纳。';
const _limitMessage =
    '伙伴复核仅支持合计不超过 24 KiB 的 .md、.markdown 或 .txt 文稿。其他资料仍可正常采纳。';
const _failureMessage = '暂时无法完成复核，请稍后重试。';
const _loadingMessage = '正在复核本版要求与所选文件…';

class DesktopDeliveryReview extends StatefulWidget {
  const DesktopDeliveryReview({
    super.key,
    required this.review,
    required this.selection,
    required this.revision,
    this.enabled = true,
  });

  final DesktopReviewRequest review;
  final DesktopSelectedFiles selection;
  final int revision;
  final bool enabled;

  @override
  State<DesktopDeliveryReview> createState() => _DesktopDeliveryReviewState();
}

class _DesktopDeliveryReviewState extends State<DesktopDeliveryReview> {
  String? _opinion;
  String? _failureText;
  bool _reviewing = false;
  int _generation = 0;

  bool get _supported => widget.selection.canReview;

  @override
  void didUpdateWidget(covariant DesktopDeliveryReview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.selection, widget.selection) ||
        oldWidget.revision != widget.revision) {
      _generation++;
      _opinion = null;
      _failureText = null;
      _reviewing = false;
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  bool _isCurrent(
    int generation,
    DesktopSelectedFiles selection,
    int revision,
  ) =>
      mounted &&
      generation == _generation &&
      identical(selection, widget.selection) &&
      revision == widget.revision;

  Future<void> _runReview() async {
    if (_reviewing || !widget.enabled || !_supported) return;
    final generation = ++_generation;
    final selection = widget.selection;
    final revision = widget.revision;
    setState(() {
      _reviewing = true;
      _failureText = null;
      _opinion = null;
    });
    try {
      final reply = (await widget.review(selection, revision)).trim();
      if (!_isCurrent(generation, selection, revision)) return;
      setState(() {
        _reviewing = false;
        if (reply.isEmpty) {
          _failureText = _failureMessage;
        } else {
          _opinion = reply;
        }
      });
    } on Object catch (error) {
      if (!_isCurrent(generation, selection, revision)) return;
      setState(() {
        _reviewing = false;
        _failureText = switch (error) {
          DesktopSelectionIssue() => error.message,
          LocalRpcError.conflict => '事项或文件有变化，请重新选择后复核。',
          _ => _failureMessage,
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme;
    final ink = context.tokenColors;
    if (!_supported) {
      return Text(
        _limitMessage,
        style: style.bodySmall?.copyWith(
          color: ink.textSecondary,
          height: AppSpacing.textLineHeightCompact,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!_reviewing && _opinion == null) ...[
          Text(
            _disclosure,
            style: style.bodySmall?.copyWith(color: ink.textSecondary),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (_reviewing)
          const AppLoadingState(message: _loadingMessage)
        else if (_failureText != null)
          _failure(context)
        else if (_opinion case final opinion?)
          _result(context, opinion)
        else
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: AppButton(
              label: '请伙伴复核',
              size: AppButtonSize.small,
              variant: AppButtonVariant.secondary,
              onPressed: widget.enabled ? _runReview : null,
            ),
          ),
      ],
    );
  }

  Widget _failure(BuildContext context) {
    final style = context.textTheme;
    final ink = context.tokenColors;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: ink.surfaceSunken,
        borderRadius: BorderRadius.circular(context.shape.radiusLg),
        border: Border.all(color: ink.dividerSubtle),
      ),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text(
                _failureText!,
                style: style.bodySmall?.copyWith(
                  color: ink.statusError,
                  height: AppSpacing.textLineHeightCompact,
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          AppButton(
            label: '重试',
            size: AppButtonSize.small,
            variant: AppButtonVariant.secondary,
            onPressed: widget.enabled ? _runReview : null,
          ),
        ],
      ),
    );
  }

  Widget _result(BuildContext context, String opinion) {
    final style = context.textTheme;
    final ink = context.tokenColors;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: ink.surfaceSunken,
        borderRadius: BorderRadius.circular(context.shape.radiusLg),
        border: Border.all(color: ink.dividerSubtle),
      ),
      child: Semantics(
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('核对意见', style: style.titleSmall),
            const SizedBox(height: AppSpacing.xs),
            SelectableText(opinion, style: style.bodyMedium),
          ],
        ),
      ),
    );
  }
}
