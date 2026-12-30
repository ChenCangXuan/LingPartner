import 'dart:async';
import 'dart:convert';

import '../../core/partner/companion_profile.dart';
import '../../widgets/common/app_center_dialog.dart';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../leads/presentation/lead_avatar.dart';
import '../leads/presentation/workspace_lead_page.dart';
import '../task/presentation/cockpit/work_discussion_groups.dart';
import '../../desktop/local_rpc_types.dart' show DesktopWorkCall;
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart' show PartnerTheme;
import '../../remote/partner_link/partner_office_reads.dart';
import '../../remote/partner_link/partner_work_cache.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_link_runtime.dart';
import '../../remote/partner_link/partner_link_transport.dart';
import '../../remote/partner_link/partner_work_preview.dart';
import '../../widgets/common/partner_file_cards.dart';
import '../../widgets/common/connected_computer_line.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_message_bubble.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_chat_composer_field.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import '../../widgets/common/partner_group_mark.dart';
import 'session_directory_actions.dart';
import 'personal_work_directory.dart';
import 'office_tool_manager.dart';

part 'partner_office_connection.dart';
part 'partner_office_files.dart';
part 'partner_office_thread_view.dart';
part 'partner_office_thread.dart';
part 'partner_office_lead_work.dart';
part 'partner_office_team.dart';

/// Keep the parent route and its unsent draft alive until the user returns.
Future<void> _pushOfficePage(NavigatorState navigator, Widget page) =>
    navigator.push(MaterialPageRoute<void>(builder: (_) => page));

/// Both navigation shells present the very same workspaces and threads.
/// Retain the paired request instance while a detail is open: a new pairing
/// cannot receive a draft composed for a previous computer.
class PartnerOfficeDirectory extends StatefulWidget {
  const PartnerOfficeDirectory({
    super.key,
    required this.pageContext,
    this.close,
    this.request,
    this.onPair,
    this.onOpenAll,
    this.onAdd,
    this.session,
    this.onLead,
    this.hub = false,
    this.desktopCall,
    this.query = '',
    this.people = const [],
    this.openPage,
    this.actions,
  });
  final BuildContext pageContext;
  final bool hub;
  final DesktopWorkCall? desktopCall;
  final String query;
  final List<PersonalWorkspaceLead> people;
  final Future<void> Function(Widget page)? openPage;
  final SessionDirectoryActions? actions;
  final OfficeRequest? request;
  final Future<void> Function(OfficeRequest)? onAdd;
  final String? session;
  final VoidCallback? close, onPair, onOpenAll;
  final ValueChanged<String>? onLead;
  @override
  State<PartnerOfficeDirectory> createState() => _OfficeDirectoryState();
}

class _OfficeDirectoryState extends State<PartnerOfficeDirectory> {
  OfficeRequest? _request;
  PartnerWorkPreview? _preview;
  List<OfficeData> _roots = [];
  String? _error;
  bool _loading = false;
  int _epoch = 0;
  WorkGroups? _groupService;
  String? _groupIssue;
  List<WorkGroup> _rooms = const [];
  void _setGroups(WorkGroups? service, List<WorkGroup> rooms, String? issue) {
    setState(() {
      _groupService = service;
      _rooms = rooms;
      _groupIssue = issue;
    });
  }

  void _clearGroups() {
    _groupService = null;
    _rooms = const [];
    _groupIssue = null;
  }

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(PartnerOfficeDirectory old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session ||
        (old.request == null) != (widget.request == null)) {
      _clearGroups();
      _roots = [];
      _request = null;
      _preview = null;
      _refresh();
    }
  }

  Future<void> _refresh() async {
    final epoch = ++_epoch;
    _loading = true;
    var verified = widget.request != null;
    try {
      final preview = widget.request == null
          ? await _phonePreview(widget.session)
          : null;
      if (!mounted || epoch != _epoch) return;
      if (_preview != null &&
          preview != null &&
          !preview.credential.isSameCredential(_preview!.credential)) {
        _clearGroups();
        _roots = [];
        _request = null;
      }
      _preview = preview;
      verified = true;
      final OfficeRequest request =
          widget.request ??
          (params) => PartnerOfficeReads.request(
            preview!,
            const PartnerLinkTcpTransportConnector(),
            params,
          );
      final stamp = DateTime.now().microsecondsSinceEpoch;
      if (preview != null && _roots.isEmpty) {
        unawaited(_restoreDirectory(preview, request, epoch));
      }
      final data = await _call(request, {'action': 'list'});
      if (!mounted || epoch != _epoch) {
        return;
      }
      final roots = <String, OfficeData>{};
      for (final item in (data['roots'] as List).cast<OfficeData>()) {
        roots[item['rootId'] as String] = Map.of(item);
      }
      _roots = roots.values.toList();
      _request = request;
      if (widget.hub && (preview != null || widget.desktopCall != null)) {
        unawaited(_loadGroups(epoch, request));
      }
      if (preview != null) {
        unawaited(
          PartnerWorkCache.instance
              .writeOfficeRoots(preview, _roots, order: stamp)
              .catchError((Object _) {}),
        );
      }
      _error = null;
    } catch (e) {
      if (mounted && epoch == _epoch) {
        _clearGroups();
        if (!verified || e is PartnerLinkRefusal) {
          _roots = [];
          _request = null;
          _preview = null;
        }
        _error = _notice(e);
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _restoreDirectory(
    PartnerWorkPreview preview,
    OfficeRequest request,
    int epoch,
  ) async {
    try {
      final archive = await PartnerLinkRuntime.libraryFor(preview);
      final last =
          await archive?.roots() ??
          (await PartnerWorkCache.instance.readOfficeRoots(preview))?.value;
      if (!mounted ||
          epoch != _epoch ||
          last == null ||
          _preview != preview ||
          (!_loading && _error == null) ||
          _roots.isNotEmpty) {
        return;
      }
      setState(() {
        _roots = last;
        _request = request;
      });
    } on Object {
      // 本地快照不可读时仍使用正在进行的实时请求。
    }
  }

  Future<void> _show(Widget page) async {
    final navigator = Navigator.of(widget.pageContext);
    widget.close?.call();
    if (widget.openPage case final open?) {
      await open(page);
    } else {
      await _pushOfficePage(navigator, page);
    }
    if (mounted) {
      await _refresh();
    }
  }

  final _loadingMore = <String>{};
  Future<void> _more(PersonalWorkspaceGroup group) async {
    if (!_loadingMore.add(group.id)) return;
    final data = _find(group);
    final epoch = _epoch;
    try {
      final visible = (data['sessions'] as List).cast<OfficeData>();
      final reply = await _call(_request!, {
        'action': 'threads',
        'root': group.id,
        'cursor': visible.length,
      });
      if (!mounted || epoch != _epoch) return;
      final page = (reply['sessions'] as List).cast<OfficeData>();
      final merged = {
        for (final item in [...visible, ...page]) item['id']: item,
      };
      setState(() {
        data['sessions'] = merged.values.toList();
        data['more'] = page.length == 40 && merged.length > visible.length;
        _error = null;
      });
    } catch (e) {
      if (mounted && epoch == _epoch) setState(() => _error = _notice(e));
    } finally {
      _loadingMore.remove(group.id);
    }
  }

  OfficeData _find(PersonalWorkspaceGroup g) =>
      _roots.singleWhere((root) => root['rootId'] == g.id);
  Iterable<OfficeData> _unique(Object? rows, {bool sessions = false}) {
    final items = <String, OfficeData>{};
    for (final row in (rows as List? ?? const []).whereType<OfficeData>()) {
      final id = row['id'];
      if (id is! String || id.trim().isEmpty) continue;
      if (sessions &&
          (row['parentId'] != null ||
              row['subagent'] == true ||
              row['kind'] == 'subagent')) {
        continue;
      }
      if (items.containsKey(id) &&
          ((items[id]!['updated'] as int? ?? 0) >=
              (row['updated'] as int? ?? 0))) {
        continue;
      }
      items[id] = row;
    }
    return items.values;
  }

  List<PersonalWorkspaceGroup> _groups() => [
    for (final r in _roots)
      PersonalWorkspaceGroup(
        id: r['rootId'] as String,
        hasMore: r['more'] == true,
        title: r['name'] as String,
        path: r['path'] as String?,
        leads: [
          for (final lead in _unique(r['leads']))
            PersonalWorkspaceLead(
              id: lead['id'] as String,
              name: lead['name'] as String,
              paletteKey: lead['avatarKey'] as String,
              mandate: lead['mandate'] as String? ?? '',
            ),
        ],
        sessions: [
          for (final row in _unique(r['sessions'], sessions: true))
            PersonalWorkSession(
              id: row['id'] as String,
              title: row['title'] as String,
              updated: row['updated'] as int? ?? 0,
              origin: switch (row['origin']) {
                'self' => PersonalSessionOrigin.self,
                'dispatched' => PersonalSessionOrigin.dispatched,
                _ => PersonalSessionOrigin.unknown,
              },
              dispatchedBy: row['dispatchedBy'] as String?,
              executorLabel: _toolLabel(row['provider']),
              mark: switch (row['state']) {
                'waiting' => PersonalSessionMark.pending,
                'unknown' => PersonalSessionMark.unknown,
                'running' ||
                'sending' ||
                'starting' => PersonalSessionMark.running,
                _ => PersonalSessionMark.none,
              },
            ),
        ],
      ),
  ];

  SessionDirectoryActions? get _actions =>
      widget.actions ?? SessionDirectoryActions.maybeOf(context);

  void _openSession(PersonalWorkspaceGroup group, PersonalWorkSession session) {
    _show(
      _OfficeThread(
        request: _request!,
        root: _find(group),
        id: session.id,
        preview: _preview,
      ),
    );
  }

  void _leave(VoidCallback action) {
    widget.close?.call();
    action();
  }

  void _openLead(PersonalWorkspaceGroup? group, PersonalWorkspaceLead lead) {
    if ((widget.hub ? _actions?.openLead : null) case final open?) {
      _leave(() => open(lead.id, group?.id));
      return;
    }
    if (group == null) {
      widget.onLead?.call(lead.id);
      return;
    }
    _show(
      _OfficeThread(
        request: _request!,
        root: _find(group),
        id: lead.id,
        lead: lead,
        preview: _preview,
        onProfile: widget.onLead,
      ),
    );
  }

  Widget _heading(
    String title,
    String tooltip,
    VoidCallback? add, {
    bool local = false,
  }) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.sm,
      AppSpacing.md,
      AppSpacing.sm,
      AppSpacing.xs,
    ),
    child: Row(
      children: [
        Expanded(
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: context.tokenColors.textSecondary,
              ),
            ),
          ),
        ),
        if (add != null)
          AppButton.iconButton(
            iconData: AppIcons.add,
            semanticLabel: tooltip,
            onPressed: local ? add : () => _leave(add),
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final roots = _groups();
    if (!widget.hub) return _workspaces(roots);
    final actions = _actions;
    final query = widget.query.trim().toLowerCase();
    bool matches(String title) => title.toLowerCase().contains(query);
    final people = <String, PersonalWorkspaceLead>{
      for (final root in roots)
        for (final lead in root.leads) lead.id: lead,
      for (final lead in widget.people) lead.id: lead,
      if (actions?.openLead != null)
        for (final lead in actions!.leads)
          lead.id: PersonalWorkspaceLead(
            id: lead.id,
            name: lead.name,
            paletteKey: lead.avatarKey,
          ),
    };
    final groups = {
      for (final room in _rooms) room.id: room.name,
      if (actions?.openGroup != null)
        for (final group in actions!.groups) group.id: group.name,
    };
    if (_request == null &&
        roots.isEmpty &&
        people.isEmpty &&
        groups.isEmpty &&
        actions?.assignLead == null &&
        actions?.createGroup == null &&
        actions?.error == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _workspaces(roots),
          if (!_loading && widget.onPair != null) ...[
            _empty('连接电脑后，就能在这里打开工作区、找负责人、发起群聊或继续最近的会话。'),
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                variant: AppButtonVariant.neutralText,
                label: '电脑与配对',
                onPressed: () => _leave(widget.onPair!),
              ),
            ),
          ],
        ],
      );
    }
    final recent =
        [
          for (final root in roots)
            for (final session in root.sessions)
              if (matches(
                [root.title, session.title, ?session.executorLabel].join(' '),
              ))
                (root, session),
        ]..sort((a, b) {
          final time = b.$2.updated.compareTo(a.$2.updated);
          return time != 0 ? time : a.$2.id.compareTo(b.$2.id);
        });
    final seen = <String>{};
    final rows = <Widget>[
      if (query.isEmpty || _error != null && roots.isEmpty)
        _workspaces(roots)
      else
        for (final root in roots)
          if (matches([root.title, ?root.path].join(' ')))
            PartnerActionRow(
              title: root.title,
              subtitle: root.path,
              icon: AppIcons.folder,
              onTap: () => _show(
                PartnerOfficeFolderPicker(
                  request: _request!,
                  root: _find(root),
                  preview: _preview,
                  workspaceLeadPage: actions?.workspaceLeadPage,
                ),
              ),
            ),
      if (query.isEmpty)
        _heading(
          '负责人',
          '指定负责人',
          actions?.assignLead ??
              (_request != null && _error == null && !_loading
                  ? _assignLead
                  : null),
          local: actions?.assignLead == null,
        ),
      if (query.isEmpty &&
          people.isEmpty &&
          (actions?.assignLead != null || _request != null) &&
          !_loading &&
          _error == null &&
          actions?.error == null)
        _empty('还没有负责人'),
      for (final lead in people.values)
        if (matches(lead.name)) _person(lead, roots),
      if (query.isEmpty)
        _heading(
          '群聊',
          '发起群聊',
          actions?.createGroup ?? (_groupService == null ? null : _createGroup),
          local: actions?.createGroup == null,
        ),
      if (_groupIssue case final issue?)
        PartnerActionRow(title: issue, icon: AppIcons.refresh, onTap: _refresh),
      if (query.isEmpty &&
          groups.isEmpty &&
          (actions?.createGroup != null || _groupService != null) &&
          actions?.error == null)
        _empty('还没有群聊'),
      for (final group in groups.entries)
        if (matches(group.value))
          PartnerActionRow(
            title: group.value,
            leading: const PartnerGroupMark(),
            onTap: () {
              final room = _rooms.where((r) => r.id == group.key).firstOrNull;
              if (room != null && _groupService != null) {
                _show(_groupService!.page(room));
              } else if (actions?.openGroup case final open?) {
                _leave(() => open(group.key));
              }
            },
          ),
      if (actions?.error case final message?)
        PartnerActionRow(
          title: message,
          icon: AppIcons.history,
          onTap: actions?.retry,
        ),
      if (query.isEmpty) _heading('最近会话', '', null),
      if (query.isEmpty && recent.isEmpty && !_loading && _error == null)
        _empty('还没有工作会话'),
      for (final (root, session) in recent)
        if ((query.isNotEmpty || seen.length < 10) && seen.add(session.id))
          PartnerActionRow(
            title: session.title,
            icon: AppIcons.messages,
            subtitle: [
              root.title,
              ?session.executorLabel,
              if (session.mark == PersonalSessionMark.pending) '待确认',
              if (session.mark == PersonalSessionMark.unknown) '结果未知',
              if (session.mark == PersonalSessionMark.running) '进行中',
            ].join(' · '),
            onTap: () => _openSession(root, session),
          ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...rows,
        if (rows.isEmpty)
          const Padding(
            padding: EdgeInsets.all(AppSpacing.lg),
            child: Text('没有匹配的项目'),
          ),
      ],
    );
  }

  Widget _empty(String label) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.sm,
      vertical: AppSpacing.xs,
    ),
    child: Text(
      label,
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: context.tokenColors.textSecondary),
    ),
  );

  Widget _person(
    PersonalWorkspaceLead lead,
    List<PersonalWorkspaceGroup> roots,
  ) {
    final linked = roots
        .where((g) => g.leads.any((l) => l.id == lead.id))
        .toList();
    final direct = _actions?.openLead != null;
    return PartnerActionRow(
      title: lead.name,
      leading: LeadAvatar(
        paletteKey: lead.paletteKey,
        size: LeadAvatar.signatureSize,
      ),
      subtitle: linked.isEmpty && !direct ? '查看负责人资料' : null,
      onTap: () async {
        if (linked.length < 2 || direct) {
          _openLead(linked.length == 1 ? linked.first : null, lead);
          return;
        }
        final scope = await showModalBottomSheet<PersonalWorkspaceGroup>(
          context: context,
          builder: (sheet) => SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final root in linked)
                  PartnerActionRow(
                    title: root.title,
                    subtitle: root.path,
                    icon: AppIcons.folder,
                    onTap: () => Navigator.pop(sheet, root),
                  ),
              ],
            ),
          ),
        );
        if (mounted &&
            scope != null &&
            _roots.any((r) => r['rootId'] == scope.id)) {
          _openLead(scope, lead);
        }
      },
    );
  }

  Widget _workspaces(List<PersonalWorkspaceGroup> groups) {
    final request = _request;
    if (_loading && request == null) {
      return const LinearProgressIndicator();
    }
    if (request == null) {
      return PartnerActionRow(
        title: '工作区',
        subtitle: _error,
        icon: AppIcons.folder,
        onTap: () {
          if (widget.onPair != null) {
            widget.close?.call();
            widget.onPair!();
          } else {
            _refresh();
          }
        },
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.hub && _preview != null)
          ConnectedComputerLine(preview: _preview!),
        PersonalWorkDirectory(
          groups: groups,
          onOpenAllWorkspaces: widget.onOpenAll,
          connection: _loading
              ? PersonalDirectoryConnection.connecting
              : _error == null
              ? PersonalDirectoryConnection.online
              : PersonalDirectoryConnection.offline,
          connectionNote: _error,
          onRetry: _refresh,
          onBrowseComputer: () async {
            final add = widget.onAdd;
            if (add == null) {
              await _show(
                PartnerOfficeFolderPicker(
                  request: request,
                  preview: _preview,
                  workspaceLeadPage: widget.hub
                      ? _actions?.workspaceLeadPage
                      : null,
                ),
              );
            } else {
              await add(request);
              if (mounted) await _refresh();
            }
          },
          onNewSession: (g) => _show(
            _OfficeThread(request: request, root: _find(g), preview: _preview),
          ),
          onOpenWorkspaceFiles: (g) => _show(
            PartnerOfficeFolderPicker(
              request: request,
              root: _find(g),
              preview: _preview,
              workspaceLeadPage: widget.hub
                  ? _actions?.workspaceLeadPage
                  : null,
            ),
          ),
          onMoreSessions: _more,
          onOpenLead: _openLead,
          onOpenSession: _openSession,
        ),
      ],
    );
  }
}
