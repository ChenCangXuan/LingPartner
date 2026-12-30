import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme/app_icon_size.dart';
import '../core/theme/smooth_corner.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../features/leads/domain/lead_models.dart';
import '../features/remote_workbench/partner_office.dart';
import '../features/remote_workbench/personal_work_directory.dart';
import '../features/remote_workbench/session_directory_actions.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/partner_brand_mark.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_dialog_fields.dart';
import '../widgets/common/app_button.dart';
import 'desktop_lead_registry.dart';
import 'local_rpc.dart';
import 'windows_launch.dart';

part 'desktop_quick_search.dart';

/// The full collection and its empty/error states live in the destination.
/// This directory provides shortcuts to real people and work only.
class DesktopDirectory extends StatefulWidget {
  const DesktopDirectory({
    super.key,
    required this.connection,
    this.search = false,
    required this.onLeads,
    required this.onWorkspaces,
    required this.onWork,
    this.onDay,
    this.partnerName,
    this.avatar,
    this.onPartner,
    this.close,
    this.openPage,
    this.onTools,
    this.actions,
  });
  final bool search;
  final String? partnerName;
  final Widget? avatar;
  final VoidCallback? onPartner, close, onTools;
  final Future<void> Function(Widget page)? openPage;
  final SessionDirectoryActions? actions;
  final VoidCallback? onDay;
  final DesktopNotesConnection? connection;
  final ValueChanged<String?> onLeads;
  final VoidCallback onWorkspaces;
  final ValueChanged<String?> onWork;
  @override
  State<DesktopDirectory> createState() => _DesktopDirectoryState();
}

class _DesktopDirectoryState extends State<DesktopDirectory> {
  late Future<List<Lead>> _leads;
  late Future<List<RpcValues>> _work;
  static const _scope = LeadScope(account: 'page-only', persona: 'page-only');
  void _load() {
    final c = widget.connection;
    _leads = c == null
        ? Future.value(const [])
        : DesktopLeadRegistry(c.request).listLeads(_scope);
    _work = c == null || !widget.search
        ? Future.value(const [])
        : c
              .request('work.read', const {'limit': 200})
              .then(
                (map) => (map['items'] as List).whereType<RpcValues>().toList(),
              );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(DesktopDirectory oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.connection != oldWidget.connection ||
        widget.search != oldWidget.search) {
      _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.search) {
      return FutureBuilder<List<RpcValues>>(
        future: _work,
        builder: (context, work) => FutureBuilder<List<Lead>>(
          future: _leads,
          builder: (context, people) => _QuickSearch(
            actions: widget,
            work: work.data ?? const [],
            people: people.data ?? const [],
            pending:
                work.connectionState == ConnectionState.waiting ||
                people.connectionState == ConnectionState.waiting,
            unavailable: work.hasError || people.hasError,
          ),
        ),
      );
    }
    final c = context.tokenColors;
    final portrait = widget.avatar;
    final name = widget.partnerName?.trim();
    final tools = widget.actions?.manageTools ?? widget.onTools;
    return Material(
      color: c.surfaceBase,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(
                  left: AppSpacing.sm,
                  top: AppSpacing.sm,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '会话',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                    AppOverflowMenu(
                      tooltip: '会话更多',
                      items: [
                        if (widget.onDay case final day?)
                          AppOverflowMenuItem(label: '近三日安排', onTap: day),
                        AppOverflowMenuItem(
                          label: '交办的事',
                          onTap: () => widget.onWork(null),
                        ),
                        AppOverflowMenuItem(
                          label: '管理工作区',
                          onTap: widget.onWorkspaces,
                          trailing: const Icon(
                            AppIcons.folder,
                            key: ValueKey('desktop.workspaces.open'),
                            size: AppIconSize.md,
                          ),
                        ),
                        AppOverflowMenuItem(
                          label: '管理负责人',
                          onTap: () => widget.onLeads(null),
                          trailing: const Icon(
                            AppIcons.users,
                            key: ValueKey('desktop.leads.open'),
                            size: AppIconSize.md,
                          ),
                        ),
                        if (tools != null)
                          AppOverflowMenuItem(
                            label: '管理工具',
                            onTap: () {
                              widget.close?.call();
                              tools();
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: EdgeInsets.zero,
                  children: [
                    if (widget.connection case final connection?)
                      FutureBuilder<List<Lead>>(
                        key: ObjectKey(connection),
                        future: _leads,
                        builder: (context, snapshot) => Column(
                          children: [
                            PartnerOfficeDirectory(
                              pageContext: context,
                              hub: true,
                              openPage: widget.openPage,
                              close: widget.close,
                              actions: widget.actions,
                              desktopCall: connection.request,
                              request: (params) =>
                                  connection.request('office.request', params),
                              onLead: widget.onLeads,
                              people: [
                                for (final lead
                                    in snapshot.data ?? const <Lead>[])
                                  if (!lead.isRetired)
                                    PersonalWorkspaceLead(
                                      id: lead.id,
                                      name: lead.name,
                                      paletteKey: lead.avatarKey,
                                      mandate: lead.mandate,
                                    ),
                              ],
                            ),
                            if (snapshot.hasError)
                              PartnerActionRow(
                                title: '未能加载负责人名册',
                                subtitle: '点击重试',
                                icon: AppIcons.users,
                                onTap: () => setState(_load),
                              ),
                          ],
                        ),
                      )
                    else
                      PartnerActionRow(
                        title: '工作区',
                        subtitle: '打开工作区，检查本机连接',
                        icon: AppIcons.folder,
                        onTap: widget.onWorkspaces,
                      ),
                  ],
                ),
              ),
              const Divider(height: AppSpacing.hairline),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: PartnerActionRow(
                  title: name == null || name.isEmpty ? '灵伙伴' : name,
                  subtitle: '我的伙伴',
                  leading: portrait == null
                      ? PartnerBrandMark(filled: true, color: c.textPrimary)
                      : ClipOval(
                          child: SizedBox.square(
                            dimension: AppSpacing.xl,
                            child: portrait,
                          ),
                        ),
                  onTap: widget.onPartner,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
