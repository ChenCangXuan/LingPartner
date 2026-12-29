import 'package:flutter/material.dart';

import '../../../app/phone_schedule_binding.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/quote_aware_text_editing_controller.dart';
import 'phone_schedule.dart';
import 'phone_schedule_draft.dart';

/// Suggestions are separate from Send. Quotes, attachments and follow-ups
/// must stay with the original conversation.
class PhoneScheduleAction extends StatefulWidget {
  const PhoneScheduleAction({
    super.key,
    required this.controller,
    required this.owner,
    this.port = const LocalSchedulePort(),
  });
  final TextEditingController controller;
  final String Function() owner;
  final PhoneSchedulePort port;

  @override
  State<PhoneScheduleAction> createState() => _PhoneScheduleActionState();
}

class _PhoneScheduleActionState extends State<PhoneScheduleAction> {
  bool _reviewing = false;

  Future<void> _review(String text, PhoneSchedule draft) async {
    final field = widget.controller;
    if (_reviewing || field.text != text) return;
    final owner = widget.owner();
    _reviewing = true;
    try {
      FocusScope.of(context).unfocus();
      final saved = await confirmPhoneSchedule(context, draft, widget.port);
      if (!mounted || !saved) return;
      if (widget.controller == field &&
          widget.owner() == owner &&
          field.text == text) {
        field.clear();
      }
      AppToast.show(context, message: '已保存到手机自动化');
    } finally {
      _reviewing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!supportsPhoneSchedules) return const SizedBox.shrink();
    final field = widget.controller;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: field,
      builder: (context, value, _) {
        if ((field is QuoteAwareTextEditingController && field.hasQuotes) ||
            !value.composing.isCollapsed ||
            value.text.trim().isEmpty ||
            value.text.length > 240) {
          return const SizedBox.shrink();
        }
        final draft = parsePhoneScheduleDraft(value.text);
        if (draft == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.xs),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  phoneScheduleSummary(draft),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: context.tokenColors.textSecondary,
                  ),
                ),
              ),
              AppButton(
                key: const ValueKey('phone_schedule_offer'),
                label: '设为手机提醒',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: () => _review(value.text, draft),
              ),
            ],
          ),
        );
      },
    );
  }
}
