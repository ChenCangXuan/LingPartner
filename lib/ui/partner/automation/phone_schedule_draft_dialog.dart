import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../observe/automation/automation_flow.dart';
import '../../../observe/automation/phone_schedule_draft.dart';
import '../../../router/model_client.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';

Future<AutomationFlow?> askForSchedule(
  BuildContext context, {
  String initial = '',
  required Future<RouterModelClient?> Function() client,
}) => AppCenterDialog.showBuilder<AutomationFlow>(
  context,
  builder: (_) => _DraftForm(initial: initial, client: client),
);

class _DraftForm extends StatefulWidget {
  const _DraftForm({required this.initial, required this.client});
  final String initial;
  final Future<RouterModelClient?> Function() client;
  @override
  State<_DraftForm> createState() => _DraftFormState();
}

class _DraftFormState extends State<_DraftForm> {
  late final _text = TextEditingController(text: widget.initial);
  ModelCancellation? _request;
  String? _error;

  @override
  void dispose() {
    _request?.cancel();
    _text.dispose();
    super.dispose();
  }

  Future<void> _generate() async {
    if (_request != null || _text.text.trim().isEmpty) return;
    final cancellation = ModelCancellation();
    final prompt = _text.text;
    setState(() {
      _error = null;
      _request = cancellation;
    });
    try {
      final model = await widget.client().timeout(const Duration(seconds: 6));
      if (!mounted || cancellation.isCancelled) return;
      if (model == null) throw const ScheduleDraftQuestion('请先连接模型，或返回手动新建提醒。');
      final result = await draftNotification(
        model: model,
        request: prompt,
        load: (name) => rootBundle.loadString(name),
        cancellation: cancellation,
      );
      if (mounted &&
          !cancellation.isCancelled &&
          ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(result);
      }
    } on ScheduleDraftQuestion catch (e) {
      _error = e.question;
    } on TimeoutException {
      _error = '等待超时，尚未建立安排。可以修改后重试。';
    } on Object {
      _error = '没有得到可核对的提醒，请写清星期、时间和提醒内容。';
    } finally {
      if (mounted) setState(() => _request = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _request != null;
    final usable =
        !busy && _text.text.trim().isNotEmpty && _text.text.length <= 2000;
    return AppCenterDialog(
      title: '请伙伴起草提醒',
      formWidth: true,
      actions: AppDialogActions(
        confirmLabel: '生成草稿',
        confirmLoading: busy,
        onConfirm: usable ? _generate : null,
        onCancel: () => Navigator.pop(context),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AbsorbPointer(
            absorbing: busy,
            child: AppInput(
              label: '什么时候提醒你？',
              controller: _text,
              enabled: !busy,
              hint: '每周一到周五早上 8 点提醒我带钥匙',
              keyboardType: TextInputType.multiline,
              minLines: 3,
              maxLines: 6,
              onChanged: (_) => setState(() {
                _error = null;
              }),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            _error ?? '只把上面这段话交给当前模型。你可以先修改草稿，保存后默认暂停。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: _error == null
                  ? context.tokenColors.textSecondary
                  : context.tokenColors.statusError,
            ),
          ),
        ],
      ),
    );
  }
}
