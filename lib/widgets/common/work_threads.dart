import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_message_bubble.dart';
import 'app_button.dart';
import 'app_segmented_control.dart';
import 'app_chat_composer_field.dart';
import 'app_overflow_menu.dart';
import 'partner_surface.dart';

/// Only supply conversations explicitly linked to the current work.
/// The real execution view owns its input, permissions and available actions.
@immutable
class WorkThread {
  const WorkThread({
    required this.id,
    required this.title,
    required this.status,
    required this.builder,
    this.assignee,
    this.needsDecision = false,
    this.decisionTitle,
    this.revision,
  });

  final String id;
  final String title;
  final String status;
  final String? assignee;
  final bool needsDecision;
  final String? decisionTitle;
  final int? revision;
  final WidgetBuilder builder;
}

class WorkThreadList extends StatelessWidget {
  const WorkThreadList({
    super.key,
    required this.threads,
    required this.onOpen,
    this.selectedId,
    this.compact = false,
  });

  final List<WorkThread> threads;
  final ValueChanged<String> onOpen;
  final String? selectedId;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final thread in threads)
          PartnerActionRow(
            key: ValueKey('work.thread.row.${thread.id}'),
            title: thread.title,
            directoryEntry: compact,
            selected: selectedId == thread.id,
            leading: compact
                ? null
                : const Icon(AppIcons.message, size: AppIconSize.md),
            subtitle: compact ? null : thread.assignee,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: compact ? 65 : 116),
                  child: Text(
                    thread.status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: thread.needsDecision
                          ? colors.primaryText
                          : colors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Icon(
                  AppIcons.chevronRight,
                  size: AppIconSize.sm,
                  color: colors.textSecondary,
                ),
              ],
            ),
            onTap: () => onOpen(thread.id),
          ),
      ],
    );
  }
}

/// Mount on first visit. Hidden views keep their scroll and editing state but
/// are excluded from focus traversal, hit testing and animation.
class WorkThreadPane extends StatefulWidget {
  const WorkThreadPane({
    super.key,
    required this.threads,
    required this.selectedId,
    required this.onSelect,
    required this.onBack,
    this.workTitle,
  });

  final List<WorkThread> threads;
  final String selectedId;
  final ValueChanged<String> onSelect;
  final VoidCallback onBack;
  final String? workTitle;

  @override
  State<WorkThreadPane> createState() => _WorkThreadPaneState();
}

class _WorkThreadPaneState extends State<WorkThreadPane> {
  final _visited = <String>{};

  @override
  void initState() {
    super.initState();
    _visited.add(widget.selectedId);
  }

  @override
  void didUpdateWidget(WorkThreadPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visited.retainAll(widget.threads.map((thread) => thread.id));
    _visited.add(widget.selectedId);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final current = widget.threads.firstWhere((t) => t.id == widget.selectedId);
    final revisions = widget.threads.map((thread) => thread.revision).toSet();
    final versionsOnly =
        !revisions.contains(null) && revisions.length == widget.threads.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.lg,
          ),
          child: Row(
            children: [
              IconButton(
                key: const ValueKey('work.thread.back'),
                tooltip: '返回交办',
                icon: const Icon(AppIcons.chevronLeft, size: AppIconSize.lg),
                onPressed: widget.onBack,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  widget.workTitle ?? current.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: PartnerLayout.directory,
                ),
                child: Text(
                  [
                    if (current.assignee != null) current.assignee!,
                    current.status,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: current.needsDecision
                        ? colors.primaryText
                        : colors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (widget.threads.length > 1)
          AppSegmentedControl.single(
            placement: SegmentedPlacement.groupToolbar,
            segments: [
              for (final thread in widget.threads)
                SegmentItem(
                  value: thread.id,
                  labelKey: ValueKey('work.thread.tab.${thread.id}'),
                  label: versionsOnly ? '第 ${thread.revision} 版' : thread.title,
                ),
            ],
            selectedValue: widget.selectedId,
            onValueChanged: widget.onSelect,
          )
        else
          Divider(color: colors.dividerSubtle, height: AppSpacing.hairline),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              for (final thread in widget.threads)
                if (_visited.contains(thread.id))
                  Offstage(
                    key: ValueKey(thread.id),
                    offstage: widget.selectedId != thread.id,
                    child: ExcludeFocus(
                      excluding: widget.selectedId != thread.id,
                      child: TickerMode(
                        enabled: widget.selectedId == thread.id,
                        child: Builder(builder: thread.builder),
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Standard execution view for a host that supplies messages rather than
/// its own worker page. A read-only session never exposes a send button.
class WorkThreadConversation extends StatefulWidget {
  const WorkThreadConversation({
    super.key,
    required this.recipient,
    required this.messages,
    this.onSend,
    this.decision,
    this.onPause,
    this.paused = false,
  });
  final String recipient;
  final List<PartnerMessage> messages;
  final Future<bool> Function(String text)? onSend;
  final Widget? decision;
  final VoidCallback? onPause;
  final bool paused;
  @override
  State<WorkThreadConversation> createState() => _ThreadConversationState();
}

class _ThreadConversationState extends State<WorkThreadConversation> {
  final _draft = TextEditingController();
  final _focus = FocusNode();
  bool _busy = false, _failed = false;
  @override
  void dispose() {
    _draft.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final send = widget.onSend;
    final text = _draft.text;
    if (send == null || _busy || text.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    var sent = false;
    try {
      sent = await send(text);
    } on Object {
      sent = false;
    } finally {
      if (mounted) {
        if (sent && _draft.text == text) _draft.clear();
        setState(() {
          _busy = false;
          _failed = !sent;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return PartnerReadingPane(
      child: LayoutBuilder(
        builder: (ctx, box) {
          return Column(
            children: [
              Expanded(
                child: SelectionArea(
                  contextMenuBuilder: AppTextSelectionMenu.region,
                  child: ListView(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.lg,
                    ),
                    children: [
                      for (final message in widget.messages)
                        Padding(
                          padding: const EdgeInsets.only(bottom: AppSpacing.md),
                          child: PartnerMessageBubble(
                            message: message,
                            loadedPack: null,
                            labels: null,
                            screenWidth: box.maxWidth,
                            onConfirmCard: (_) {},
                            onCancelCard: (_) {},
                          ),
                        ),
                      ?widget.decision,
                    ],
                  ),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.onSend == null
                          ? '仅查看 · ${widget.recipient}'
                          : '发给${widget.recipient}',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: colors.textSecondary),
                    ),
                  ),
                  if (widget.onPause != null)
                    AppButton(
                      variant: AppButtonVariant.neutralText,
                      onPressed: widget.onPause,
                      label: widget.paused ? '继续' : '暂停',
                    ),
                ],
              ),
              if (_failed) const Text('尚未确认送达，已保留草稿'),
              if (widget.onSend != null)
                ValueListenableBuilder(
                  valueListenable: _draft,
                  builder: (_, v, _) => AppChatComposerField(
                    controller: _draft,
                    focusNode: _focus,
                    hintText: '补充要求',
                    hasInput: v.text.trim().isNotEmpty && !_busy,
                    onSend: _send,
                  ),
                ),
              const SizedBox(height: AppSpacing.lg),
            ],
          );
        },
      ),
    );
  }
}
