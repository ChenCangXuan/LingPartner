import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme/app_icon_size.dart';
import '../core/theme/smooth_corner.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../features/leads/domain/lead_models.dart';
import '../features/remote_workbench/partner_office.dart';
import '../features/leads/presentation/lead_avatar.dart';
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
  });
  final bool search;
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
    _work = c == null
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
    if (widget.connection != oldWidget.connection) _load();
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
    return Material(
      color: c.surfaceBase,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.md,
                AppSpacing.md,
                AppSpacing.xl,
              ),
              children: [
                if (widget.onDay != null)
                  PartnerActionRow(
                    title: '近三日安排',
                    icon: AppIcons.calendarDays,
                    onTap: widget.onDay,
                  ),
                PartnerActionRow(
                  title: '交办的事',
                  icon: AppIcons.layers,
                  onTap: () => widget.onWork(null),
                ),
                FutureBuilder<List<RpcValues>>(
                  future: _work,
                  builder: (context, snap) {
                    final all = (snap.data ?? const <RpcValues>[])
                        .where(
                          (x) =>
                              x['group'] != 'history' &&
                              x['workId'] is String &&
                              x['title'] is String,
                        )
                        .toList();
                    final items = [
                      ...all.where((x) => x['group'] == 'decisions'),
                      ...all.where((x) => x['group'] != 'decisions'),
                    ];
                    return Column(
                      children: [
                        for (final row in items.take(4))
                          PartnerActionRow(
                            title: row['title'] as String,
                            subtitle: row['group'] == 'decisions'
                                ? '等我决定'
                                : null,
                            icon: AppIcons.fileText,
                            onTap: () => widget.onWork(row['workId'] as String),
                          ),
                      ],
                    );
                  },
                ),
                PartnerSection(
                  title: '一起办事',
                  child: Column(
                    children: [
                      PartnerActionRow(
                        key: const ValueKey<String>('desktop.leads.open'),
                        title: '负责人',
                        icon: AppIcons.users,
                        onTap: () => widget.onLeads(null),
                      ),
                      FutureBuilder<List<Lead>>(
                        future: _leads,
                        builder: (context, snap) {
                          final items = (snap.data ?? const <Lead>[]).where(
                            (x) => !x.isRetired,
                          );
                          return Column(
                            children: [
                              for (final lead in items.take(4))
                                PartnerActionRow(
                                  title: lead.name,
                                  subtitle: lead.mandate,
                                  leading: LeadAvatar(
                                    paletteKey: lead.avatarKey,
                                    size: LeadAvatar.signatureSize,
                                  ),
                                  onTap: () => widget.onLeads(lead.id),
                                ),
                            ],
                          );
                        },
                      ),
                      if (widget.connection case final connection?)
                        PartnerOfficeDirectory(
                          pageContext: context,
                          request: (params) =>
                              connection.request('office.request', params),
                          onLead: widget.onLeads,
                        ),
                      PartnerActionRow(
                        key: const ValueKey<String>('desktop.workspaces.open'),
                        title: '管理工作区',
                        icon: AppIcons.folder,
                        onTap: widget.onWorkspaces,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
