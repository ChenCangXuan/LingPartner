import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/partner_surface.dart';
import '../local_rpc.dart';
import '../desktop_notes_connection.dart';

Future<int?> showDesktopDay(
  BuildContext context,
  DesktopNotesConnection connection,
) {
  final day = connection.request('agenda.brief', const {});
  return AppCenterDialog.showBuilder<int>(
    context,
    builder: (dialog) => AppCenterDialog(
      title: '近三日安排',
      formWidth: true,
      child: FutureBuilder<RpcValues>(
        future: day,
        builder: (context, data) {
          if (data.connectionState != ConnectionState.done) {
            return const AppLoadingState(message: '正在读取安排…');
          }
          if (data.hasError) return const Text('暂时无法读取安排。');
          final info = data.requireData;
          final items = (info['items'] as List).cast<RpcValues>();
          final type = Theme.of(context).textTheme;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '今天 ${info['today']} 项　明后天 ${info['upcoming']} 项　逾期 ${info['overdue']} 项',
                style: type.bodyMedium?.copyWith(
                  color: context.tokenColors.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              if (items.isEmpty) const Text('近三天没有已排期的待办。'),
              for (final row in items)
                PartnerActionRow(
                  icon: AppIcons.calendarDays,
                  title: row['title'] as String,
                  subtitle: _label(row, info['date'] as String?),
                  onTap: () => Navigator.pop(dialog, row['id'] as int),
                ),
            ],
          );
        },
      ),
    ),
  );
}

String _label(RpcValues item, String? today) {
  final base = DateTime.tryParse(today ?? '');
  final day = DateTime.tryParse(item['day'] as String? ?? '');
  final relative = base == null || day == null
      ? null
      : switch (DateTime.utc(
          day.year,
          day.month,
          day.day,
        ).difference(DateTime.utc(base.year, base.month, base.day)).inDays) {
          0 => '今天',
          1 => '明天',
          2 => '后天',
          _ => null,
        };
  final time = DateTime.parse(item['time'] as String).toLocal();
  return [
    if (item['overdue'] == true) '逾期',
    ?relative,
    '${time.month} 月 ${time.day} 日',
    if (item['allDay'] == true) '全天' else time.toString().substring(11, 16),
    if (item['recurring'] == true) '重复',
  ].join(' · ');
}
