import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../desktop_detail_frame.dart';
import '../executors/work_tool_port.dart';
import 'desktop_tool_conversation.dart';

Future<bool> confirmDesktopResume(
  BuildContext context, {
  required String title,
  required String directory,
  required String? model,
  required String? provider,
  required bool writable,
  String? workTitle,
  bool alreadyLinked = false,
  String? modelProvider,
}) async {
  final accepted = await AppCenterDialog.showBuilder<bool>(
    context,
    builder: (dialog) => AppCenterDialog(
      key: const ValueKey<String>('desktop.resume.sheet'),
      title: _text(title) ?? '原会话',
      subtitle: '确认这次在原会话中继续',
      actions: AppDialogActions(
        confirmLabel: '继续此会话',
        confirmKey: const ValueKey<String>('desktop.resume.confirm'),
        onConfirm: () => Navigator.of(dialog).pop(true),
        cancelKey: const ValueKey<String>('desktop.resume.cancel'),
        onCancel: () => Navigator.of(dialog).pop(false),
      ),
      child: _ResumeReview(
        directory: _text(directory) ?? '未提供目录',
        model: _text(model),
        provider: _text(provider),
        modelProvider: _text(modelProvider),
        writable: writable,
        workTitle: _text(workTitle),
        alreadyLinked: alreadyLinked,
      ),
    ),
  );
  return accepted ?? false;
}

class DesktopResumedConversation extends StatelessWidget {
  const DesktopResumedConversation({
    super.key,
    required this.port,
    required this.title,
    required this.directoryLabel,
    required this.model,
    required this.writable,
    required this.onBack,
    this.onAssociate,
    this.backLabel = '返回会话列表',
  });

  final WorkToolPort port;
  final String title;
  final String directoryLabel;
  final String model;
  final bool writable;
  final VoidCallback onBack;
  final VoidCallback? onAssociate;
  final String backLabel;

  @override
  Widget build(BuildContext context) {
    final caption = [
      '目录 ${_text(directoryLabel) ?? '未提供目录'}',
      '模型 ${_text(model) ?? '未核实'}',
      writable ? '可写' : '只读',
    ].join(' · ');
    return DesktopDetailFrame(
      header: DesktopDetailHeader(
        title: _text(title) ?? '原会话',
        titleKey: const ValueKey<String>('desktop.resume.title'),
        leading: IconButton(
          key: const ValueKey<String>('desktop.resume.back'),
          tooltip: backLabel,
          icon: const Icon(AppIcons.chevronLeft, size: AppIconSize.lg),
          onPressed: onBack,
        ),
        caption: Text(
          caption,
          key: const ValueKey<String>('desktop.resume.caption'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (onAssociate != null)
            AppButton(
              key: const ValueKey<String>('desktop.resume.associate'),
              label: '关联交办',
              icon: AppIcons.link,
              width: AppButtonWidth.hug,
              size: AppButtonSize.small,
              variant: AppButtonVariant.neutral,
              onPressed: onAssociate,
            ),
        ],
      ),
      child: DesktopToolConversation(port: port, name: 'Codex'),
    );
  }
}

class _ResumeReview extends StatelessWidget {
  const _ResumeReview({
    required this.directory,
    required this.model,
    required this.provider,
    required this.modelProvider,
    required this.writable,
    required this.workTitle,
    required this.alreadyLinked,
  });

  final String directory;
  final String? model;
  final String? provider;
  final String? modelProvider;
  final bool writable;
  final String? workTitle;
  final bool alreadyLinked;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final colors = context.tokenColors;
    final tool = _toolName(provider);
    final valueStyle = type.bodyMedium?.copyWith(
      color: colors.textPrimary,
      fontWeight: FontWeight.w500,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (workTitle case final targetWork?) ...[
          Text(
            alreadyLinked ? '已关联的交办' : '将关联到这件工作',
            style: type.titleSmall?.copyWith(color: colors.textPrimary),
          ),
          const SizedBox(height: AppSpacing.sm),
          SelectableText(
            targetWork,
            key: const ValueKey<String>('desktop.resume.work'),
            style: type.bodyLarge?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: AppSpacing.lg),
        ],
        Text(
          '工作目录',
          style: type.titleSmall?.copyWith(color: colors.textPrimary),
        ),
        const SizedBox(height: AppSpacing.sm),
        SelectableText(
          directory,
          key: const ValueKey<String>('desktop.resume.directory'),
          style: type.bodyMedium?.copyWith(color: colors.textPrimary),
        ),
        const SizedBox(height: AppSpacing.lg),
        if (tool != null) ...[
          _ResumeFact(
            label: '工具',
            child: Text(
              tool,
              key: const ValueKey<String>('desktop.resume.provider'),
              style: valueStyle,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (modelProvider case final name?) ...[
          _ResumeFact(
            label: '供应方',
            child: SelectableText(name, style: valueStyle),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        _ResumeFact(
          label: '模型',
          child: model == null
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '未核实',
                      key: const ValueKey<String>('desktop.resume.model'),
                      style: valueStyle?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      '继续后先由${tool ?? '原工具'}核实实际模型，进入会话后可在输入前核对。',
                      key: const ValueKey<String>('desktop.resume.model-note'),
                      style: type.bodySmall?.copyWith(
                        color: colors.textSecondary,
                      ),
                    ),
                  ],
                )
              : SelectableText(
                  model!,
                  key: const ValueKey<String>('desktop.resume.model'),
                  style: valueStyle,
                ),
        ),
        const SizedBox(height: AppSpacing.sm),
        _ResumeFact(
          label: '本次权限',
          child: Text(
            writable ? '可写' : '只读',
            key: const ValueKey<String>('desktop.resume.permission'),
            style: valueStyle?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        Container(
          key: const ValueKey<String>('desktop.resume.notice'),
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: colors.surfaceSunken,
            borderRadius: BorderRadius.circular(context.shape.radiusMd),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                AppIcons.lock,
                size: AppIconSize.md,
                color: colors.textSecondary,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  writable
                      ? '继续本身不会发送消息，也不代表允许修改文件。请在输入前核对实际模型和操作范围。'
                      : '继续不会发送消息。此次只能读取文件，不能修改。',
                  style: type.bodySmall?.copyWith(color: colors.textSecondary),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ResumeFact extends StatelessWidget {
  const _ResumeFact({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: AppSpacing.space16 + AppSpacing.xl,
          child: Text(
            label,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: context.tokenColors.textSecondary),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(child: child),
      ],
    );
  }
}

String? _text(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String? _toolName(String? provider) => switch (provider?.trim().toLowerCase()) {
  'codex' => 'Codex',
  'agy' || 'antigravity' => 'Antigravity',
  'dsh' => 'DSH',
  _ => null,
};
