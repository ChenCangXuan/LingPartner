import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../features/leads/domain/lead_models.dart';
import '../../features/leads/presentation/lead_avatar.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/work_threads.dart';
import '../desktop_lead_registry.dart';
import '../desktop_works_page.dart';
import '../desktop_workspace_labels.dart';
import '../local_rpc.dart';
import 'desktop_results.dart';
import 'desktop_practice_panel.dart';
import 'desktop_selected_delivery_dialog.dart';
import 'desktop_tool_launch.dart' show requestDesktopTool;
import 'desktop_tools.dart';

part 'desktop_office_picker.dart';

/// Adapt the same work detail surface used by the walkthrough. Resolve
/// sessions and people by the selected work ID, including after a refresh.
final class DesktopOffice {
  DesktopOffice(
    this.request,
    VoidCallback changed,
    Future<void> Function() ready, {
    this.ensureModel,
    ToolPicker pick = requestDesktopTool,
  }) : tools = DesktopTools(request, changed, ready, pick: pick);
  final Future<bool> Function(BuildContext)? ensureModel;
  final DesktopTools tools;
  final DesktopWorkCall request;
  final _entries = <String, _Entry>{};
  final _saving = <String>{};

  Future<RpcValues> board(String method, RpcValues params) async {
    final data = await request(method, params);
    final id = params['workId'];
    if (method == 'work.read') tools.observe(data);
    if (method == 'work.read' && id is String && data['found'] == true) {
      final previous = _entries[id]?.data['version'];
      if (previous is int &&
          data['version'] is int &&
          previous > (data['version'] as int)) {
        return data;
      }
      final entry = _Entry(data);
      _entries[id] = entry;
      try {
        final page = await request('runs.read', {'workId': id});
        entry.hasResults =
            page['hasResults'] == true &&
            data['stage'] == 'done' &&
            page['currentRevision'] == data['rev'] &&
            data['version'] is int &&
            page['currentVersion'] == data['version'];
        if (entry.hasResults && page['resultNames'] is List) {
          entry.resultNames = List<String>.unmodifiable(
            (page['resultNames'] as List).whereType<String>(),
          );
        }
        entry.runs = (page['items'] as List).cast<RpcValues>();
        await tools.load(id);
        entry.assignment = await request('assignment.read', {'workId': id});
      } catch (_) {
        entry.error = '暂时无法读取分工和执行会话。';
      }
    }
    return data;
  }

  DesktopWorkLinks? links(
    BuildContext context,
    String id, {
    void Function(RpcValues link, String title)? openLocal,
  }) {
    final entry = _entries[id];
    if (entry == null) return null;
    final runs = entry.runs;
    final canEdit = entry.data['stage'] == 'open';
    final live = runs.any((row) => row['state'] == 'running');
    final canRun =
        canEdit &&
        !live &&
        entry.data['phase'] == 'active' &&
        entry.data['blocked'] != true &&
        entry.error == null;
    final canView = entry.hasResults;
    Future<RpcValues> readResult(String method, RpcValues params) async {
      final reply = await request(method, params);
      // File handles are fresh on each manifest read. Check the work
      // version after acquiring them and after the final chunk, even
      // when the replacement file has the same name.
      if (method == 'results.list' || method == 'work.read') {
        final current = method == 'work.read'
            ? reply
            : await request('work.read', {'workId': id});
        if (current['workId'] != id ||
            current['version'] != entry.data['version'] ||
            current['stage'] != 'done') {
          throw LocalRpcError.conflict;
        }
      }
      return reply;
    }

    Future<void> open() => showDesktopResults(
      context,
      workId: id,
      request: readResult,
      previewName: entry.resultNames.singleOrNull,
    );
    final inline = canView && entry.resultNames.isNotEmpty;
    final versions = <int, DesktopWorkVersion>{};
    if (inline) {
      final rev = entry.data['rev'] as int;
      versions[rev] = (
        number: rev,
        created: entry.data['updatedAt'] as int? ?? 0,
        request: entry.data['text'] as String? ?? '',
      );
      for (final row in runs) {
        final number = row['revision'] as int;
        if (number >= rev || row['state'] != 'delivered') continue;
        versions.putIfAbsent(
          number,
          () => (
            number: number,
            created: row['created'] as int,
            request: row['request'] as String,
          ),
        );
      }
    }
    return DesktopWorkLinks(
      readResult: inline ? readResult : null,
      versions: versions.values.toList(growable: false),
      leadName: entry.assignment?['leadName'] as String?,
      leadId: entry.assignment?['leadId'] as String?,
      workspace: entry.assignment?['workspaceName'] as String?,
      onChangeLead: canEdit && !live ? () => _assign(context, entry) : null,
      onNewThread: canEdit && entry.data['phase'] == 'active'
          ? () => tools.start(context, entry.data, assignment: entry.assignment)
          : null,
      onPractices:
          entry.assignment?['leadId'] != null &&
              entry.assignment?['workspaceName'] != null
          ? () => showDesktopPractices(context, workId: id, request: request)
          : null,
      onAdopt: canRun ? () => _adopt(context, entry) : null,
      onRun: canRun ? () => _start(context, entry) : null,
      runError: entry.error,
      onOpenResults: canView ? open : null,
      resultNames: entry.resultNames,
      threads: [
        ...tools.threads(context, entry.data, openLocal: openLocal),
        for (final row in runs)
          if (!inline ||
              row['state'] != 'delivered' ||
              (row['revision'] == entry.data['rev'] &&
                  row['currentResult'] != true))
            WorkThread(
              id: row['id'] as String,
              title: '文稿与表格 · 第 ${row['revision']} 版',
              assignee: '伙伴',
              revision: row['revision'] as int,
              status:
                  row['state'] == 'delivered' &&
                      row['revision'] != entry.data['rev']
                  ? '历史版本'
                  : _status(row['state']),
              builder: (context) => _RunView(
                row: row,
                currentRevision: entry.data['rev'] as int,
                names: entry.resultNames,
                open:
                    canView &&
                        row['currentResult'] == true &&
                        row['state'] == 'delivered' &&
                        row['revision'] == entry.data['rev']
                    ? open
                    : null,
              ),
            ),
      ],
    );
  }

  Future<void> _adopt(BuildContext context, _Entry entry) async {
    final id = entry.data['workId'] as String;
    if (!_saving.add(id)) return;
    try {
      final done = await selectDesktopDelivery(
        context,
        workId: id,
        version: entry.data['version'] as int,
        requestText: entry.data['text'] as String,
        request: request,
      );
      if (done && context.mounted) {
        await showDesktopResults(context, workId: id, request: request);
      }
    } catch (_) {
      if (context.mounted) _message(context, '未能核对结果，请回到这件事查看最新状态。');
    } finally {
      _saving.remove(id);
    }
  }

  Future<void> _start(BuildContext context, _Entry entry) async {
    final check = ensureModel;
    if (check != null) {
      try {
        if (!await check(context) || !context.mounted) return;
      } catch (_) {
        if (context.mounted) _message(context, '暂时无法打开模型设置，交办仍保留在这里。');
        return;
      }
    }
    final yes = await AppConfirmDialog.show(
      context,
      title: '让伙伴办理这件事？',
      content:
          '按已保存的第 ${entry.data['rev']} 版约定，使用当前对话模型生成文稿或表格。工作区内相关的历史约定会作为参考。成品只保存在这台电脑上。',
      confirmLabel: '开始办理',
      cancelLabel: '再看看',
    );
    if (yes != true || !context.mounted) return;
    await _save(context, entry, 'runs.start', const {});
  }

  Future<void> _assign(BuildContext context, _Entry entry) async {
    try {
      final leads = await DesktopLeadRegistry(
        request,
      ).listLeads(const LeadScope(account: 'page-only', persona: 'page-only'));
      const names = DesktopWorkspaceLabels();
      final labels =
          leads.any(
            (lead) => lead.workspaceRefs.any((ref) => !names.available(ref)),
          )
          ? await DesktopWorkspaceLabels.load(request)
          : names;
      if (!context.mounted) return;
      final change = await AppCenterDialog.showSteps<RpcValues>(
        context,
        builder: (_) => _Picker(
          leads: leads.where((l) => l.status == LeadStatus.active).toList(),
          current: entry.assignment,
          labels: labels,
        ),
      );
      if (change == null || !context.mounted) return;
      await _save(context, entry, 'assignment.change', change);
    } catch (_) {
      if (context.mounted) _message(context, '未能读取负责人名册。');
    }
  }

  Future<void> _save(
    BuildContext context,
    _Entry entry,
    String method,
    RpcValues values,
  ) async {
    final id = entry.data['workId'] as String;
    if (!_saving.add(id)) return;
    try {
      await request(method, {
        'workId': id,
        'expectedVersion': entry.data['version'],
        'operationId': const Uuid().v4(),
        ...values,
      });
      if (!context.mounted) return;
      _message(
        context,
        method == 'runs.start' ? '伙伴接下了，进展会显示在执行会话里。' : '已提交分工，请查看最新主办。',
      );
    } catch (_) {
      if (context.mounted) _message(context, '未能更新，请核对这件事的最新状态。');
    } finally {
      _saving.remove(id);
    }
  }
}

class _Entry {
  _Entry(this.data);
  final RpcValues data;
  List<RpcValues> runs = const [];
  String? error;
  bool hasResults = false;
  List<String> resultNames = const [];
  RpcValues? assignment;
}

void _message(BuildContext context, String text) {
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

String _status(Object? state) => switch (state) {
  'running' => '办理中',
  'delivered' => '已交付',
  'superseded' => '已变更',
  'interrupted' => '已中断',
  _ => '未完成',
};

class _RunView extends StatelessWidget {
  const _RunView({
    required this.row,
    required this.names,
    required this.currentRevision,
    required this.open,
  });
  final RpcValues row;
  final int currentRevision;
  final List<String> names;
  final VoidCallback? open;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final date = DateTime.fromMillisecondsSinceEpoch(row['created'] as int);
    final old = row['revision'] != currentRevision;
    final finished = row['state'] == 'delivered';
    return ListView(
      primary: false,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xl,
        vertical: AppSpacing.xl,
      ),
      children: [
        if (open != null)
          DesktopWorkResult(files: names, open: open!)
        else if (finished)
          Text(
            old ? '这份要求已被第 $currentRevision 版替代。此处只保留当时的要求。' : '这次办理的成果暂不可用。',
            style: type.bodyMedium?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
        PartnerSection(
          title: '本次要求',
          trailing: Text(
            date.toString().substring(0, 16),
            style: type.bodySmall?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
          child: SelectableText(
            row['request'] as String,
            style: type.bodyLarge,
          ),
        ),
        if (!finished)
          PartnerSection(
            title: '办理进展',
            child: Text(row['message'] as String, style: type.bodyMedium),
          ),
      ],
    );
  }
}
