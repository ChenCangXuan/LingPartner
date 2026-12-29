/// 工作列表的共用小结与时间分组（由 `worker_list_page.dart` 转发导出）。
library;

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/persona_keys.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/app_icons.dart';
import '../data/db/databases.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_data_layer.dart';
import '../widgets/common/app_info_pill.dart';
import 'worker_filter_semantics.dart';
import 'runtime/app_runtime_container.dart';

/// 列表与伙伴专属页下部共用的四件套：图标 + 标题 + 一句话摘要 + 时间。
class WorkerRecordTile extends StatelessWidget {
  const WorkerRecordTile({super.key, required this.row, this.onTap});

  final WorkerAssignmentRow row;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String summary = workerRowSummary(row);
    final bool local = row.kind == 'local';
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(
          vertical: AppSpacing.s2_5,
          horizontal: AppSpacing.sm,
        ),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: tokens.dividerLine,
              width: AppSpacing.dividerWidth,
            ),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.half),
              // 纯装饰图标用中性色（契约 08 §8.12b.5）：设备类型不是状态，
              // 也不是可点击入口，强调色在全域表示「可点击的入口」。
              child: Icon(
                local ? AppIcons.smartphone : AppIcons.cloud,
                size: AppIconSize.md,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.s2_5),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    row.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PartnerTypography.cardTitle(
                      tokens,
                      size: PartnerTypography.bodyMedium,
                      weight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    summary,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      color: tokens.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                Text(
                  workerRowTime(row),
                  style: PartnerTypography.monoNum(
                    tokens.textTertiary,
                    size: PartnerTypography.caption,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                _WorkerCompletionMark(row: row),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 完成状态标记：只有真的 completed / failed 才显示，其余状态不占位。
class _WorkerCompletionMark extends StatelessWidget {
  const _WorkerCompletionMark({required this.row});

  final WorkerAssignmentRow row;

  @override
  Widget build(BuildContext context) {
    final String? state = row.latestReportState;
    final bool completed = state == 'completed';
    final bool failed = state == 'failed';
    if (!completed && !failed) return const SizedBox.shrink();
    return AppInfoPill(
      key: ValueKey<String>('workerRecordState-${row.id}'),
      label: completed ? '已完成' : '失败',
      icon: completed ? AppIcons.checkCircle : AppIcons.close,
      tone: completed ? AppInfoPillTone.primary : AppInfoPillTone.error,
    );
  }
}

/// 读本机工作线，按统一档位过滤后倒序返回（伙伴专属页与列表共用口径）。
Future<List<WorkerAssignmentRow>> loadLocalWorkerRows() async {
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  if (layer == null) return const <WorkerAssignmentRow>[];
  final String personaKey =
      CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
      PartnerPersonaKeys.dafeiyu;
  final WorkerAssignmentStore store = WorkerAssignmentStore(
    db: layer.partnerDatabase,
  );
  final List<WorkerAssignmentRow> rows = await store.listForPersona(
    personaKey,
    kind: 'local',
  );
  return sortWorkerRowsForDisplay(
    filterWorkerRows(rows, MissionBoardFilter.all),
  );
}

/// 列表展示顺序：时间真源倒序，同时间按 id 倒序。
List<WorkerAssignmentRow> sortWorkerRowsForDisplay(
  Iterable<WorkerAssignmentRow> rows,
) {
  final List<WorkerAssignmentRow> sorted = List<WorkerAssignmentRow>.of(rows);
  sorted.sort((WorkerAssignmentRow a, WorkerAssignmentRow b) {
    final DateTime? atA = workerRowSortAt(a);
    final DateTime? atB = workerRowSortAt(b);
    final int byTime = (atB ?? DateTime.fromMillisecondsSinceEpoch(0))
        .compareTo(atA ?? DateTime.fromMillisecondsSinceEpoch(0));
    if (byTime != 0) return byTime;
    return b.id.compareTo(a.id);
  });
  return sorted;
}

/// 一条工作线的摘要：取报告的 summary；没有报告就如实说没有。
String workerRowSummary(WorkerAssignmentRow row) {
  final String? summary = row.latestReportSummary;
  if (summary != null && summary.trim().isNotEmpty) return summary.trim();
  return '还没有报告';
}

/// 工作线的时间真源：报告时刻优先，否则最后更新，最后建账。
DateTime? workerRowSortAt(WorkerAssignmentRow row) =>
    parseWorkerIso(row.latestReportAt) ??
    parseWorkerIso(row.updatedAt) ??
    parseWorkerIso(row.createdAt);

/// 一条工作线的时间：报告时刻优先，否则取最后更新时间。
String workerRowTime(WorkerAssignmentRow row) {
  final DateTime? at = workerRowSortAt(row);
  return at == null ? '' : formatWorkerClock(at);
}

/// 解析落库的 ISO 时间；解析不了就返回 null（不猜）。
DateTime? parseWorkerIso(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  return DateTime.tryParse(raw)?.toLocal();
}

String formatWorkerClock(DateTime at) {
  final String hh = at.hour.toString().padLeft(2, '0');
  final String mm = at.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

/// 按时间分组（今天 / 昨天 / yyyy-MM-dd），组内保持原顺序。
List<WorkerDayGroup> groupWorkerRowsByDay(
  List<WorkerAssignmentRow> rows, {
  DateTime? now,
}) {
  final DateTime today = now ?? DateTime.now();
  final List<WorkerDayGroup> groups = <WorkerDayGroup>[];
  String? currentLabel;
  List<WorkerAssignmentRow>? bucket;
  for (final WorkerAssignmentRow row in rows) {
    final DateTime? at = workerRowSortAt(row);
    final String label = at == null ? '更早' : workerDayLabel(at, today);
    if (label != currentLabel) {
      bucket = <WorkerAssignmentRow>[];
      groups.add(WorkerDayGroup(label: label, rows: bucket));
      currentLabel = label;
    }
    bucket!.add(row);
  }
  return groups;
}

String workerDayLabel(DateTime at, DateTime today) {
  final DateTime d = DateTime(at.year, at.month, at.day);
  final DateTime t = DateTime(today.year, today.month, today.day);
  final int diff = t.difference(d).inDays;
  if (diff == 0) return '今天';
  if (diff == 1) return '昨天';
  return '${at.year}-${_two(at.month)}-${_two(at.day)}';
}

String _two(int v) => v.toString().padLeft(2, '0');

class WorkerDayGroup {
  const WorkerDayGroup({required this.label, required this.rows});

  final String label;
  final List<WorkerAssignmentRow> rows;
}
