import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';
import '../domain/lead_profile.dart';
import '../application/lead_profile_generator.dart';

class LeadProfileFields {
  final description = TextEditingController();
  final method = TextEditingController();
  final preference = TextEditingController();
  final background = TextEditingController();
  final report = TextEditingController();
  bool enabled = true;
  void load(LeadProfile p) {
    method.text = p.method;
    preference.text = p.preference;
    background.text = p.context;
    report.text = p.report;
    enabled = p.reportEnabled;
  }

  LeadProfile read(String mandate) => LeadProfile(
    mandate,
    method: method.text.trim(),
    preference: preference.text.trim(),
    context: background.text.trim(),
    report: report.text.trim(),
    reportEnabled: enabled,
  );
  void dispose() {
    for (final field in [description, method, preference, background, report]) {
      field.dispose();
    }
  }

  List<Widget> build(BuildContext context, bool canEdit, VoidCallback changed) {
    Widget input(String label, String hint, TextEditingController controller) =>
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.lg),
          child: AppInput(
            label: label,
            hint: hint,
            controller: controller,
            enabled: canEdit,
            minLines: 1,
            maxLines: 3,
            onChanged: (_) => changed(),
          ),
        );
    return [
      input('工作方式', LeadProfile.defaultMethod, method),
      input('协作偏好', '例如：派出前先问我，简单工作亲自做', preference),
      const SizedBox(height: AppSpacing.md),
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: Text('向伙伴汇报', style: context.textTheme.bodyMedium),
        value: enabled,
        onChanged: canEdit
            ? (v) {
                enabled = v;
                changed();
              }
            : null,
      ),
      if (enabled) input('汇报偏好', LeadProfile.defaultReport, report),
      ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: Text('上下文建议', style: context.textTheme.bodyMedium),
        subtitle: Text('只记录建议，不会自动读取或分享资料', style: context.textTheme.bodySmall),
        children: [
          input('建议参考的资料', '例如：本件验收清单、用户确认的约定', background),
          const SizedBox(height: AppSpacing.md),
        ],
      ),
    ];
  }
}

class LeadDraftDialog extends StatefulWidget {
  const LeadDraftDialog({
    super.key,
    required this.initial,
    required this.generate,
    required this.workspace,
    required this.onInput,
  });
  final String initial;
  final LeadGenerate generate;
  final String? workspace;
  final ValueChanged<String> onInput;
  @override
  State<LeadDraftDialog> createState() => _LeadDraftDialogState();
}

class _LeadDraftDialogState extends State<LeadDraftDialog> {
  late final input = TextEditingController(text: widget.initial);
  bool busy = false;
  String? error;
  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> run() async {
    if (busy) return;
    final value = input.text.trim();
    if (value.isEmpty || value.length > 1600) {
      setState(() => error = '请用 1 到 1600 个字描述分工。');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final draft = await widget.generate(value);
      if (!mounted) return;
      if (draft['error'] case final String message) {
        setState(() => error = message);
        return;
      }
      if (![
        'name',
        'mandate',
        'exclusions',
        'preference',
        'context',
        'report',
        'method',
      ].every((key) => draft[key] is String)) {
        throw const FormatException();
      }
      Navigator.of(context).pop(draft);
    } on Object {
      if (mounted) setState(() => error = '未生成资料，请检查模型设置和连接。');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AppCenterDialog(
    title: '一句话生成',
    formWidth: true,
    showClose: false,
    actions: AppDialogActions(
      cancelLabel: '手动填写',
      cancelEnabled: !busy,
      onCancel: () => Navigator.pop(context),
      confirmLabel: error == null ? '生成负责人' : '重试',
      confirmLoading: busy,
      onConfirm: busy ? null : run,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: AppSpacing.sm,
      children: [
        if (widget.workspace case final label?) Text('工作区 · $label'),
        AppInput(
          controller: input,
          enabled: !busy,
          onChanged: widget.onInput,
          label: '希望这位负责人做什么？',
          hint: '负责手机体验，核对流程和提示，涉及权限先问我。',
          minLines: 3,
          maxLines: 6,
          errorText: error,
        ),
        Text(
          widget.workspace == null
              ? '只将这段描述发给当前模型。草稿将替换表单文字，确认后才会保存。'
              : '电脑模型只接收这段描述、工作区名和可用工具。草稿将替换表单文字，确认后才会任命。',
          style: context.textTheme.bodySmall,
        ),
      ],
    ),
  );
}
