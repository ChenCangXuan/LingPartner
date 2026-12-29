import 'package:flutter/material.dart';

import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_input.dart';
import 'windows_launch.dart';

final class DesktopWindowSetup extends StatelessWidget {
  const DesktopWindowSetup({
    super.key,
    required this.busy,
    this.error,
    required this.diagnosing,
    required this.showDiagnostic,
    required this.onOpen,
    required this.onDiagnostic,
  });

  final bool busy;
  final String? error;
  final bool diagnosing;
  final bool showDiagnostic;
  final VoidCallback onOpen;
  final VoidCallback onDiagnostic;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.xxl),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  error == null ? '灵伙伴' : '暂时无法打开本机数据',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: AppSpacing.md),
                Text(error ?? '打开本机资料后，可以查看交办、记录和设备设置。'),
                const SizedBox(height: AppSpacing.xl),
                AppButton(
                  label: error == null ? '打开本机资料' : '重新连接',
                  onPressed: busy || diagnosing ? null : onOpen,
                ),
                if (showDiagnostic) ...[
                  const SizedBox(height: AppSpacing.sm),
                  AppButton(
                    variant: AppButtonVariant.text,
                    label: diagnosing ? '正在检查…' : '开发诊断',
                    onPressed: busy || diagnosing ? null : onDiagnostic,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

final class DesktopNewNote extends StatelessWidget {
  const DesktopNewNote({super.key, required this.busy, required this.onCreate});

  final bool busy;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) => Center(
    child: AppButton(
      icon: AppIcons.add,
      label: '新建笔记',
      onPressed: busy ? null : onCreate,
    ),
  );
}

final class DesktopDirectorySetup extends StatelessWidget {
  const DesktopDirectorySetup({
    super.key,
    required this.directory,
    required this.busy,
    this.error,
    required this.upgrade,
    required this.preview,
    required this.upgradePreview,
    required this.onChanged,
    required this.onPick,
    required this.onPreview,
    required this.onConfirm,
    required this.onDefer,
  });

  final TextEditingController directory;
  final bool busy;
  final String? error;
  final bool upgrade;
  final DirectoryPreview? preview;
  final UpgradePreview? upgradePreview;
  final VoidCallback onChanged;
  final VoidCallback onPick;
  final VoidCallback onPreview;
  final VoidCallback onConfirm;
  final VoidCallback? onDefer;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.xxl),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              upgrade ? '将笔记升级到新目录' : '选择数据位置',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              upgrade
                  ? '请选择另一个已有文件夹。升级只在新副本中进行，核对无误后才会使用新目录。原目录完整保留。'
                  : '请选择一个已有的本机文件夹。灵伙伴会在这里保存对话、待办、笔记和附件。工作区项目仍放在原处。',
            ),
            const SizedBox(height: AppSpacing.lg),
            if (error != null) ...[
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            AppInput(
              controller: directory,
              enabled: !busy,
              onChanged: (_) => onChanged(),
              onSubmitted: (_) {
                if (!busy) onPreview();
              },
              label: '保存到',
              hint: '选择文件夹或输入完整路径',
            ),
            const SizedBox(height: AppSpacing.md),
            AppButton(
              icon: AppIcons.folderOpen,
              label: preview == null ? '选择文件夹' : '换个文件夹',
              variant: AppButtonVariant.neutral,
              onPressed: busy ? null : onPick,
            ),
            const SizedBox(height: AppSpacing.lg),
            if (preview case final location?) ...[
              if (upgradePreview case final info?)
                Text(
                  '共 ${info.count} 条记录 · 从第 ${info.from} 版升级到第 ${info.to} 版',
                ),
              SelectableText(location.destination),
              const SizedBox(height: AppSpacing.sm),
              Text(
                '可用 ${location.available ~/ 1048576} MB，至少需要 ${(location.peak / 1048576).ceil()} MB。',
              ),
              const SizedBox(height: AppSpacing.lg),
              AppButton(
                label: upgrade ? '确认升级副本' : '确认创建',
                onPressed: busy || location.available < location.peak
                    ? null
                    : onConfirm,
              ),
            ] else
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: directory,
                builder: (_, value, child) => value.text.trim().isEmpty
                    ? const SizedBox.shrink()
                    : AppButton(
                        label: '预览位置与空间',
                        onPressed: busy ? null : onPreview,
                      ),
              ),
            if (onDefer case final defer?)
              AppButton(
                variant: AppButtonVariant.neutralText,
                label: '暂不升级',
                onPressed: busy ? null : defer,
              ),
          ],
        ),
      ),
    ),
  );
}
