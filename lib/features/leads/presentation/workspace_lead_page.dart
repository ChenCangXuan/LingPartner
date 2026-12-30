import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../../remote_workbench/partner_office.dart'
    show OfficeRequest, OfficeData, OfficeProblem;
import 'lead_editor_page.dart';
import 'lead_avatar.dart';

class WorkspaceLeadPage extends StatefulWidget {
  const WorkspaceLeadPage({
    super.key,
    required this.request,
    required this.workspace,
    this.onAppointed,
  });
  final ValueChanged<OfficeData>? onAppointed;
  final OfficeRequest request;
  final OfficeData workspace;
  @override
  State<WorkspaceLeadPage> createState() => _WorkspaceLeadState();
}

class _WorkspaceLeadState extends State<WorkspaceLeadPage> {
  List<OfficeData>? people;
  List<String> tools = const [];
  String? error, selected;
  bool busy = false;
  bool _creating = false;
  late String label =
      (widget.workspace['label'] ?? widget.workspace['name'] ?? '工作区')
          .toString();
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<OfficeData> call(String action, [OfficeData values = const {}]) async {
    final root = widget.workspace['rootId'];
    if (root is! String || root.isEmpty) return {'error': '请重新选择工作区。'};
    try {
      return await widget.request({
        ...values,
        'identity': widget.workspace['identityDigest'],
        'root': root,
        'action': action,
      });
    } on OfficeProblem catch (e) {
      return {'error': e.message};
    } on Object {
      return {'error': '无法联系电脑，请检查连接后重试。'};
    }
  }

  Future<void> load() async {
    if (busy) return;
    setState(() {
      busy = true;
      people = null;
      selected = null;
      error = null;
    });
    final result = await call('leadCandidates');
    if (!mounted) return;
    setState(() {
      busy = false;
      final rows = result['people'];
      if (result['error'] case final String message) {
        error = message;
        return;
      }
      if (rows is! List ||
          !rows.every(
            (e) =>
                e is OfficeData &&
                e['id'] is String &&
                e['name'] is String &&
                e['rev'] is int &&
                e['avatarKey'] is String,
          )) {
        error = '电脑名册读取不完整，请刷新。';
        return;
      }
      people = rows.cast<OfficeData>();
      tools = (result['tools'] as List? ?? const [])
          .whereType<String>()
          .toSet()
          .toList();
      if (result['label'] case final String title) label = title;
    });
  }

  void _complete(OfficeData person) {
    final open = widget.onAppointed;
    if (open != null) {
      open(person);
    } else {
      Navigator.pop(context, person);
    }
  }

  void _cancelCreation() => setState(() => _creating = false);

  Future<void> appoint(OfficeData person) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    final result = await call('leadAppoint', {
      'id': person['id'],
      'rev': person['rev'],
      'actionId': const Uuid().v4(),
    });
    if (!mounted) return;
    if (result['id'] == person['id'] && result['error'] == null) {
      _complete(result);
    } else {
      setState(() {
        busy = false;
        error = result['error'] as String? ?? '请刷新后再试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_creating) {
      return PopScope<Object?>(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _cancelCreation();
        },
        child: LeadEditorPage.workspace(
          workspace: label,
          tools: tools,
          names: [for (final person in people!) person['name'] as String],
          generate: (text) => call('leadGenerate', {'description': text}),
          appoint: (fields) => call('leadAppoint', fields),
          onAppointed: _complete,
          onCancel: _cancelCreation,
        ),
      );
    }
    final chosen = people?.where((p) => p['id'] == selected).firstOrNull;
    return PrimaryPageScaffold(
      title: '指定负责人',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: ListView(
        key: const PageStorageKey<String>('workspace.lead.candidates'),
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
        children: [
          Text(label, style: context.textTheme.titleLarge),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '从电脑名册选择在任负责人，保留已有工作区和原来的对话。',
            style: context.textTheme.bodySmall,
          ),
          const SizedBox(height: AppSpacing.xl),
          if (people == null && busy)
            const Center(child: CircularProgressIndicator()),
          if (people != null) ...[
            AppButton(
              label: '新建负责人',
              variant: AppButtonVariant.secondary,
              onPressed: busy ? null : () => setState(() => _creating = true),
            ),
            const SizedBox(height: AppSpacing.xl),
            Text('选择已有负责人', style: context.textTheme.titleSmall),
            const SizedBox(height: AppSpacing.sm),
            if (people!.isEmpty) const Text('电脑名册中还没有在任负责人。'),
            for (final p in people!)
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(context.shape.radiusSm),
                ),
                selected: p['id'] == selected,
                selectedTileColor: Theme.of(context)
                    .colorScheme
                    .primaryContainer,
                leading: LeadAvatar(paletteKey: p['avatarKey'] as String),
                title: Text(p['name'] as String),
                subtitle: Text(
                  p['mandate'] as String? ?? '',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: p['assigned'] == true ? const Text('已负责此区') : null,
                onTap: busy
                    ? null
                    : () => setState(() => selected = p['id'] as String),
              ),
          ],
          if (error != null) ...[
            const SizedBox(height: AppSpacing.lg),
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            AppButton(
              label: '刷新名册',
              variant: AppButtonVariant.text,
              onPressed: busy ? null : load,
            ),
          ],
        ],
      ),
      bottomNavigationBar: chosen == null
          ? null
          : Padding(
              padding: const EdgeInsets.all(AppSpacing.pageMargin),
              child: AppButton(
                label: chosen['assigned'] == true ? '使用这位负责人' : '确认任命',
                width: AppButtonWidth.fill,
                loading: busy,
                onPressed: busy ? null : () => appoint(chosen),
              ),
            ),
    );
  }
}
