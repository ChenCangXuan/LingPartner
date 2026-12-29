import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../../app/phone_schedule_binding.dart' show openPhoneSchedules;
import '../../../../bootstrap/edition_ports.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../widgets/common/app_sheet_content.dart';

/// 只提供导航。安睡计划、权限和执行结果都在详情页核实。
class NightSleepEntry extends StatelessWidget {
  const NightSleepEntry({super.key, this.personal, this.onOpen});

  final bool? personal;
  final Future<void> Function(BuildContext)? onOpen;

  @override
  Widget build(BuildContext context) {
    if (!(personal ?? EditionPorts.personal) ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return const SizedBox.shrink();
    }
    return AppSheetRow(
      icon: AppIcons.moon,
      title: const Text('手机自动化'),
      value: '今晚安睡',
      trailing: Icon(
        AppIcons.chevronRight,
        size: AppIconSize.sm,
        color: context.tokenColors.textTertiary,
      ),
      onTap: () async {
        final open = onOpen;
        if (open != null) {
          await open(context);
          return;
        }
        await openPhoneSchedules(context);
      },
    );
  }
}
