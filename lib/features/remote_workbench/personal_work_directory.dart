/// 会话目录里的工作区正文：不自行滚动，直接嵌在共用抽屉中。
///
/// 这里只画目录内容，抽屉、底栏、页面搜索和左上入口由宿主负责。
/// 负责人排在会话之前，分组开合只影响本目录；数据与动作全部注入。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_info_pill.dart';
import '../../widgets/common/partner_surface.dart';
import '../leads/presentation/lead_avatar.dart';

/// 电脑目录的读取状态。断线不等于没有工作区。
enum PersonalDirectoryConnection { online, connecting, offline }

/// 会话来源。手开与受派共用一套行，只在副标题里说明来源。
enum PersonalSessionOrigin { self, dispatched, unknown }

/// 会话行的唯一状态标记，优先级与现有远控列表一致。
enum PersonalSessionMark { none, pending, running, unread, unknown }

/// 一位负责人的目录投影；配色只认名册里的 paletteKey。
@immutable
class PersonalWorkspaceLead {
  const PersonalWorkspaceLead({
    required this.id,
    required this.name,
    required this.paletteKey,
    this.mandate = '',
    this.statusLabel,
    this.pinned = false,
  });

  final String id;
  final String name;

  /// 负责人名册里的配色键，原样交给 [LeadAvatar]。
  final String paletteKey;

  /// 长期职责，显示在姓名下方。
  final String mandate;

  /// 在任、暂停、待移交等状态；在任不重复显示。
  final String? statusLabel;

  /// 常用负责人置顶；同一人跨工作区仍对应同一段对话。
  final bool pinned;
}

/// 一场真实存在的工作会话。
@immutable
class PersonalWorkSession {
  const PersonalWorkSession({
    required this.id,
    required this.title,
    this.icon,
    this.origin = PersonalSessionOrigin.self,
    this.dispatchedBy,
    this.executorLabel,
    this.updatedLabel,
    this.updated = 0,
    this.mark = PersonalSessionMark.none,
    this.readOnly = false,
    this.depth = 0,
  });

  final String id;
  final String title;

  /// 实际执行工具或工作区图形；为空时按来源给默认图形。
  final IconData? icon;
  final PersonalSessionOrigin origin;

  /// 受派会话的委托人姓名；手开会话为空。
  final String? dispatchedBy;

  /// Codex、Antigravity 等实际执行来源。
  final String? executorLabel;

  /// 已由宿主格式化好的时间，例如「刚才」。
  final String? updatedLabel;
  final int updated;
  final PersonalSessionMark mark;

  /// 电脑端被占用或只能查看时为真；仍可点开历史。
  final bool readOnly;

  /// 主从关系最多缩进一级；大于零按一级处理。
  final int depth;
}

/// 一个工作区在目录里的完整内容。
@immutable
class PersonalWorkspaceGroup {
  const PersonalWorkspaceGroup({
    required this.id,
    required this.title,
    this.path,
    this.leads = const <PersonalWorkspaceLead>[],
    this.sessions = const <PersonalWorkSession>[],
    this.pinned = false,
    this.expanded = true,
    this.hasMore = false,
  });

  final String id;
  final String title;

  /// 电脑上的实际目录；没有关联目录时为空。
  final String? path;
  final List<PersonalWorkspaceLead> leads;
  final List<PersonalWorkSession> sessions;
  final bool pinned;

  /// 首次出现时的展开状态；之后由目录自己记住开合。
  final bool expanded;
  final bool hasMore;
}

/// 共用抽屉里的工作区目录正文。
///
/// 没有自己的滚动视图：外层抽屉负责滚动。离线时保留上次读取的分组，
/// 只禁用确实需要电脑在线的新建动作。
class PersonalWorkDirectory extends StatefulWidget {
  const PersonalWorkDirectory({
    super.key,
    required this.groups,
    this.connection = PersonalDirectoryConnection.online,
    this.connectionNote,
    this.selectedGroupId,
    this.selectedLeadId,
    this.selectedSessionId,
    this.onRetry,
    this.onOpenAllWorkspaces,
    this.onBrowseComputer,
    this.onCreateWorkspace,
    this.onOpenWorkspaceFiles,
    this.onNewSession,
    this.onOpenLead,
    this.onOpenSession,
    this.onMoreSessions,
    this.onToggleGroup,
  });

  final List<PersonalWorkspaceGroup> groups;
  final PersonalDirectoryConnection connection;

  /// 断线原因或上次读取时间；为空时用固定说明。
  final String? connectionNote;

  final String? selectedGroupId;
  final String? selectedLeadId;
  final String? selectedSessionId;

  final VoidCallback? onRetry;
  final VoidCallback? onOpenAllWorkspaces;

  /// 从电脑文件夹开始新建工作区；也是目录头部的加号。
  final VoidCallback? onBrowseComputer;

  /// 只先建名称、稍后关联文件夹。
  final VoidCallback? onCreateWorkspace;

  /// 点工作区名称进入本区文件。
  final ValueChanged<PersonalWorkspaceGroup>? onOpenWorkspaceFiles;

  /// 在本区新建会话。
  final ValueChanged<PersonalWorkspaceGroup>? onNewSession;
  final ValueChanged<PersonalWorkspaceGroup>? onMoreSessions;

  final void Function(PersonalWorkspaceGroup group, PersonalWorkspaceLead lead)?
  onOpenLead;

  final void Function(
    PersonalWorkspaceGroup group,
    PersonalWorkSession session,
  )?
  onOpenSession;

  final void Function(PersonalWorkspaceGroup group, bool expanded)?
  onToggleGroup;

  @override
  State<PersonalWorkDirectory> createState() => _PersonalWorkDirectoryState();
}

class _PersonalWorkDirectoryState extends State<PersonalWorkDirectory> {
  final Map<String, bool> _expanded = <String, bool>{};

  @override
  void didUpdateWidget(covariant PersonalWorkDirectory oldWidget) {
    super.didUpdateWidget(oldWidget);
    final Set<String> ids = <String>{
      for (final PersonalWorkspaceGroup group in widget.groups) group.id,
    };
    _expanded.removeWhere((String id, bool _) => !ids.contains(id));
  }

  bool _isExpanded(PersonalWorkspaceGroup group) =>
      _expanded[group.id] ?? group.expanded;

  void _toggle(PersonalWorkspaceGroup group) {
    final bool next = !_isExpanded(group);
    setState(() => _expanded[group.id] = next);
    widget.onToggleGroup?.call(group, next);
  }

  List<PersonalWorkspaceLead> _orderedLeads(List<PersonalWorkspaceLead> leads) {
    return <PersonalWorkspaceLead>[
      for (final PersonalWorkspaceLead lead in leads)
        if (lead.pinned) lead,
      for (final PersonalWorkspaceLead lead in leads)
        if (!lead.pinned) lead,
    ];
  }

  String _groupSubtitle(PersonalWorkspaceGroup group) {
    final String path = (group.path ?? '').trim();
    return <String>[
      if (group.pinned) '常用',
      path.isEmpty ? '未关联目录' : path,

    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final bool online = widget.connection == PersonalDirectoryConnection.online;
    final bool canAdd =
        online &&
        (widget.onBrowseComputer != null || widget.onCreateWorkspace != null);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (!online) ...<Widget>[
          _ConnectionRow(
            connection: widget.connection,
            note: widget.connectionNote,
            onRetry: widget.onRetry,
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        _DirectoryHeader(
          count: widget.groups.length,
          onOpenAll: widget.onOpenAllWorkspaces,
          onAdd: canAdd
              ? (widget.onBrowseComputer ?? widget.onCreateWorkspace)
              : null,
        ),
        if (widget.groups.isEmpty && online)
          AppEmptyState(
            key: const ValueKey<String>('personal.directory.empty-online'),
            title: '还没有工作区',
            size: EmptyStateSize.section,
            showIcon: false,
            primaryActionLabel: widget.onBrowseComputer != null
                ? '选择电脑文件夹'
                : (widget.onCreateWorkspace != null ? '新建工作区' : null),
            onPrimaryAction:
                widget.onBrowseComputer ?? widget.onCreateWorkspace,
            secondaryActionLabel:
                widget.onBrowseComputer != null &&
                    widget.onCreateWorkspace != null
                ? '只建名称'
                : null,
            onSecondaryAction: widget.onBrowseComputer != null
                ? widget.onCreateWorkspace
                : null,
          )
        else
          for (int i = 0; i < widget.groups.length; i += 1) ...<Widget>[
            _buildGroup(context, widget.groups[i], online: online),
            if (i != widget.groups.length - 1)
              const SizedBox(height: AppSpacing.xs),
          ],
      ],
    );
  }

  Widget _buildGroup(
    BuildContext context,
    PersonalWorkspaceGroup group, {
    required bool online,
  }) {
    final tokens = context.tokenColors;
    final bool expanded = _isExpanded(group);
    final List<Widget> rows = <Widget>[
      for (final PersonalWorkspaceLead lead in _orderedLeads(group.leads))
        _leadRow(group, lead),
      for (final PersonalWorkSession session in group.sessions)
        _sessionRow(context, group, session),
      if (group.hasMore && widget.onMoreSessions != null)
        PartnerActionRow(
          title: '查看更多会话',
          icon: AppIcons.history,
          onTap: () => widget.onMoreSessions!(group),
        ),
    ];
    if (rows.isEmpty) {
      rows.add(
        PartnerActionRow(
          key: ValueKey<String>('personal.directory.group.${group.id}.empty'),
          icon: AppIcons.editSquare,
          title: '还没有工作会话',
          subtitle: online ? '可以在这里新建一场' : '连上电脑后可以新建',
          onTap: online && widget.onNewSession != null
              ? () => widget.onNewSession!(group)
              : null,
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        PartnerActionRow(
          key: ValueKey<String>('personal.directory.group.${group.id}'),
          title: group.title,
          subtitle: _groupSubtitle(group),
          icon: AppIcons.folder,
          selected: group.id == widget.selectedGroupId,
          directoryEntry: true,
          onTap: widget.onOpenWorkspaceFiles == null
              ? null
              : () => widget.onOpenWorkspaceFiles!(group),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              AppButton.iconButton(
                key: ValueKey<String>(
                  'personal.directory.group.${group.id}.new-session',
                ),
                iconData: AppIcons.add,
                semanticLabel: online ? '在本区新建会话' : '连上电脑后可新建会话',
                onPressed: online && widget.onNewSession != null
                    ? () => widget.onNewSession!(group)
                    : null,
              ),
              AppButton.iconButton(
                key: ValueKey<String>(
                  'personal.directory.group.${group.id}.toggle',
                ),
                iconData: expanded
                    ? AppIcons.chevronDown
                    : AppIcons.chevronRight,
                semanticLabel: expanded
                    ? '收起${group.title}'
                    : '展开${group.title}',
                onPressed: () => _toggle(group),
              ),
            ],
          ),
        ),
        if (expanded)
          Container(
            key: ValueKey<String>(
              'personal.directory.group.${group.id}.children',
            ),
            margin: const EdgeInsets.only(left: AppSpacing.lg),
            padding: const EdgeInsets.only(left: AppSpacing.sm),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: tokens.dividerSubtle,
                  width: AppSpacing.dividerWidth,
                ),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (int i = 0; i < rows.length; i += 1) ...<Widget>[
                  rows[i],
                  if (i != rows.length - 1)
                    const SizedBox(height: AppSpacing.hairline),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _leadRow(PersonalWorkspaceGroup group, PersonalWorkspaceLead lead) {
    final tokens = context.tokenColors;
    final String status = (lead.statusLabel ?? '').trim();
    final String mandate = lead.mandate.trim();
    final String subtitle = <String>[
      mandate.isEmpty ? '负责人' : mandate,
      if (status.isNotEmpty && status != '在任') status,
    ].join(' · ');
    final bool openable = widget.onOpenLead != null;
    return PartnerActionRow(
      key: ValueKey<String>('personal.directory.lead.${group.id}.${lead.id}'),
      title: lead.name,
      subtitle: subtitle,
      leading: LeadAvatar(paletteKey: lead.paletteKey),
      selected: lead.id == widget.selectedLeadId,
      trailing: lead.pinned || openable
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (lead.pinned)
                  const AppInfoPill(
                    label: '常用',
                    tone: AppInfoPillTone.tertiary,
                    compact: true,
                  ),
                if (lead.pinned && openable)
                  const SizedBox(width: AppSpacing.xs),
                if (openable)
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.sm,
                    color: tokens.textTertiary,
                  ),
              ],
            )
          : null,
      onTap: openable ? () => widget.onOpenLead!(group, lead) : null,
    );
  }

  Widget _sessionRow(
    BuildContext context,
    PersonalWorkspaceGroup group,
    PersonalWorkSession session,
  ) {
    final tokens = context.tokenColors;
    final String dispatcher = (session.dispatchedBy ?? '').trim();
    final String origin = session.origin == PersonalSessionOrigin.dispatched
        ? (dispatcher.isEmpty ? '受派会话' : '由 $dispatcher 派出')
        : session.origin == PersonalSessionOrigin.self
        ? '手开会话'
        : '';
    final String executor = (session.executorLabel ?? '').trim();
    final String updated = (session.updatedLabel ?? '').trim();
    final String subtitle = <String>[
      if (executor.isNotEmpty) executor,
      if (origin.isNotEmpty) origin,
      if (session.readOnly) '仅可查看',
      if (updated.isNotEmpty) updated,
    ].join(' · ');
    final Widget? mark = switch (session.mark) {
      PersonalSessionMark.unknown => const AppInfoPill(
        label: '结果未知',
        tone: AppInfoPillTone.warning,
        compact: true,
        legibleText: true,
      ),
      PersonalSessionMark.pending => const AppInfoPill(
        label: '待确认',
        tone: AppInfoPillTone.warning,
        compact: true,
        legibleText: true,
      ),
      PersonalSessionMark.running => const AppInfoPill(
        label: '进行中',
        tone: AppInfoPillTone.success,
        compact: true,
        legibleText: true,
      ),
      PersonalSessionMark.unread => const AppInfoPill(
        label: '未读',
        tone: AppInfoPillTone.primary,
        compact: true,
        legibleText: true,
      ),
      PersonalSessionMark.none => null,
    };
    final bool openable = widget.onOpenSession != null;
    final Widget row = PartnerActionRow(
      key: ValueKey<String>(
        'personal.directory.session.${group.id}.${session.id}',
      ),
      title: session.title,
      subtitle: subtitle.isEmpty ? null : subtitle,
      icon:
          session.icon ??
          (session.origin == PersonalSessionOrigin.dispatched
              ? AppIcons.gitBranch
              : AppIcons.messages),
      selected: session.id == widget.selectedSessionId,
      trailing: mark == null && !openable
          ? null
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ?mark,
                if (mark != null && openable)
                  const SizedBox(width: AppSpacing.xs),
                if (openable)
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.sm,
                    color: tokens.textTertiary,
                  ),
              ],
            ),
      onTap: openable ? () => widget.onOpenSession!(group, session) : null,
    );
    if (session.depth <= 0) return row;
    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.lg),
      child: row,
    );
  }
}

class _DirectoryHeader extends StatelessWidget {
  const _DirectoryHeader({required this.count, this.onOpenAll, this.onAdd});

  final int count;
  final VoidCallback? onOpenAll;
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              count == 0 ? '工作区' : '工作区 · $count 个',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: tokens.textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (onOpenAll != null)
            AppButton(
              label: '全部',
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              onPressed: onOpenAll,
            ),
          if (onAdd != null)
            AppButton.iconButton(
              key: const ValueKey<String>('personal.directory.add'),
              iconData: AppIcons.add,
              semanticLabel: '从电脑文件夹新建工作区',
              onPressed: onAdd,
            ),
        ],
      ),
    );
  }
}

class _ConnectionRow extends StatelessWidget {
  const _ConnectionRow({
    required this.connection,
    required this.note,
    required this.onRetry,
  });

  final PersonalDirectoryConnection connection;
  final String? note;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final bool offline = connection == PersonalDirectoryConnection.offline;
    final String reason = (note ?? '').trim();
    return PartnerActionRow(
      key: const ValueKey<String>('personal.directory.connection'),
      icon: offline ? AppIcons.cloudOff : AppIcons.cloud,
      title: offline ? '电脑暂时不在线' : '正在连接电脑',
      subtitle: reason.isNotEmpty
          ? reason
          : (offline ? '目录保留上次读取的内容' : '连上后会自动更新'),
      trailing: onRetry == null
          ? null
          : AppInfoPill(
              label: '重试',
              tone: offline ? AppInfoPillTone.error : AppInfoPillTone.warning,
              compact: true,
              legibleText: true,
            ),
      onTap: onRetry,
    );
  }
}
