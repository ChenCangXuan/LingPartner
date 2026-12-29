import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../desktop_works_page.dart';
import '../local_rpc.dart';

const double _compactWindowMaxWidth = 800;
const double _compactWindowMaxHeight = 600;
const _currentRequirementToggleKey = ValueKey<String>(
  'desktop.phone-revision.current-requirement-toggle',
);
const _currentRequirementScrollKey = ValueKey<String>(
  'desktop.phone-revision.current-requirement-scroll',
);

/// Reviewing a pending phone request never edits the existing draft. The
/// final decision contains only the immutable proposal reference and hash.
Future<String?> reviewDesktopPhoneInbox(
  BuildContext context,
  DesktopWorkCall request,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  void notice(String message) {
    if (messenger != null && messenger.mounted) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  try {
    final item = await request('phone.pending', {'cursor': 0});
    if (!context.mounted) return null;
    if (item['planId'] == null) {
      notice('手机发来的请求已经处理完了。');
      return null;
    }
    final id = item['workId'] as String?;
    final prior = id == null
        ? null
        : await request('work.read', {'workId': id});
    if (!context.mounted) return null;
    final changed =
        item['changed'] == true ||
        (prior != null && prior['rev'] != item['rev']);
    final decision = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (dialog) => _Review(item: item, prior: prior, changed: changed),
    );
    if (decision == null || !context.mounted) return null;
    final receipt = await request('phone.decide', {
      'action': decision ? 'accept' : 'decline',
      'operationId': const Uuid().v4(),
      'expectedVersion': 1,
      'planId': item['planId'],
      'payloadHash': item['payloadHash'],
    });
    if (receipt['status'] == 'applied') return receipt['workId'] as String?;
    notice(switch (receipt['status']) {
      'declined' => '已婉拒这次请求，手机可以查看结果。',
      'stale' => '这件事已经变化，请按最新要求重新提交。',
      _ => '未能应用请求，请核对最新进度。',
    });
  } catch (_) {
    notice('未能核对手机请求，请检查配对后重试。');
  }
  return null;
}

class _Review extends StatelessWidget {
  const _Review({
    required this.item,
    required this.prior,
    required this.changed,
  });

  final RpcValues item;
  final RpcValues? prior;
  final bool changed;

  @override
  Widget build(BuildContext context) {
    final reviseFile = item['kind'] == 'update' && item['reviseFile'] == true;
    final (title, regularConfirmLabel) = reviseFile
        ? ('确认修改这份成品？', '生成新版')
        : switch (item['kind']) {
            'pause' => ('暂停这件事？', '暂停办理'),
            'update' => ('替换这件事的要求？', '使用新要求'),
            _ => ('接下这件事？', '加入交办'),
          };
    final cancelLabel = reviseFile
        ? '不变更'
        : changed
        ? '拒绝过期请求'
        : '拒绝这次请求';
    final originalName = reviseFile
        ? _nonEmptyName(item['originalName'])
        : null;
    final version = reviseFile ? _positiveVersion(item['rev']) : null;
    final sourceUnavailable =
        reviseFile && (prior == null || prior?['found'] == false);
    final missingOriginal =
        reviseFile && (originalName == null || sourceUnavailable);
    final missingVersion = reviseFile && version == null;
    final blockedByVersion = reviseFile && changed;
    final blockedByOriginal = reviseFile && (missingOriginal || missingVersion);
    final confirmLabel = !reviseFile
        ? regularConfirmLabel
        : blockedByOriginal
        ? '原稿不可用'
        : blockedByVersion
        ? '版本已变化'
        : '生成新版';
    final canConfirm =
        !changed && (!reviseFile || (!missingOriginal && !missingVersion));

    return AppCenterDialog(
      title: title,
      subtitle: '来自已配对的手机',
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: AppDialogActions(
        confirmLabel: confirmLabel,
        onConfirm: canConfirm ? () => Navigator.pop(context, true) : null,
        cancelLabel: cancelLabel,
        onCancel: () => Navigator.pop(context, false),
      ),
      child: SingleChildScrollView(
        child: reviseFile
            ? _RevisionReview(
                item: item,
                prior: prior,
                changed: changed,
                originalName: originalName,
                version: version,
                sourceUnavailable: sourceUnavailable,
              )
            : _RegularReview(item: item, prior: prior, changed: changed),
      ),
    );
  }
}

class _RegularReview extends StatelessWidget {
  const _RegularReview({
    required this.item,
    required this.prior,
    required this.changed,
  });

  final RpcValues item;
  final RpcValues? prior;
  final bool changed;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (changed) ...[
          Text(
            '电脑上的内容已有更新，请在手机上重新核对。',
            style: type.bodyMedium?.copyWith(
              color: context.tokenColors.statusWarning,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
        ],
        if (prior?['text'] case final String previous) ...[
          Text('当前要求', style: type.titleMedium),
          const SizedBox(height: AppSpacing.sm),
          SelectableText(previous, style: type.bodyMedium),
          const SizedBox(height: AppSpacing.lg),
        ],
        if (item['text'] case final String text) ...[
          Text(prior == null ? '交办要求' : '更新后的完整要求', style: type.titleMedium),
          const SizedBox(height: AppSpacing.sm),
          SelectableText(text, style: type.bodyLarge),
        ],
      ],
    );
  }
}

class _RevisionReview extends StatelessWidget {
  const _RevisionReview({
    required this.item,
    required this.prior,
    required this.changed,
    required this.originalName,
    required this.version,
    required this.sourceUnavailable,
  });

  final RpcValues item;
  final RpcValues? prior;
  final bool changed;
  final String? originalName;
  final int? version;
  final bool sourceUnavailable;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final ink = context.tokenColors;
    final currentVersion = _positiveVersion(prior?['rev']);
    final versionMoved =
        version != null && currentVersion != null && currentVersion != version;
    final stale = changed;
    final missing =
        originalName == null || sourceUnavailable || version == null;
    final blocked = stale || missing;

    String? issueReason;
    String? recovery;
    if (blocked) {
      if (stale && missing) {
        issueReason = versionMoved
            ? '电脑上的原稿已更新到第 $currentVersion 版，这次请求基于第 $version 版，当前原稿也不可用。'
            : '电脑上的版本已有变化，当前原稿也不可用。';
        recovery = '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上核对原稿状态和最新版本并重新发起修改。';
      } else if (stale) {
        issueReason = versionMoved
            ? '电脑上的原稿已更新到第 $currentVersion 版，这次请求基于第 $version 版。'
            : '电脑上的版本已有变化。';
        recovery = '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上查看最新版本并重新发起修改。';
      } else if (originalName == null) {
        issueReason = version == null
            ? '找不到要修改的原稿，也无法核对原稿版本。'
            : '找不到要修改的原稿，无法确认第 $version 版的修改。';
        recovery = version == null
            ? '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上核对原稿状态和版本并重新发起修改。'
            : '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上核对原稿状态并重新发起修改。';
      } else if (sourceUnavailable) {
        issueReason = version == null ? '无法核对要修改的原稿及其版本。' : '无法核对要修改的原稿。';
        recovery = version == null
            ? '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上核对原稿状态和版本并重新发起修改。'
            : '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上核对原稿状态并重新发起修改。';
      } else {
        issueReason = '无法核对这份原稿的版本。';
        recovery = '本次修改不会执行。先点“不变更”关闭本窗口，再到手机上核对原稿版本并重新发起修改。';
      }
    }

    final window = MediaQuery.sizeOf(context);
    final compact =
        window.width < _compactWindowMaxWidth ||
        window.height < _compactWindowMaxHeight;
    final Object? current = prior?['text'];
    final String? currentText = current is String ? current : null;
    final Widget? currentRequirement = currentText == null
        ? null
        : _CurrentRequirement(text: currentText, compact: compact);

    final children = <Widget>[];
    void gap() {
      if (children.isNotEmpty) {
        children.add(SizedBox(height: compact ? AppSpacing.sm : AppSpacing.lg));
      }
    }

    if (originalName != null) {
      children.add(_RevisionFileBasis(name: originalName!, version: version));
    }
    if (blocked) {
      gap();
      children.add(_RevisionWarning(reason: issueReason!, recovery: recovery!));
    }
    if (item['text'] case final String text) {
      gap();
      children.add(Text('要改什么', style: type.titleMedium));
      children.add(const SizedBox(height: AppSpacing.sm));
      children.add(SelectableText(text, style: type.bodyLarge));
    }
    if (compact && currentRequirement != null) {
      gap();
      children.add(currentRequirement);
    }
    if (!blocked) {
      gap();
      children.add(const _RevisionOutcomeNote());
    }
    if (!compact && currentRequirement != null) {
      gap();
      children.add(
        Divider(
          height: AppSpacing.hairline,
          thickness: AppSpacing.dividerWidth,
          color: ink.dividerSubtle,
        ),
      );
      gap();
      children.add(currentRequirement);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}

class _RevisionFileBasis extends StatelessWidget {
  const _RevisionFileBasis({required this.name, required this.version});

  final String name;
  final int? version;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final ink = context.tokenColors;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: ink.surfaceSunken,
        borderRadius: BorderRadius.circular(context.shape.dialogInnerBlock),
        border: Border.all(color: ink.dividerSubtle),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.fileDoc, size: AppIconSize.lg, color: ink.primary),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '基于'),
                  TextSpan(
                    text: '《$name》',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: ink.textPrimary,
                    ),
                  ),
                  if (version != null)
                    TextSpan(
                      text: '第 $version 版',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: ink.textPrimary,
                      ),
                    ),
                ],
              ),
              style: type.titleMedium?.copyWith(color: ink.textPrimary),
            ),
          ),
        ],
      ),
    );
  }
}

class _RevisionWarning extends StatelessWidget {
  const _RevisionWarning({required this.reason, required this.recovery});

  final String reason;
  final String recovery;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final ink = context.tokenColors;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.md),
        decoration: BoxDecoration(
          color: ink.statusWarningTint,
          borderRadius: BorderRadius.circular(context.shape.dialogInnerBlock),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              AppIcons.securityAlert,
              size: AppIconSize.md,
              color: ink.statusWarning,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    reason,
                    style: type.bodyMedium?.copyWith(color: ink.textPrimary),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text.rich(
                    TextSpan(
                      children: [
                        const TextSpan(
                          text: '恢复操作：',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        TextSpan(text: recovery),
                      ],
                    ),
                    style: type.bodyMedium?.copyWith(color: ink.textPrimary),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RevisionOutcomeNote extends StatelessWidget {
  const _RevisionOutcomeNote();

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final ink = context.tokenColors;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: ink.primaryTint1,
        borderRadius: BorderRadius.circular(context.shape.dialogInnerBlock),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.aiSpark, size: AppIconSize.md, color: ink.primary),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '当前模型将按要求修改原稿。保留旧版，新版不会自动发布或发到手机。',
              style: type.bodySmall?.copyWith(
                color: ink.textSecondary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CurrentRequirement extends StatefulWidget {
  const _CurrentRequirement({required this.text, required this.compact});

  final String text;
  final bool compact;

  @override
  State<_CurrentRequirement> createState() => _CurrentRequirementState();
}

class _CurrentRequirementState extends State<_CurrentRequirement> {
  static const double _expandedMaxHeight = AppSpacing.space16 * 2;

  final _scrollController = ScrollController();
  final _sectionKey = GlobalKey();
  bool _expanded = false;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _toggle() {
    final expand = !_expanded;
    setState(() => _expanded = expand);
    if (!expand) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final section = _sectionKey.currentContext;
      if (!mounted || section == null) return;
      Scrollable.ensureVisible(section, alignment: 1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final ink = context.tokenColors;
    if (!widget.compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('当前要求', style: type.titleMedium),
          const SizedBox(height: AppSpacing.sm),
          SelectableText(widget.text, style: type.bodyMedium),
        ],
      );
    }
    return Column(
      key: _sectionKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: AppButton(
            key: _currentRequirementToggleKey,
            variant: AppButtonVariant.neutral,
            label: _expanded ? '收起当前要求' : '查看当前要求',
            icon: _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
            onPressed: _toggle,
          ),
        ),
        if (_expanded) ...[
          const SizedBox(height: AppSpacing.sm),
          Container(
            padding: const EdgeInsets.all(AppSpacing.md),
            decoration: BoxDecoration(
              color: ink.surfaceSunken,
              borderRadius: BorderRadius.circular(
                context.shape.dialogInnerBlock,
              ),
              border: Border.all(color: ink.dividerSubtle),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: _expandedMaxHeight),
              child: Scrollbar(
                controller: _scrollController,
                thumbVisibility: true,
                trackVisibility: true,
                interactive: true,
                child: SingleChildScrollView(
                  key: _currentRequirementScrollKey,
                  controller: _scrollController,
                  primary: false,
                  padding: const EdgeInsets.only(right: AppSpacing.md),
                  child: SelectableText(widget.text, style: type.bodyMedium),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

String? _nonEmptyName(Object? value) {
  if (value is! String) return null;
  final name = value.trim();
  return name.isEmpty ? null : name;
}

int? _positiveVersion(Object? value) =>
    value is int && value > 0 ? value : null;
