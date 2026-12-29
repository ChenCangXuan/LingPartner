import '../../../../widgets/common/app_choice_field.dart';
import '../../../../widgets/common/app_input.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/work/work_types.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_top_bar.dart';
import '../../../../worker/work_requirements_review_models.dart';

final class WorkRequirementsEditorPage extends StatefulWidget {
  const WorkRequirementsEditorPage({
    super.key,
    required this.workKey,
    required this.gateway,
    this.expectedRev,
  });

  final WorkKey workKey;
  final WorkRequirementsReviewGateway gateway;
  final int? expectedRev;

  @override
  State<WorkRequirementsEditorPage> createState() =>
      _WorkRequirementsEditorPageState();
}

final class _WorkRequirementsEditorPageState
    extends State<WorkRequirementsEditorPage> {
  final List<_DraftEntry> _entries = <_DraftEntry>[];
  WorkRequirementsReviewSnapshot? _snapshot;
  bool _loading = true;
  bool _saving = false;
  int _nextId = 0;
  String? _message;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    WorkRequirementsReviewSnapshot snapshot;
    try {
      snapshot = await widget.gateway.open(
        work: widget.workKey,
        expectedRev: widget.expectedRev,
      );
    } on Object {
      snapshot = WorkRequirementsReviewSnapshot(
        status: WorkRequirementsReviewStatus.unavailable,
        work: widget.workKey,
        message: '这次没有读到这件工作的要求',
      );
    }
    if (!mounted) return;
    setState(() {
      _snapshot = snapshot;
      _loading = false;
      _message = snapshot.message;
      for (final item in snapshot.items) {
        _entries.add(_DraftEntry.fromInput(++_nextId, item));
      }
    });
  }

  void _add(WorkRequirementKind kind) {
    if (_snapshot?.canSave != true || _saving) return;
    setState(() {
      _entries.add(_DraftEntry.create(++_nextId, kind));
      _message = null;
    });
  }

  void _remove(int index) {
    if (_saving || index < 0 || index >= _entries.length) return;
    final removed = _entries.removeAt(index);
    removed.dispose();
    setState(() {});
  }

  Future<void> _save() async {
    final snapshot = _snapshot;
    if (_saving || snapshot == null || !snapshot.canSave) return;
    if (_entries.isEmpty) {
      setState(() {
        _message = '请至少添加一项要核对的要求';
      });
      return;
    }
    final items = <WorkRequirementsDraftInput>[
      for (final entry in _entries) entry.toInput(),
    ];
    setState(() {
      _saving = true;
      _message = null;
    });
    WorkRequirementsSaveResult result;
    try {
      result = await widget.gateway.save(
        work: widget.workKey,
        items: items,
        expectedRev: snapshot.currentRev,
      );
    } on Object {
      result = const WorkRequirementsSaveResult(
        status: WorkRequirementsReviewStatus.unavailable,
        message: '这次没有保存成功，草稿仍保留',
      );
    }
    if (!mounted) return;
    if (result.saved && !result.associationPending) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      _message = result.message ?? '这次没有保存成功，草稿仍保留';
    });
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return Scaffold(
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        child: Column(
          children: [
            AppTopBar(
              title: '核对要求',
              centerTitleWhenPossible: true,
              leading: AppTopBarButton.back(context),
              menuItems: const [],
            ),
            Expanded(
              child: _loading || snapshot == null
                  ? const Center(child: Text('正在读取这件工作的要求'))
                  : _body(context, snapshot),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context, WorkRequirementsReviewSnapshot snapshot) {
    final editable = snapshot.canSave && !_saving;
    final options = snapshot.options;
    final content = <Widget>[
      if (snapshot.currentRev != null)
        Text(
          '当前核对第 ${snapshot.currentRev} 版',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
      if (snapshot.status == WorkRequirementsReviewStatus.ready) ...[
        const SizedBox(height: AppSpacing.sm),
        Text(
          '写下要交的材料和核对条件。没填条件的项目会留给你确认。',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
      ],
      const SizedBox(height: AppSpacing.lg),
      Row(
        children: [
          Expanded(
            child: Text(
              '验收条目',
              style: PartnerTypography.sectionTitleOf(context.tokenColors),
            ),
          ),
          if (_entries.isNotEmpty)
            Text(
              '共 ${_entries.length} 项',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
        ],
      ),
      if (_entries.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
          child: Text(
            editable ? '还没有确认验收要求。可以从原件里选一份表格或文字说明。' : '这件工作当前没有可编辑的验收要求。',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
        ),
      for (final (index, entry) in _entries.indexed) ...[
        Divider(
          height: AppSpacing.xl,
          thickness: AppSpacing.dividerWidth,
          color: context.tokenColors.dividerLine,
        ),
        _DraftEntryView(
          key: ValueKey<int>(entry.id),
          entry: entry,
          index: index,
          options: options,
          enabled: editable,
          onChanged: () => setState(() {}),
          onRemove: () => _remove(index),
        ),
      ],
      if (editable) ...[
        const SizedBox(height: AppSpacing.lg),
        Divider(
          height: AppSpacing.lg,
          thickness: AppSpacing.dividerWidth,
          color: context.tokenColors.dividerLine,
        ),
        const SizedBox(height: AppSpacing.xs),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            AppButton(
              key: const ValueKey<String>('add_table_requirement'),
              label: '添加表格',
              variant: AppButtonVariant.secondary,
              onPressed: () => _add(WorkRequirementKind.table),
            ),
            AppButton(
              key: const ValueKey<String>('add_text_requirement'),
              label: '添加文字说明',
              variant: AppButtonVariant.secondary,
              onPressed: () => _add(WorkRequirementKind.text),
            ),
          ],
        ),
      ],
    ];
    return Column(
      children: [
        Expanded(
          child: FocusTraversalGroup(
            child: ListView(
              key: const ValueKey<String>('work_requirements_editor_list'),
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.md,
                AppSpacing.pageMargin,
                AppSpacing.xl,
              ),
              children: content,
            ),
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: context.tokenColors.surfaceBase,
            border: Border(
              top: BorderSide(
                color: context.tokenColors.dividerLine,
                width: AppSpacing.dividerWidth,
              ),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.sm,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_message != null) ...[
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _message!,
                    key: const ValueKey<String>('work_requirements_message'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: context.tokenColors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
              ],
              Row(
                children: [
                  Expanded(
                    child: AppButton(
                      key: const ValueKey<String>('work_requirements_cancel'),
                      label: '取消',
                      variant: AppButtonVariant.neutralText,
                      width: AppButtonWidth.fill,
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(false),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: AppButton(
                      key: const ValueKey<String>('work_requirements_save'),
                      label: '保存',
                      width: AppButtonWidth.fill,
                      loading: _saving,
                      onPressed: editable ? () => unawaited(_save()) : null,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  void dispose() {
    for (final entry in _entries) {
      entry.dispose();
    }
    super.dispose();
  }
}

final class _DraftEntry {
  _DraftEntry.fromInput(this.id, WorkRequirementsDraftInput input)
    : kind = input.kind,
      materialRef = input.materialRef,
      expectedRows = TextEditingController(text: input.expectedRows),
      requiredColumns = TextEditingController(text: input.requiredColumns),
      amountColumn = TextEditingController(text: input.amountColumn),
      expectedTotal = TextEditingController(text: input.expectedTotal),
      textHeading = TextEditingController(text: input.textHeading),
      minimumCharacters = TextEditingController(text: input.minimumCharacters),
      requiredContents = TextEditingController(text: input.requiredContents);

  factory _DraftEntry.create(int id, WorkRequirementKind kind) =>
      _DraftEntry.fromInput(
        id,
        WorkRequirementsDraftInput(kind: kind, materialRef: ''),
      );

  final int id;
  final WorkRequirementKind kind;
  String materialRef;
  final TextEditingController expectedRows;
  final TextEditingController requiredColumns;
  final TextEditingController amountColumn;
  final TextEditingController expectedTotal;
  final TextEditingController textHeading;
  final TextEditingController minimumCharacters;
  final TextEditingController requiredContents;

  WorkRequirementsDraftInput toInput() => WorkRequirementsDraftInput(
    kind: kind,
    materialRef: materialRef,
    expectedRows: expectedRows.text,
    requiredColumns: requiredColumns.text,
    amountColumn: amountColumn.text,
    expectedTotal: expectedTotal.text,
    textHeading: textHeading.text,
    minimumCharacters: minimumCharacters.text,
    requiredContents: requiredContents.text,
  );

  void dispose() {
    expectedRows.dispose();
    requiredColumns.dispose();
    amountColumn.dispose();
    expectedTotal.dispose();
    textHeading.dispose();
    minimumCharacters.dispose();
    requiredContents.dispose();
  }
}

final class _DraftEntryView extends StatelessWidget {
  const _DraftEntryView({
    super.key,
    required this.entry,
    required this.index,
    required this.options,
    required this.enabled,
    required this.onChanged,
    required this.onRemove,
  });

  final _DraftEntry entry;
  final int index;
  final List<WorkRequirementMaterialOption> options;
  final bool enabled;
  final VoidCallback onChanged;
  final VoidCallback onRemove;

  WorkRequirementMaterialOption? _selected() {
    for (final option in options) {
      if (option.ref == entry.materialRef) return option;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected();
    final type = entry.kind == WorkRequirementKind.table ? '表格' : '文字说明';
    final selectHint = selected == null && entry.materialRef.isNotEmpty
        ? '原来的选择暂时不可用，请重新选'
        : options.isEmpty
        ? '还没有读到可正式核对的原件'
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '第 ${index + 1} 项 · $type',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (enabled)
              AppButton(
                key: ValueKey<String>('remove_requirement_${entry.id}'),
                label: '移除',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: onRemove,
              ),
          ],
        ),
        AppChoiceField<String>(
          key: ValueKey<String>('material_select_${entry.id}'),
          label: '要交什么',
          value: selected?.ref,
          helper: selectHint,
          hint: options.isEmpty ? '暂无可选原件' : '请选择原件',
          options: {for (final item in options) item.ref: item.label},
          onChanged: enabled && options.isNotEmpty
              ? (ref) {
                  entry.materialRef = ref;
                  onChanged();
                }
              : null,
        ),
        const SizedBox(height: AppSpacing.md),
        if (entry.kind == WorkRequirementKind.table)
          ..._tableFields()
        else
          ..._textFields(),
      ],
    );
  }

  List<Widget> _tableFields() {
    return [
      _field(
        key: ValueKey<String>('rows_${entry.id}'),
        controller: entry.expectedRows,
        label: '需要多少人',
        hint: '例如：2',
        helper: '填表格里的数据行数',
        numeric: true,
      ),
      const SizedBox(height: AppSpacing.md),
      _field(
        key: ValueKey<String>('columns_${entry.id}'),
        controller: entry.requiredColumns,
        label: '哪些列',
        hint: '例如：姓名、部门、金额',
        helper: '用顿号或逗号分开',
      ),
      const SizedBox(height: AppSpacing.md),
      _field(
        key: ValueKey<String>('amount_column_${entry.id}'),
        controller: entry.amountColumn,
        label: '核对哪一列金额（选填）',
        hint: '例如：金额',
      ),
      const SizedBox(height: AppSpacing.md),
      _field(
        key: ValueKey<String>('expected_total_${entry.id}'),
        controller: entry.expectedTotal,
        label: '合计金额（选填）',
        hint: '例如：40.00',
        helper: '和金额列一起填写才核对',
      ),
    ];
  }

  List<Widget> _textFields() {
    return [
      _field(
        key: ValueKey<String>('text_heading_${entry.id}'),
        controller: entry.textHeading,
        label: '说明中要写清的内容',
        hint: '例如：核算依据',
        helper: '填写文件里的小标题，下面再写必须出现的内容',
      ),
      const SizedBox(height: AppSpacing.md),
      _field(
        key: ValueKey<String>('minimum_characters_${entry.id}'),
        controller: entry.minimumCharacters,
        label: '至少写多少字（选填）',
        hint: '不填时至少 1 个字',
        numeric: true,
      ),
      const SizedBox(height: AppSpacing.md),
      _field(
        key: ValueKey<String>('required_contents_${entry.id}'),
        controller: entry.requiredContents,
        label: '还必须写到（选填）',
        hint: '例如：在职、总人数',
        helper: '用顿号或逗号分开',
      ),
    ];
  }

  Widget _field({
    required Key key,
    required TextEditingController controller,
    required String label,
    String? hint,
    String? helper,
    bool numeric = false,
  }) {
    return AppInput(
      key: key,
      controller: controller,
      enabled: enabled,
      keyboardType: numeric
          ? const TextInputType.numberWithOptions()
          : TextInputType.text,
      inputFormatters: numeric
          ? <TextInputFormatter>[
              FilteringTextInputFormatter.allow(RegExp(r'[0-9]')),
            ]
          : null,
      textInputAction: TextInputAction.next,
      label: label,
      hint: hint,
      helper: helper,
    );
  }
}
