import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/work/work_types.dart' show MutationStatus, WorkKey;
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_empty_state.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_top_bar.dart';
import '../../../../worker/work_runtime.dart';
import '../../../leads/application/lead_dialogue_service.dart';
import '../../../leads/domain/lead_models.dart';
import '../../../leads/presentation/lead_avatar.dart';
import '../../../leads/presentation/lead_dialogue_page.dart';
import 'work_discussion_audience_bar.dart';
import 'work_discussion_gateway.dart';
import 'cockpit_work_sessions.dart';

part 'work_discussion_cards.dart';
part 'work_discussion_page_support.dart';

/// One work's discussion. The page only renders what the coordination service
/// returns for the authenticated viewer; expanding history is a local state
/// change and never asks a model or reloads the service.
class WorkDiscussionPage extends StatefulWidget {
  const WorkDiscussionPage({
    super.key,
    required this.workKey,
    required this.workTitle,
    required this.gateway,
    required this.leads,
    this.onOpenLeadDialogue,
    this.openDialogueService,
    this.sessions,
    this.accessChanges,
    this.canRead,
  });

  final WorkKey workKey;
  final WorkSessionGroup? sessions;
  final Listenable? accessChanges;
  final bool Function()? canRead;
  final String workTitle;
  final WorkDiscussionGateway gateway;
  final List<Lead> leads;
  final Future<void> Function(BuildContext context, String leadId)?
  onOpenLeadDialogue;
  final Future<LeadDialogueService?> Function()? openDialogueService;

  @override
  State<WorkDiscussionPage> createState() => _WorkDiscussionPageState();
}

class _WorkDiscussionPageState extends State<WorkDiscussionPage> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  WorkDiscussionSnapshot? _snapshot;
  bool _loading = true;
  bool _sending = false;
  bool _historyExpanded = false;
  String? _recipient;
  double _savedScrollOffset = 0;
  String? _error;
  int _request = 0;
  bool get _allowed => widget.canRead?.call() ?? true;

  void _checkAccess() {
    if (_allowed || !mounted) return;
    _request++;
    _input.clear();
    setState(() {
      _snapshot = const WorkDiscussionSnapshot.unavailable('authorization');
      _recipient = null;
      _loading = false;
      _sending = false;
    });
  }

  @override
  void initState() {
    super.initState();
    widget.accessChanges?.addListener(_checkAccess);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.accessChanges?.removeListener(_checkAccess);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_allowed) {
      _checkAccess();
      return;
    }
    final request = ++_request;
    WorkDiscussionSnapshot next;
    try {
      next = await widget.gateway.load();
    } on Object {
      next = const WorkDiscussionSnapshot.unavailable(
        'coordination-unavailable',
      );
    }
    if (!mounted || request != _request) return;
    if (!_allowed) {
      _checkAccess();
      return;
    }
    setState(() {
      _snapshot = next;
      _loading = false;
    });
  }

  Future<void> _send() async {
    if (_sending || !_allowed || _snapshot?.canPost != true) return;
    if (_recipient != null &&
        !_snapshot!.members.any((m) => m.id == _recipient && !m.isViewer)) {
      setState(() => _error = '收件人已变更，请重新选择。');
      return;
    }
    final body = _input.text.trim();
    if (body.isEmpty) {
      setState(() => _error = '先写一条消息再发送');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    final actionId = 'ui-discussion-${DateTime.now().microsecondsSinceEpoch}';
    CoordinationMutation result;
    try {
      result = await widget.gateway.postMessage(
        actionId: actionId,
        body: body,
        kind: CoordinationMessageKind.message,
        audience: _recipient == null
            ? CoordinationAudience.group
            : CoordinationAudience.direct,
        recipient: _recipient,
      );
    } on Object {
      result = const CoordinationMutation(
        MutationStatus.denied,
        0,
        reason: 'send-failed',
      );
    }
    if (!mounted) return;
    if (result.status == MutationStatus.applied ||
        result.status == MutationStatus.duplicate) {
      _input.clear();
      await _load();
      if (mounted) {
        setState(() => _sending = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scroll.hasClients) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      }
      return;
    }
    setState(() {
      _sending = false;
      _error = _reasonText(result.reason);
    });
    await _load();
  }

  Future<void> _openDialogue(String leadId) async {
    if (!_allowed) return;
    _savedScrollOffset = _scroll.hasClients ? _scroll.position.pixels : 0;
    if (widget.onOpenLeadDialogue != null) {
      await widget.onOpenLeadDialogue!(context, leadId);
    } else {
      final Lead? lead = _leadOf(widget.leads, leadId);
      if (lead != null && mounted) {
        await Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => LeadDialoguePage(
              lead: lead,
              account: widget.workKey.scope.account,
              persona: widget.workKey.scope.persona,
              workKey: widget.workKey,
              openService: widget.openDialogueService,
            ),
          ),
        );
      }
    }
    if (!mounted) return;
    await _load();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        final max = _scroll.position.maxScrollExtent;
        _scroll.jumpTo(_savedScrollOffset.clamp(0.0, max));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: _allowed && _snapshot?.available == true
                ? '${widget.workTitle} · 群聊'
                : '群聊',
            centerTitleWhenPossible: true,
            leading: AppTopBarButton.back(context),
            menuItems: const [],
          ),
          Expanded(child: _body(context)),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (!_allowed) return _unavailable(context, 'authorization');
    if (_loading && _snapshot == null) {
      return const Center(child: Text('正在读取群聊'));
    }
    final snapshot = _snapshot;
    if (snapshot == null || !snapshot.available) {
      return _unavailable(
        context,
        snapshot?.reason ?? 'coordination-unavailable',
      );
    }
    final sessions = widget.sessions;
    final messages = snapshot.messages;
    final events = snapshot.events;
    return Column(
      children: <Widget>[
        if (sessions != null &&
            sessions.workKey == widget.workKey &&
            sessions.available &&
            sessions.entries.isNotEmpty)
          WorkSessionStrip(
            entries: sessions.entries,
            onSelect: (item) => sessions.open(context, item),
          ),
        Expanded(
          child: ListView(
            key: const ValueKey('work.discussion.list'),
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.md,
              AppSpacing.pageMargin,
              AppSpacing.xl,
            ),
            children: <Widget>[
              _Header(
                onDialogue: (id) => _openDialogue(id),
                snapshot: snapshot,
                leads: widget.leads,
              ),
              const SizedBox(height: AppSpacing.md),
              if (messages.isEmpty)
                const AppEmptyState(
                  size: EmptyStateSize.inline,
                  showIcon: false,
                  title: '这里还没有消息，先写下第一条。',
                )
              else
                for (final message in messages) ...<Widget>[
                  _MessageCard(
                    key: ValueKey('work.discussion.message.${message.id}'),
                    message: message,
                    snapshot: snapshot,
                    leads: widget.leads,
                    onOpenDialogue: (id) => _openDialogue(id),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
              const SizedBox(height: AppSpacing.sm),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: AppButton(
                  key: const ValueKey('work.discussion.history'),
                  label: _historyExpanded
                      ? '收起历史与结果'
                      : '展开历史与结果（${events.length}）',
                  variant: AppButtonVariant.ghost,
                  size: AppButtonSize.small,
                  onPressed: () =>
                      setState(() => _historyExpanded = !_historyExpanded),
                ),
              ),
              if (_historyExpanded) ...<Widget>[
                const SizedBox(height: AppSpacing.xs),
                if (events.isEmpty)
                  const AppEmptyState(
                    size: EmptyStateSize.inline,
                    showIcon: false,
                    title: '还没有工作结果或交接记录。',
                  )
                else
                  for (final event in events) ...<Widget>[
                    _EventCard(
                      event: event,
                      snapshot: snapshot,
                      leads: widget.leads,
                    ),
                    const SizedBox(height: AppSpacing.xs),
                  ],
              ],
            ],
          ),
        ),
        if (snapshot.canPost)
          _Composer(
            controller: _input,
            sending: _sending,
            error: _error,
            recipient: _recipient,
            members: snapshot.members,
            snapshot: snapshot,
            isLeadMember: (id) => _leadOf(widget.leads, id) != null,
            labelFor: (id) => _nameFor(snapshot, widget.leads, id),
            onRecipientChanged: (next) {
              if (!_sending) {
                setState(() {
                  _recipient = next;
                  _error = null;
                });
              }
            },
            onSend: _send,
          )
        else
          _BlockedNotice(reason: _reasonText(snapshot.postUnavailableReason)),
      ],
    );
  }

  Widget _unavailable(BuildContext context, String reason) {
    final title = switch (reason) {
      'authorization' => '这件工作的查看权限已撤回',
      'stale' => '这件事刚刚有更新',
      _ => '群聊尚未接通',
    };
    final message = switch (reason) {
      'coordination-unavailable' => '当前连接没有可用的协调服务。连接电脑或完成身份核验后再打开。',
      'channel-unproven' => '当前连接还没有证明身份，暂时不能读取这个群的讨论。',
      'authorization' => '查看权限已撤回，群聊内容已清空。',
      'stale' => '请返回事项详情，按最新状态重新打开群聊。',
      _ => '现在不能读取这个群的讨论，请稍后再试。',
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              title,
              style: PartnerTypography.sectionTitleOf(context.tokenColors),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: context.tokenColors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.onDialogue,
    required this.snapshot,
    required this.leads,
  });
  final ValueChanged<String> onDialogue;
  final WorkDiscussionSnapshot snapshot;
  final List<Lead> leads;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '群成员 · ${snapshot.members.length} 人',
          style: PartnerTypography.sectionTitleOf(ink),
        ),
        const SizedBox(height: AppSpacing.sm),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: [
            for (final member in snapshot.members)
              if (!member.isViewer && _leadOf(leads, member.id) != null)
                Tooltip(
                  message: '私聊 ${_leadOf(leads, member.id)!.name}',
                  child: InkWell(
                    onTap: () => onDialogue(member.id),
                    child: _MemberChip(member: member, leads: leads),
                  ),
                )
              else
                _MemberChip(member: member, leads: leads),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          '私聊和私人笔记不会发到群里。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: ink.textSecondary),
        ),
      ],
    );
  }
}

class _MemberChip extends StatelessWidget {
  const _MemberChip({required this.member, required this.leads});

  final WorkDiscussionMember member;
  final List<Lead> leads;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final lead = _leadOf(leads, member.id);
    final name = member.role == WorkDiscussionRole.owner
        ? '我'
        : lead?.name ?? '群成员';
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: tokens.dividerLine),
        borderRadius: BorderRadius.circular(context.shape.pill),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            LeadAvatar(
              paletteKey: lead?.avatarKey,
              size: LeadAvatar.signatureSize,
            ),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                name,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Text(
              _roleLabel(member.role),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: tokens.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.sending,
    required this.error,
    required this.recipient,
    required this.members,
    required this.snapshot,
    required this.isLeadMember,
    required this.labelFor,
    required this.onRecipientChanged,
    required this.onSend,
  });

  final TextEditingController controller;
  final bool sending;
  final String? error;
  final String? recipient;
  final List<WorkDiscussionMember> members;
  final WorkDiscussionSnapshot snapshot;
  final bool Function(String id) isLeadMember;
  final String Function(String id) labelFor;
  final ValueChanged<String?> onRecipientChanged;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surfaceCard,
        border: Border(
          top: BorderSide(
            color: tokens.dividerLine,
            width: AppSpacing.dividerWidth,
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.md,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              WorkDiscussionAudienceBar(
                recipient: recipient,
                members: members,
                snapshot: snapshot,
                isLeadMember: isLeadMember,
                labelFor: labelFor,
                onChanged: onRecipientChanged,
              ),
              const SizedBox(height: AppSpacing.sm),
              if (error != null) ...<Widget>[
                Text(
                  error!,
                  key: const ValueKey('work.discussion.error'),
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: context.colorScheme.error),
                ),
                const SizedBox(height: AppSpacing.xs),
              ],
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Expanded(
                    child: AppInput(
                      key: const ValueKey('work.discussion.input'),
                      controller: controller,
                      hint: recipient == null
                          ? '写群消息'
                          : '只写给 ${labelFor(recipient!)}…',
                      maxLines: 3,
                      minLines: 1,
                      enabled: !sending,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  AppButton(
                    key: const ValueKey('work.discussion.send'),
                    label: '发送',
                    icon: AppIcons.send,
                    loading: sending,
                    onPressed: sending ? null : onSend,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
