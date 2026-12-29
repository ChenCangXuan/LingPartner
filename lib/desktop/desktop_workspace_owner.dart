import 'dart:async';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../features/leads/domain/lead_models.dart';
import '../features/leads/presentation/lead_avatar.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_check_folders.dart';
import 'desktop_dialog_fields.dart';
import 'desktop_lead_registry.dart';
import 'desktop_workspace_labels.dart';
import 'storage_root.dart' show DesktopChannel;
import 'windows_launch.dart' show desktopChannel;

const _scope = LeadScope(account: 'page-only', persona: 'page-only');
const _maxWorkspaces = 32;

/// 工作区按名册中的职责归集。已登记的本机目录按名称显示，编号只用于绑定。
class DesktopWorkspaceOwner extends StatefulWidget {
  const DesktopWorkspaceOwner({
    super.key,
    required this.request,
    this.onLeads,
    this.labels,
  });

  final DesktopRpcRequest request;
  final VoidCallback? onLeads;

  /// 页面已有 `workspace.read` 结果时可直接传入，避免重复读取。
  final DesktopWorkspaceLabels? labels;

  @override
  State<DesktopWorkspaceOwner> createState() => _DesktopWorkspaceOwnerState();
}

class _DesktopWorkspaceOwnerState extends State<DesktopWorkspaceOwner> {
  List<Lead>? _leads;
  Map<String, List<Lead>> _groups = const {};
  DesktopWorkspaceLabels _labels = const DesktopWorkspaceLabels();
  bool _choosing = false;
  String? _error;
  bool _loading = true;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    _labels = widget.labels ?? const DesktopWorkspaceLabels();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant DesktopWorkspaceOwner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final DesktopWorkspaceLabels? next = widget.labels;
    if (next != null && !identical(next, oldWidget.labels)) {
      setState(() => _labels = next);
    }
  }

  Future<void> _load({_Assignment? assignment}) async {
    final registry = DesktopLeadRegistry(widget.request);
    if (!_loading) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    String? problem;
    Lead? saved;
    DesktopWorkspaceLabels? verified;
    if (assignment != null) {
      final bool folderRef = _labels.isInternalRef(assignment.workspace);
      if (folderRef) {
        try {
          final DesktopWorkspaceLabels fresh =
              await DesktopWorkspaceLabels.load(widget.request);
          verified = fresh;
          if (!fresh.available(assignment.workspace)) {
            problem = '这个目录已撤权或不可用，这次没有保存。';
          }
        } on Object {
          verified = DesktopWorkspaceLabels.unavailable;
          problem = '暂时无法核对目录授权，这次没有保存。请稍后重试。';
        }
      }
      if (problem == null) {
        try {
          final result = await assignment.save(registry);
          if (!result.isSuccess) {
            problem = switch (result.status) {
              LeadCommandStatus.stale ||
              LeadCommandStatus.conflict => '分工有变化，这次没有保存。请核对后重新选择。',
              _ => '未能保存这次分工，请核对负责人资料后重试。',
            };
          } else {
            saved = result.lead;
          }
        } on Object {
          problem = '未能确认保存结果，请核对名册后再操作。';
        }
      }
    }
    if (!mounted) return;
    List<Lead>? next;
    try {
      next = await registry.listLeads(_scope);
      if (assignment != null && problem == null) {
        final id = assignment.lead?.id ?? saved?.id;
        if (saved == null ||
            saved.id != id ||
            !saved.workspaceRefs.contains(assignment.workspace) ||
            !next.any(
              (l) =>
                  l.id == id && l.workspaceRefs.contains(assignment.workspace),
            )) {
          problem = '未能核实这次分工，请刷新后核对。';
        }
      }
    } on Object {
      problem = assignment == null ? '暂时读不到负责人名册。' : '暂时无法核对分工，请重新读取名册。';
    }
    if (!mounted) return;
    DesktopWorkspaceLabels nextLabels;
    if (verified != null) {
      nextLabels = verified;
    } else if (widget.labels != null) {
      nextLabels = widget.labels!;
    } else {
      try {
        nextLabels = await DesktopWorkspaceLabels.load(widget.request);
      } on Object {
        nextLabels = DesktopWorkspaceLabels.unavailable;
      }
      if (!mounted) return;
    }
    // 文件夹状态定时刷新时复用名册，只在回读确认后把刚改的工作区排到前面。
    final groups = <String, List<Lead>>{};
    for (final lead in next ?? const <Lead>[]) {
      for (final name in lead.workspaceRefs.toSet()) {
        (groups[name] ??= []).add(lead);
      }
    }
    final recent = problem == null ? assignment?.workspace : null;
    final owners = groups.remove(recent);
    setState(() {
      _leads = next;
      _labels = nextLabels;
      _groups = {
        if (recent != null && owners != null) recent: owners,
        ...groups,
      };
      _error = problem;
      _loading = false;
    });
  }

  Future<void> _assign([String? workspace]) async {
    final leads = _leads;
    if (leads == null || _loading || _choosing) return;
    if (workspace != null && !_labels.available(workspace)) return;
    _choosing = true;
    try {
      final change = await AppCenterDialog.showSteps<_Assignment>(
        context,
        builder: (_) =>
            _OwnerPicker(leads: leads, workspace: workspace, labels: _labels),
      );
      if (!mounted || change == null) return;
      await _load(assignment: change);
    } finally {
      _choosing = false;
    }
  }

  Widget _groupRow(String ref, List<Lead> owners) {
    final bool available = _labels.available(ref);
    final DesktopWorkspaceRootLabel? root = _labels.rootOf(ref);
    final String label = _labels.label(ref);
    final String people = '负责人　${owners.map(_label).join('、')}';
    final String? status = !available
        ? (_labels.complete ? '已撤权，暂不可新增分工' : '目录暂不可用，暂不可新增分工')
        : root != null && !root.connected
        ? '目录未连接'
        : null;
    return PartnerActionRow(
      key: ValueKey('workspace.owner.group.$ref'),
      title: label,
      subtitle: status == null ? people : '$people · $status',
      leading: owners.length == 1
          ? LeadAvatar(paletteKey: owners.first.avatarKey)
          : null,
      icon: !available
          ? AppIcons.folderOff
          : root != null
          ? AppIcons.folder
          : AppIcons.users,
      onTap: available ? () => _assign(ref) : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final groups = _groups;
    const previewCount = 4;
    final entries = _expanded
        ? groups.entries
        : groups.entries.take(previewCount);
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PartnerPageHeader(
          title: '长期分工',
          actions: [
            if (desktopChannel == DesktopChannel.personal)
              AppButton(
                key: const ValueKey('workspace.checks.open'),
                variant: AppButtonVariant.neutralText,
                icon: AppIcons.smartphone,
                label: '手机只读检查',
                onPressed: () => AppCenterDialog.showBuilder<void>(
                  context,
                  builder: (_) => DesktopCheckFolders(request: widget.request),
                ),
              ),
            if (widget.onLeads != null)
              AppButton.iconButton(
                iconData: AppIcons.users,
                semanticLabel: '负责人名册',
                onPressed: widget.onLeads,
              ),
            if (_leads != null)
              AppButton.iconButton(
                iconData: AppIcons.refresh,
                semanticLabel: '刷新分工',
                onPressed: _loading ? null : () => _load(),
              ),
            if (_leads != null)
              AppButton(
                key: const ValueKey('workspace.owner.assign'),
                label: '指定负责人',
                onPressed: _loading ? null : _assign,
              ),
          ],
        ),
        if (_loading)
          const LinearProgressIndicator()
        else ...[
          if (_error case final message?)
            Row(
              children: [
                Expanded(
                  child: Text(
                    message,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
                AppButton(
                  variant: AppButtonVariant.text,
                  label: '重新读取',
                  onPressed: () => _load(),
                ),
              ],
            ),
          if (_leads != null && groups.isEmpty)
            Text(
              '还没有长期分工。选择已授权的本机目录，或填写一个工作区名称，再指定负责人。',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
          for (final entry in entries) _groupRow(entry.key, entry.value),
          if (groups.length > previewCount)
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                variant: AppButtonVariant.text,
                label: _expanded ? '收起' : '查看全部 ${groups.length} 个工作区',
                onPressed: () => setState(() => _expanded = !_expanded),
              ),
            ),
        ],
      ],
    );
  }
}

String _label(Lead lead) => lead.status == LeadStatus.active
    ? lead.name
    : '${lead.name}（${lead.status.label}）';

/// 只改用户确认的那一份职责。服务端用原修订号拒绝并发覆盖。
class _Assignment {
  const _Assignment(
    this.workspace, {
    required this.lead,
    required this.name,
    required this.mandate,
  });

  final String workspace;
  final Lead? lead;
  final String name;
  final String mandate;

  Future<LeadCommandResult> save(DesktopLeadRegistry registry) {
    final current = lead;
    final action = const Uuid().v4();
    if (current == null) {
      return registry.appointLead(
        _scope,
        actionId: action,
        name: name,
        mandate: mandate,
        workspaceRefs: [workspace],
      );
    }
    return registry.reviseLead(
      _scope,
      leadId: current.id,
      actionId: action,
      expectedMandateRev: current.mandateRev,
      name: current.name,
      mandate: current.mandate,
      exclusions: current.exclusions,
      workspaceRefs: [...current.workspaceRefs, workspace],
      skillRefs: current.skillRefs,
      defaultEngine: current.defaultEngine,
    );
  }
}

class _OwnerPicker extends StatefulWidget {
  const _OwnerPicker({
    required this.leads,
    required this.workspace,
    required this.labels,
  });

  final List<Lead> leads;
  final String? workspace;
  final DesktopWorkspaceLabels labels;

  @override
  State<_OwnerPicker> createState() => _OwnerPickerState();
}

class _OwnerPickerState extends State<_OwnerPicker> {
  late final TextEditingController _workspace;
  final _name = TextEditingController();
  final _mandate = TextEditingController();
  final _query = TextEditingController();
  String? _selectedRoot;
  Lead? _selected;
  bool _create = false;
  bool _showAllRoots = false;

  @override
  void initState() {
    super.initState();
    final String? fixed = widget.workspace;
    if (fixed != null && widget.labels.isInternalRef(fixed)) {
      _selectedRoot = fixed;
      _workspace = TextEditingController();
    } else {
      _workspace = TextEditingController(text: fixed);
    }
  }

  @override
  void dispose() {
    _workspace.dispose();
    _name.dispose();
    _mandate.dispose();
    _query.dispose();
    super.dispose();
  }

  String get _ref => _selectedRoot ?? _workspace.text.trim();

  String? get _invalidRef {
    final String ref = _ref;
    if (ref.length > 240) return '工作区名称请控制在 240 个字符以内。';
    if (_selectedRoot != null) {
      if (!widget.labels.available(ref)) {
        return '这个目录已撤权或不可用，不能再新增分工。';
      }
      return null;
    }
    if (widget.workspace == null && ref.contains(RegExp(r'[,，\r\n]'))) {
      return '请只填一个工作区名称，名称中不能有逗号。';
    }
    if (widget.labels.isInternalRef(ref)) {
      return '不能填写目录编号，请从已授权的本机目录中选择。';
    }
    return null;
  }

  void _changed(String _) => setState(() {});

  void _onTextChanged(String value) {
    setState(() {
      if (value.trim().isNotEmpty) _selectedRoot = null;
      _selected = null;
      _create = false;
    });
  }

  void _pickRoot(String ref) {
    setState(() {
      _selectedRoot = ref;
      _workspace.clear();
      _selected = null;
      _create = false;
    });
  }

  void _back() => setState(() {
    _selected = null;
    _create = false;
  });

  Widget _rootChooser(ThemeData theme) {
    final tokens = context.tokenColors;
    if (!widget.labels.complete) {
      return PartnerSection(
        title: '选择已授权的本机目录',
        child: Text(
          '暂时读不到本机目录，仍可按名称分工。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: tokens.textSecondary,
          ),
        ),
      );
    }
    final roots = widget.labels.availableRoots;
    if (roots.isEmpty) {
      return PartnerSection(
        title: '选择已授权的本机目录',
        child: Text(
          '尚未登记目录，可以直接按名称分工。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: tokens.textSecondary,
          ),
        ),
      );
    }
    const previewCount = 5;
    final visible = _showAllRoots || roots.length <= previewCount
        ? roots
        : roots.take(previewCount).toList(growable: false);
    return PartnerSection(
      title: '选择已授权的本机目录',
      trailing: roots.length > previewCount
          ? AppButton(
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              label: _showAllRoots ? '收起' : '全部 ${roots.length} 个',
              onPressed: () => setState(() => _showAllRoots = !_showAllRoots),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final root in visible)
            PartnerActionRow(
              key: ValueKey('workspace.owner.root.${root.ref}'),
              title: root.name,
              subtitle: root.detailText,
              icon: AppIcons.folder,
              selected: _selectedRoot == root.ref,
              trailing: _selectedRoot == root.ref
                  ? Icon(AppIcons.check, color: tokens.primary)
                  : null,
              onTap: () => _pickRoot(root.ref),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final current = widget.leads.where(
      (lead) => lead.workspaceRefs.contains(_ref),
    );
    final String? invalid = _invalidRef;
    final bool ready = _ref.isNotEmpty && invalid == null;
    final selected = _selected;
    final reviewing = selected != null || _create;
    final DesktopWorkspaceRootLabel? root = _selectedRoot == null
        ? null
        : widget.labels.rootOf(_selectedRoot!);
    final canSave =
        ready &&
        (_create
            ? _name.text.trim().isNotEmpty &&
                  _mandate.text.trim().isNotEmpty &&
                  _name.text.trim().length <= 80 &&
                  _mandate.text.trim().length <= 1200
            : selected != null &&
                  selected.status == LeadStatus.active &&
                  !selected.workspaceRefs.contains(_ref) &&
                  selected.workspaceRefs.length < _maxWorkspaces);
    final showChooser = widget.workspace == null && !reviewing;
    final theme = Theme.of(context);
    return AppCenterDialog(
      formWidth: true,
      title: _create
          ? '新建负责人'
          : reviewing
          ? '确认分工'
          : '指定负责人',
      maxHeightFraction: AppCenterDialog.heightTall,
      onBack: reviewing ? _back : null,
      actions: reviewing
          ? AppDialogActions(
              confirmKey: const ValueKey('workspace.owner.confirm'),
              confirmLabel: _create ? '新建并关联' : '加入职责',
              onCancel: () => Navigator.of(context).pop(),
              onConfirm: !canSave
                  ? null
                  : () => Navigator.of(context).pop(
                      _Assignment(
                        _ref,
                        lead: selected,
                        name: _name.text.trim(),
                        mandate: _mandate.text.trim(),
                      ),
                    ),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showChooser) ...[
            _rootChooser(theme),
            const SizedBox(height: AppSpacing.lg),
            DesktopDialogInput(
              key: const ValueKey('workspace.owner.name'),
              controller: _workspace,
              label: '工作区名称',
              hint: '输入这项长期工作的名称',
              autofocus: widget.labels.availableRoots.isEmpty,
              errorText: invalid,
              helper: '按名称分工不会授予文件夹权限。',
              onChanged: _onTextChanged,
            ),
          ] else ...[
            Text(widget.labels.label(_ref), style: theme.textTheme.titleMedium),
            if (root != null && !root.connected) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                '这个目录当前未连接，既有分工会保留。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: context.tokenColors.textSecondary,
                ),
              ),
            ],
            if (invalid != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                invalid,
                key: const ValueKey('workspace.owner.refError'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
          if (current.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.sm),
            Text('已有分工  ${current.map(_label).join('、')}'),
          ],
          if (reviewing) ...[
            const SizedBox(height: AppSpacing.lg),
            if (selected != null) ...[
              PartnerActionRow(
                leading: LeadAvatar(paletteKey: selected.avatarKey),
                title: selected.name,
                subtitle: selected.mandate,
              ),
              if (selected.exclusions.isNotEmpty)
                Text('职责以外  ${selected.exclusions}'),
            ] else ...[
              DesktopDialogInput(
                key: const ValueKey('workspace.owner.new.name'),
                label: '称呼',
                controller: _name,
                maxLength: 80,
                onChanged: _changed,
              ),
              const SizedBox(height: AppSpacing.sm),
              DesktopDialogInput(
                key: const ValueKey('workspace.owner.new.mandate'),
                label: '长期负责什么',
                controller: _mandate,
                maxLines: 3,
                maxLength: 1200,
                onChanged: _changed,
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            const Text('只增加这项长期分工，不改变文件夹授权。在办事项不会移交。'),
          ] else if (ready)
            _candidates(),
        ],
      ),
    );
  }

  Widget _candidates() {
    final query = _query.text.trim().toLowerCase();
    final eligible = widget.leads.where(
      (lead) =>
          lead.status == LeadStatus.active &&
          !lead.workspaceRefs.contains(_ref),
    );
    final matches = eligible.where(
      (lead) =>
          lead.name.toLowerCase().contains(query) ||
          lead.mandate.toLowerCase().contains(query),
    );
    return PartnerSection(
      title: '选择在任负责人',
      trailing: AppButton(
        variant: AppButtonVariant.text,
        label: '新建负责人',
        onPressed: () => setState(() => _create = true),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (eligible.length > 5 || query.isNotEmpty)
            DesktopDialogInput(
              hint: '搜索姓名或职责',
              controller: _query,
              prefixIcon: AppIcons.search,
              onChanged: _changed,
            ),
          if (matches.isEmpty)
            Text(query.isEmpty ? '没有其他在任负责人可选。' : '没有匹配的负责人。'),
          for (final lead in matches)
            PartnerActionRow(
              key: ValueKey('workspace.owner.pick.${lead.id}'),
              title: lead.name,
              subtitle: lead.workspaceRefs.length >= _maxWorkspaces
                  ? '已有 32 个工作区，暂时无法添加。'
                  : lead.mandate,
              leading: LeadAvatar(paletteKey: lead.avatarKey),
              onTap: lead.workspaceRefs.length >= _maxWorkspaces
                  ? null
                  : () => setState(() => _selected = lead),
            ),
        ],
      ),
    );
  }
}
