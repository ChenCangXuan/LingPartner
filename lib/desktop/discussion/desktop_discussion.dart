import '../../features/task/presentation/cockpit/work_discussion_groups.dart';
import '../../widgets/common/app_choice_field.dart';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../features/leads/domain/lead_models.dart';
import '../../features/leads/presentation/lead_avatar.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_message_bubble.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_chat_composer_field.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_segmented_control.dart';
import '../../widgets/common/partner_surface.dart';
import '../desktop_lead_registry.dart';
import '../desktop_notes_connection.dart';

enum DesktopDiscussionMode { group, directed, private }

/// 群内定向仍归本事项的讨论，私聊归个人往来。仅 recipientIds 可见正文和材料。
typedef DesktopDiscussionRequest = ({
  String workId,
  String topic,
  DesktopDiscussionMode mode,
  List<String> memberIds,
  List<String> recipientIds,
  String text,
  List<String> materialIds,
});

/// 按时间从早到晚传入。定向及私聊的 peerId 均指对方，群消息用 null。
typedef DesktopDiscussionMessage = ({
  String workId,
  DesktopDiscussionMode mode,
  String? peerId,
  String author,
  String text,
  bool mine,
});

class DesktopDiscussionStateStore {
  final _works = <String, _Work>{};
  bool get hasDrafts => _works.values.any(
    (work) => work.drafts.values.any(
      (d) => d.text.trim().isNotEmpty || d.materials.isNotEmpty || d.sending,
    ),
  );
  _Work _for(String id) => _works.putIfAbsent(id, _Work.new);
}

class _Work extends ChangeNotifier {
  // 发送期间离开再进入时，由正在显示这件事的页面接收结果。
  void deliveryChanged() => notifyListeners();
  final members = <String>{};
  final targets = <DesktopDiscussionMode, String>{};
  DesktopDiscussionMode mode = DesktopDiscussionMode.group;
  final drafts = <(DesktopDiscussionMode, String?), _Draft>{};
  String? get peer => targets[mode];
  _Draft get draft => drafts.putIfAbsent((mode, peer), _Draft.new);
}

class _Draft {
  String text = '';
  String? topic;
  final materials = <String>{};
  bool sending = false;
  String? feedback;
  int revision = 0;
}

class DesktopDiscussion extends StatefulWidget {
  const DesktopDiscussion({
    super.key,
    required this.title,
    required this.workId,
    required this.connection,
    required this.store,
    required this.onBack,
    required this.onAsk,
    this.onLeads,
    this.initialPeerId,
    this.leads,
    this.messages = const [],
    this.materials = const {},
    this.onSend,
  });
  final String title;
  final String workId;
  final DesktopNotesConnection connection;
  final DesktopDiscussionStateStore store;
  final VoidCallback onBack;
  final ValueChanged<String> onAsk;
  final VoidCallback? onLeads;
  final String? initialPeerId;

  /// null 时从当前连接读取在任主办人。
  final List<Lead>? leads;
  final List<DesktopDiscussionMessage> messages;

  /// 当前事项允许分享的原件 ID 与显示名。默认均不勾选。
  final Map<String, String> materials;

  /// 仅后端确认接收才返回 true。历史始终由调用方提供。
  final Future<bool> Function(DesktopDiscussionRequest request)? onSend;

  @override
  State<DesktopDiscussion> createState() => _DesktopDiscussionState();
}

class _DesktopDiscussionState extends State<DesktopDiscussion> {
  Map<String, Lead> _people = {};
  bool _loading = false;
  bool _failed = false;
  bool _returning = false;
  int _query = 0;
  _Work get _work => widget.store._for(widget.workId);
  bool get _group => _work.mode == DesktopDiscussionMode.group;
  bool get _private => _work.mode == DesktopDiscussionMode.private;
  bool get _connected => widget.connection.ready && widget.onSend != null;

  @override
  void initState() {
    super.initState();
    _work.addListener(_deliveryChanged);
    if (widget.initialPeerId case final peer?) {
      _work.mode = DesktopDiscussionMode.private;
      _work.targets[DesktopDiscussionMode.private] = peer;
    } else {
      _work.mode = DesktopDiscussionMode.group;
    }
    _load();
  }

  void _deliveryChanged() => setState(() {});

  @override
  void dispose() {
    _work.removeListener(_deliveryChanged);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == true && _returning) {
      _returning = false;
      _load();
    }
  }

  @override
  void didUpdateWidget(DesktopDiscussion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store || oldWidget.workId != widget.workId) {
      oldWidget.store._for(oldWidget.workId).removeListener(_deliveryChanged);
      _work.addListener(_deliveryChanged);
    }
    if (oldWidget.connection != widget.connection ||
        oldWidget.leads != widget.leads ||
        oldWidget.workId != widget.workId ||
        oldWidget.store != widget.store ||
        _wasReady != widget.connection.ready) {
      _load();
    }
  }

  bool _wasReady = false;

  Future<void> _load() async {
    final query = ++_query;
    _wasReady = widget.connection.ready;
    _loading = widget.leads == null && _wasReady;
    _failed = false;
    _people = {};
    if (!_loading && widget.leads == null) return;
    try {
      final leads =
          widget.leads ??
          await DesktopLeadRegistry(widget.connection.request).listLeads(
            const LeadScope(account: 'page-only', persona: 'page-only'),
          );
      if (!mounted || query != _query) return;
      _people = {
        for (final lead in leads)
          if (lead.status == LeadStatus.active) lead.id: lead,
      };
    } catch (_) {
      if (!mounted || query != _query) return;
      _failed = true;
    }
    _loading = false;
    if (widget.leads == null) setState(() {});
  }

  void _refresh() {
    setState(() {
      _load();
    });
  }

  List<String> get _recipients =>
      _group ? _work.members.toList() : [if (_work.peer != null) _work.peer!];

  String get _scope {
    final names = _recipients
        .map((id) => _people[id]?.name ?? '成员不可用')
        .join('、');
    if (names.isEmpty) return _group ? '请选择群成员' : '请选择收件人';
    if (_private) return '只跟$names说 · 不进群聊';
    if (!_group) return '群内仅$names可见';
    return '发给全群 · $names';
  }

  bool get _available =>
      _recipients.isNotEmpty &&
      _recipients.every(_people.containsKey) &&
      (_private || _work.members.every(_people.containsKey)) &&
      (_group || _private || _work.members.contains(_work.peer));

  bool get _canSend {
    final draft = _work.draft;
    return _connected &&
        _available &&
        !draft.sending &&
        draft.text.trim().isNotEmpty &&
        (draft.topic ?? widget.title).trim().isNotEmpty &&
        draft.materials.every(widget.materials.containsKey);
  }

  Future<void> _send() async {
    if (!_canSend) return;
    final work = _work;
    final draft = _work.draft;
    final DesktopDiscussionRequest request = (
      workId: widget.workId,
      topic: (draft.topic ?? widget.title).trim(),
      mode: _work.mode,
      memberIds: List.unmodifiable(_private ? _recipients : _work.members),
      recipientIds: List.unmodifiable(_recipients),
      text: draft.text,
      materialIds: List.unmodifiable(draft.materials),
    );
    draft.sending = true;
    draft.feedback = null;
    work.deliveryChanged();
    try {
      final ok = await widget.onSend!(request);
      if (ok) {
        draft.text = '';
        draft.materials.clear();
        draft.revision++;
        draft.feedback = '已发送';
      } else {
        draft.feedback = '未发送，草稿已保留';
      }
    } catch (_) {
      draft.feedback = '未确认送达，请核对后再发';
    } finally {
      draft.sending = false;
      work.deliveryChanged();
    }
  }

  Future<void> _preview() async {
    final draft = _work.draft;
    final selected = {...draft.materials};
    final files = {
      ...widget.materials,
      for (final id in selected)
        if (!widget.materials.containsKey(id)) id: '材料已不可用，请取消勾选',
    };
    final scope = _scope;
    final topic = (draft.topic ?? widget.title).trim();
    final ok = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (dialogContext) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: PartnerLayout.compact),
          child: AppCenterDialog(
            title: '共享范围',
            actions: AppDialogActions(
              confirmLabel: '确认范围',
              onCancel: () => Navigator.pop(dialogContext),
              onConfirm: () => Navigator.pop(dialogContext, true),
            ),
            child: StatefulBuilder(
              builder: (context, update) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(scope, style: context.textTheme.titleMedium),
                  const SizedBox(height: AppSpacing.sm),
                  Text('议题 · $topic'),
                  const SizedBox(height: AppSpacing.lg),
                  Text(files.isEmpty ? '只分享议题和这条消息' : '随消息共享的材料'),
                  for (final file in files.entries)
                    AppCheckRow(
                      title: Text(file.value),
                      value: selected.contains(file.key),
                      onChanged: (yes) => update(() {
                        if (yes == true) {
                          selected.add(file.key);
                        } else {
                          selected.remove(file.key);
                        }
                      }),
                    ),
                  const SizedBox(height: AppSpacing.sm),
                  const Text('其他记录和私聊内容不会随消息分享。'),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (mounted &&
        ok == true &&
        identical(_work.draft, draft) &&
        !draft.sending) {
      setState(() {
        draft.materials
          ..clear()
          ..addAll(selected);
        draft.feedback = null;
      });
    }
  }

  Widget _roster() {
    final directed = _work.mode == DesktopDiscussionMode.directed;
    final candidates = _people.values.where(
      (lead) => !directed || _work.members.contains(lead.id),
    );
    final missing = _work.members.where((id) => !_people.containsKey(id));
    final subtle = context.textTheme.bodySmall?.copyWith(
      color: context.tokenColors.textSecondary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                _group
                    ? '邀请成员'
                    : _private
                    ? '选择私聊对象'
                    : '指定群成员',
                style: context.textTheme.titleSmall,
              ),
            ),
            if (widget.onLeads != null)
              AppButton(
                variant: AppButtonVariant.text,
                icon: AppIcons.add,
                label: '新建主办人',
                onPressed: () {
                  _returning = true;
                  widget.onLeads!();
                },
              ),
            IconButton(
              tooltip: '刷新名单',
              onPressed: _loading ? null : _refresh,
              icon: const Icon(AppIcons.refresh),
            ),
          ],
        ),
        if (_loading)
          const LinearProgressIndicator()
        else if (_failed)
          Text('没能读取主办人，请刷新名单。', style: subtle)
        else if (_people.isEmpty)
          Text(
            widget.connection.ready || widget.leads != null
                ? '还没有在任主办人，先建一位再讨论。'
                : '连接后可选择主办人。',
            style: subtle,
          )
        else if (candidates.isEmpty)
          AppButton(
            variant: AppButtonVariant.text,
            label: '先到全群选择成员',
            onPressed: () => _switch(DesktopDiscussionMode.group),
          )
        else
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              for (final lead in candidates)
                Tooltip(
                  message: lead.mandate,
                  child: AppChoicePill(
                    key: ValueKey('discussion.member.${lead.id}'),
                    avatar: LeadAvatar(
                      paletteKey: lead.avatarKey,
                      size: LeadAvatar.signatureSize,
                    ),
                    label: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            lead.name,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (_group
                            ? _work.members.contains(lead.id)
                            : _work.peer == lead.id)
                          const Padding(
                            padding: EdgeInsets.only(left: AppSpacing.xs),
                            child: Icon(
                              AppIcons.checkCircle,
                              size: AppIconSize.sm,
                            ),
                          ),
                      ],
                    ),
                    selected: _group
                        ? _work.members.contains(lead.id)
                        : _work.peer == lead.id,
                    onSelected: (selected) => setState(() {
                      if (!_group) {
                        _work.targets[_work.mode] = lead.id;
                      } else if (selected) {
                        _work.members.add(lead.id);
                      } else {
                        _work.members.remove(lead.id);
                        if (_work.targets[DesktopDiscussionMode.directed] ==
                            lead.id) {
                          _work.targets.remove(DesktopDiscussionMode.directed);
                        }
                      }
                    }),
                  ),
                ),
            ],
          ),
        if (_group &&
            missing.isNotEmpty &&
            !_loading &&
            !_failed &&
            widget.connection.ready)
          AppButton(
            variant: AppButtonVariant.neutralText,
            label: '移除不可用成员',
            onPressed: () => setState(() {
              _work.members.removeWhere((id) => !_people.containsKey(id));
              if (!_work.members.contains(
                _work.targets[DesktopDiscussionMode.directed],
              )) {
                _work.targets.remove(DesktopDiscussionMode.directed);
              }
            }),
          ),
      ],
    );
  }

  void _switch(DesktopDiscussionMode mode) {
    setState(() {
      _work.mode = mode;
    });
  }

  Widget _message(DesktopDiscussionMessage item, double width) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!item.mine)
            Text(
              item.author,
              style: context.textTheme.labelMedium?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
          PartnerMessageBubble(
            message: PartnerMessage(text: item.text, fromPartner: !item.mine),
            loadedPack: null,
            labels: null,
            screenWidth: width,
            onConfirmCard: (_) {},
            onCancelCard: (_) {},
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final draft = _work.draft;
    final history = widget.messages
        .where(
          (m) =>
              m.workId == widget.workId &&
              m.mode == _work.mode &&
              m.peerId == _work.peer &&
              (_group || _work.peer != null),
        )
        .toList();
    final pendingTarget = !_group && _work.peer == null;
    final subtitle = !_connected
        ? '仅保留本次草稿 · ${widget.connection.ready ? "讨论尚未接通" : "未连接"}'
        : draft.sending
        ? '正在发送…'
        : draft.feedback ??
              (!draft.materials.every(widget.materials.containsKey)
                  ? '请检查共享材料'
                  : (draft.topic ?? widget.title).trim().isEmpty
                  ? '请填写讨论主题'
                  : null);
    return SafeArea(
      child: PartnerReadingPane(
        child: LayoutBuilder(
          builder: (context, bounds) {
            final narrow = bounds.maxWidth < 440;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                PartnerPageHeader(
                  title: '事项讨论',
                  subtitle: widget.title.characters.length > 42
                      ? '${widget.title.characters.take(42)}…'
                      : widget.title,
                  leading: IconButton(
                    tooltip: '返回事项',
                    icon: const Icon(AppIcons.arrowLeft),
                    onPressed: widget.onBack,
                  ),
                  actions: [
                    if (_connected && _group)
                      AppButton(
                        variant: AppButtonVariant.text,
                        label: '群聊协作',
                        onPressed: () async {
                          final groups = WorkGroups(
                            widget.connection.request,
                            allowed: () => mounted && widget.connection.ready,
                          );
                          final group = await groups.create(
                            context,
                            workId: widget.workId,
                          );
                          if (context.mounted && group != null) {
                            await groups.open(context, group);
                          }
                        },
                      ),
                    AppButton(
                      variant: AppButtonVariant.text,
                      label: '问伙伴',
                      onPressed: () => widget.onAsk(widget.title),
                    ),
                  ],
                ),
                AppSegmentedControl<DesktopDiscussionMode>(
                  placement: SegmentedPlacement.formField,
                  segments: const [
                    SegmentItem(
                      value: DesktopDiscussionMode.group,
                      label: '发给全群',
                    ),
                    SegmentItem(
                      value: DesktopDiscussionMode.directed,
                      label: '指定成员',
                    ),
                    SegmentItem(
                      value: DesktopDiscussionMode.private,
                      label: '私聊',
                    ),
                  ],
                  selected: {_work.mode},
                  onSelectionChanged: (values) {
                    if (values.isNotEmpty) _switch(values.first);
                  },
                ),
                Expanded(
                  child: ListView(
                    key: PageStorageKey((
                      widget.workId,
                      _work.mode,
                      _work.peer,
                    )),
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.md,
                    ),
                    children: [
                      _roster(),
                      if (!pendingTarget) ...[
                        const SizedBox(height: AppSpacing.lg),
                        _Topic(
                          key: ObjectKey(draft),
                          draft: draft,
                          initial: widget.title,
                          changed: () => setState(() {}),
                        ),
                        const SizedBox(height: AppSpacing.lg),
                        if (history.isNotEmpty) ...[
                          Divider(color: context.tokenColors.dividerSubtle),
                          for (final item in history)
                            _message(item, bounds.maxWidth),
                        ],
                      ],
                    ],
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle,
                    style: context.textTheme.bodySmall?.copyWith(
                      color: context.tokenColors.textSecondary,
                    ),
                  ),
                Row(
                  children: [
                    Icon(
                      _private
                          ? AppIcons.lock
                          : _group
                          ? AppIcons.users
                          : AppIcons.user,
                      size: AppIconSize.sm,
                      color: context.tokenColors.textSecondary,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Tooltip(
                        message: _scope,
                        child: Text(
                          _scope,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.textTheme.bodyMedium,
                        ),
                      ),
                    ),
                    AppButton(
                      variant: AppButtonVariant.text,
                      label: draft.materials.isEmpty
                          ? '共享范围'
                          : '共享 ${draft.materials.length} 份材料',
                      onPressed: pendingTarget || draft.sending
                          ? null
                          : _preview,
                    ),
                  ],
                ),
                _Composer(
                  key: ValueKey((draft, draft.revision)),
                  draft: draft,
                  canSend: _canSend,
                  enabled: !pendingTarget && !draft.sending,
                  hint: pendingTarget
                      ? '请先选择收件人'
                      : !_connected
                      ? '先写下草稿…'
                      : _private
                      ? '写一条私信…'
                      : '说说你的想法…',
                  onSend: _send,
                  onChanged: () => setState(() {
                    draft.feedback = null;
                  }),
                  onAttach: _preview,
                  compact: narrow || bounds.maxHeight < 520,
                ),
                const SizedBox(height: AppSpacing.lg),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Topic extends StatefulWidget {
  const _Topic({
    super.key,
    required this.draft,
    required this.initial,
    required this.changed,
  });
  final _Draft draft;
  final String initial;
  final VoidCallback changed;
  @override
  State<_Topic> createState() => _TopicState();
}

class _TopicState extends State<_Topic> {
  late final _controller = TextEditingController(
    text: widget.draft.topic ?? widget.initial,
  );
  @override
  void didUpdateWidget(_Topic oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.draft.topic == null && oldWidget.initial != widget.initial) {
      _controller.text = widget.initial;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppInput(
    controller: _controller,
    label: '讨论主题',
    hint: '想一起讨论什么？',
    enabled: !widget.draft.sending,
    onChanged: (value) {
      widget.draft.topic = value;
      widget.draft.feedback = null;
      widget.changed();
    },
  );
}

class _Composer extends StatefulWidget {
  const _Composer({
    super.key,
    required this.draft,
    required this.canSend,
    required this.enabled,
    required this.hint,
    required this.onSend,
    required this.onChanged,
    required this.onAttach,
    required this.compact,
  });
  final _Draft draft;
  final bool canSend, enabled, compact;
  final String hint;
  final VoidCallback onSend, onChanged, onAttach;
  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _focus = FocusNode();
  late final _text = TextEditingController(text: widget.draft.text)
    ..addListener(_edit);
  void _edit() {
    if (widget.draft.text == _text.text) return;
    final wasEmpty = widget.draft.text.trim().isEmpty;
    widget.draft.text = _text.text;
    if (wasEmpty != _text.text.trim().isEmpty ||
        widget.draft.feedback != null) {
      widget.onChanged();
    }
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppChatComposerField(
    controller: _text,
    focusNode: _focus,
    hintText: widget.hint,
    hasInput: widget.canSend,
    enabled: widget.enabled,
    fieldKey: const ValueKey('discussion.body'),
    sendKey: const ValueKey('discussion.send'),
    onSend: widget.onSend,
    maxLines: widget.compact ? 2 : 5,
    submitOnEnter: false,
    tooltipAttach: '选择共享材料',
    onAttach: widget.enabled ? widget.onAttach : null,
  );
}
