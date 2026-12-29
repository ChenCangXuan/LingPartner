import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../core/time/testable_clock.dart';
import '../../../core/utils/task_date_utils.dart';
import '../../../observe/automation/automation_flow_runtime.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_date_time_picker.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_section_title.dart';
import '../../../widgets/common/app_sheet_content.dart';
import '../../../widgets/common/folio_tab.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../partner_card_parts.dart';
import 'automation_flow_section.dart';
import 'phone_schedule_model.dart';

export 'phone_schedule_model.dart';

part 'phone_schedule_editor.dart';

Future<bool> confirmPhoneSchedule(
  BuildContext context,
  PhoneSchedule draft,
  PhoneSchedulePort port,
) async => await _showScheduleEditor(context, port: port, draft: draft) == true;

String phoneScheduleSummary(PhoneSchedule value) => _scheduleTiming(value);

Future<String> _explainFailure(
  BuildContext context,
  Object error,
  String fallback,
) async {
  if (error is! PhoneScheduleFailure) return fallback;
  final settings = error.settings;
  if (settings != null &&
      await AppConfirmDialog.show(
            context,
            title: '需要手机权限',
            content: error.message,
            confirmLabel: '去设置',
            cancelLabel: '稍后再说',
          ) ==
          true &&
      context.mounted) {
    await settings();
  }
  return error.message;
}

/// 手机自动化首页。固定安排只读写注入的本机端口，不读取其他例行任务。
class PhoneSchedulePage extends StatefulWidget {
  const PhoneSchedulePage({
    super.key,
    required this.port,
    required this.onNightSleep,
    this.draft,
    this.flowRuntime,
  });

  final PhoneSchedulePort port;
  final Future<void> Function(BuildContext) onNightSleep;

  /// 本机多步规则运行时。未装配时整段隐藏。
  final AutomationFlowRuntime? flowRuntime;

  /// 由对话或自然语言解析产生的待确认草稿。只用于预填编辑弹层，
  /// 人不点保存就不会写入或开启。
  final PhoneSchedule? draft;

  @override
  State<PhoneSchedulePage> createState() => _PhoneSchedulePageState();
}

class _PhoneSchedulePageState extends State<PhoneSchedulePage> {
  List<PhoneSchedule>? _items;
  bool _loading = true;
  bool _loadFailed = false;
  String? _notice;
  String? _changingId;
  bool _openingNightSleep = false;
  bool _editorOpen = false;
  int _read = 0;
  late final AppLifecycleListener _lifecycle;
  Timer? _receipt;

  // The phone runs the actual alarm. This one-shot timer only refreshes the
  // visible receipt after the next occurrence and its delivery grace period.
  void _watchReceipt(List<PhoneSchedule> items) {
    _receipt?.cancel();
    final now = TestableClock.now();
    final due =
        items
            .where((s) => s.enabled)
            .map((s) => s.next)
            .whereType<DateTime>()
            .where((at) => at.isAfter(now.subtract(const Duration(minutes: 1))))
            .toList()
          ..sort();
    if (due.isEmpty) return;
    final at = due.first;
    final wait = at.difference(now);
    final delay = wait.isNegative
        ? const Duration(seconds: 62)
        : const Duration(seconds: 2);
    _receipt = Timer(wait + delay, () {
      if (mounted &&
          !_editorOpen &&
          _changingId == null &&
          ModalRoute.isCurrentOf(context) != false) {
        unawaited(_load(keepContent: true));
      }
    });
  }

  @override
  void dispose() {
    _receipt?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (mounted && !_editorOpen && _changingId == null) {
          unawaited(_load(keepContent: true));
        }
      },
    );
    _load(notify: false);
    if (widget.draft != null) _openDraftAfterFrame(widget.draft);
  }

  @override
  void didUpdateWidget(PhoneSchedulePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.port, widget.port)) _load();
    if (widget.draft != null && widget.draft != oldWidget.draft) {
      _openDraftAfterFrame(widget.draft);
    }
  }

  void _openDraftAfterFrame(PhoneSchedule? draft) {
    if (draft == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_openEditor(draft: draft));
    });
  }

  Future<void> _load({bool keepContent = false, bool notify = true}) async {
    final read = ++_read;
    void begin() {
      _loading = keepContent ? _items == null : true;
      _loadFailed = false;
    }

    if (notify && mounted) {
      setState(begin);
    } else {
      begin();
    }
    try {
      final result = await widget.port.list();
      if (!mounted || read != _read) return;
      _watchReceipt(result);
      setState(() {
        _items = List<PhoneSchedule>.unmodifiable(result);
        _loading = false;
        _loadFailed = false;
      });
    } catch (_) {
      if (!mounted || read != _read) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  Future<void> _openNightSleep() async {
    if (_openingNightSleep) return;
    setState(() {
      _openingNightSleep = true;
      _notice = null;
    });
    try {
      await widget.onNightSleep(context);
    } catch (_) {
      if (mounted) {
        setState(() => _notice = '今晚安睡暂时没有打开，请稍后再试。');
      }
    } finally {
      if (mounted) {
        setState(() => _openingNightSleep = false);
        unawaited(_load(keepContent: true));
      }
    }
  }

  Future<void> _openEditor({
    PhoneSchedule? existing,
    PhoneSchedule? draft,
  }) async {
    if (_editorOpen) return;
    setState(() => _editorOpen = true);
    try {
      await _showScheduleEditor(
        context,
        port: widget.port,
        existing: existing,
        draft: draft,
      );
      if (mounted) await _load(keepContent: true);
    } finally {
      if (mounted) {
        setState(() => _editorOpen = false);
      } else {
        _editorOpen = false;
      }
    }
  }

  Future<void> _toggle(PhoneSchedule schedule) async {
    if (_changingId != null || _editorOpen) return;
    setState(() {
      _changingId = schedule.id;
      _notice = null;
    });
    try {
      await widget.port.save(
        schedule.copyWith(enabled: !schedule.enabled, next: null),
      );
      if (mounted) await _load(keepContent: true);
    } catch (error) {
      if (!mounted) return;
      final message = await _explainFailure(
        context,
        error,
        schedule.enabled ? '没有暂停成功，请重试。' : '没有恢复成功，请重试。',
      );
      if (mounted) setState(() => _notice = message);
    } finally {
      if (mounted) setState(() => _changingId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return PrimaryPageScaffold(
      title: '手机自动化',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: PageListEdge(
        child: ListView(
          padding: const EdgeInsets.only(
            top: AppSpacing.sm,
            bottom: AppSpacing.xl,
          ),
          children: [
            _NightSleepCard(onTap: _openingNightSleep ? null : _openNightSleep),
            const SizedBox(height: AppSpacing.xl),
            AppSectionTitle(
              '固定安排',
              trailing: AppButton(
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                label: '新建',
                onPressed: _editorOpen ? null : () => unawaited(_openEditor()),
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            if (items?.isNotEmpty == true)
              Text(
                '到点后，只在这台手机上显示通知',
                style: context.textTheme.bodySmall?.copyWith(
                  color: context.tokenColors.textSecondary,
                ),
              ),
            if (_notice case final notice?) ...[
              const SizedBox(height: AppSpacing.md),
              _InlineMessage(text: notice),
            ],
            const SizedBox(height: AppSpacing.md),
            if (_loading && items == null)
              const AppLoadingState(message: '正在读取固定安排')
            else if (items == null && _loadFailed)
              PartnerCardSurface(
                child: AppEmptyState(
                  size: EmptyStateSize.section,
                  icon: AppIcons.warning,
                  title: '暂时读不到固定安排',
                  primaryActionLabel: '重试',
                  onPrimaryAction: () => unawaited(_load()),
                ),
              )
            else ...[
              if (_loadFailed) ...[
                _InlineMessage(
                  text: '暂时没有读到最新安排，下面可能不是最新的。',
                  actionLabel: '重试',
                  onAction: () => unawaited(_load(keepContent: true)),
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              ..._scheduleContent(items ?? const <PhoneSchedule>[]),
            ],
            const SizedBox(height: AppSpacing.xl),
            AutomationFlowSection(runtime: widget.flowRuntime),
          ],
        ),
      ),
    );
  }

  List<Widget> _scheduleContent(List<PhoneSchedule> items) {
    if (items.isEmpty) {
      return const [
        PartnerCardSurface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppEmptyState(
                title: '还没有固定安排',
                description: '到点后，只在这台手机上显示通知',
                size: EmptyStateSize.inline,
                showIcon: false,
              ),
              _OfflineScheduleHint(),
            ],
          ),
        ),
      ];
    }
    return [
      for (var index = 0; index < items.length; index++) ...[
        if (index > 0) const SizedBox(height: AppSpacing.md),
        _ScheduleCard(
          key: ValueKey('phone_schedule_${items[index].id}'),
          schedule: items[index],
          busy: _changingId == items[index].id,
          actionsEnabled: _changingId == null && !_editorOpen,
          onEdit: () => unawaited(_openEditor(existing: items[index])),
          onToggle: () => unawaited(_toggle(items[index])),
        ),
      ],
    ];
  }
}

class _NightSleepCard extends StatelessWidget {
  const _NightSleepCard({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return PartnerCardSurface(
      child: AppSheetRow(
        icon: AppIcons.moon,
        title: const Text('今晚安睡'),
        subtitle: const Text('检查家人来电和夜间静音设置'),
        trailing: Icon(
          AppIcons.chevronRight,
          size: AppIconSize.sm,
          color: context.tokenColors.textTertiary,
        ),
        onTap: onTap,
      ),
    );
  }
}

class _OfflineScheduleHint extends StatelessWidget {
  const _OfflineScheduleHint();
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(
      left: AppSpacing.md,
      right: AppSpacing.md,
      bottom: AppSpacing.sm,
    ),
    child: Text(
      '离线可用，不调用模型',
      style: context.textTheme.bodySmall?.copyWith(
        color: context.tokenColors.textSecondary,
      ),
    ),
  );
}

class _LocalNotificationNote extends StatelessWidget {
  const _LocalNotificationNote({this.pending = false});

  final bool pending;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return PartnerCardSurface(
      child: ColoredBox(
        color: colors.primaryTint1,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                AppIcons.bellRing,
                size: AppIconSize.md,
                color: colors.primaryText,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      pending ? '待确认草稿，尚未开启' : '到点后，只在这台手机上显示通知',
                      style: PartnerTypography.cardTitle(
                        colors,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      pending ? '点「保存」后才会生效。不需要联网，也不调用模型。' : '离线可用，不调用模型',
                      style: context.textTheme.bodySmall?.copyWith(
                        color: colors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InlineMessage extends StatelessWidget {
  const _InlineMessage({required this.text, this.actionLabel, this.onAction});

  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return Semantics(
      liveRegion: true,
      child: PartnerCardSurface(
        child: ColoredBox(
          color: colors.statusWarningTint,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.sm,
              AppSpacing.sm,
              AppSpacing.sm,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.warning,
                  size: AppIconSize.md,
                  color: colors.statusWarning,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    text,
                    style: context.textTheme.bodySmall?.copyWith(
                      color: colors.textPrimary,
                    ),
                  ),
                ),
                if (actionLabel != null && onAction != null)
                  AppButton(
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    label: actionLabel!,
                    onPressed: onAction,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ScheduleCard extends StatelessWidget {
  const _ScheduleCard({
    super.key,
    required this.schedule,
    required this.busy,
    required this.actionsEnabled,
    required this.onEdit,
    required this.onToggle,
  });

  final PhoneSchedule schedule;
  final bool busy;
  final bool actionsEnabled;
  final VoidCallback onEdit;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final statusColor = schedule.enabled && schedule.blockedBy == null
        ? colors.statusSuccess
        : colors.textSecondary;
    final outcome = _outcomeText(schedule.lastOutcome);
    final outcomeWarns = _outcomeWarns(schedule.lastOutcome);
    return PartnerCardSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: actionsEnabled ? onEdit : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.lg,
                AppSpacing.lg,
                AppSpacing.md,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          schedule.title,
                          style: PartnerTypography.cardTitle(
                            colors,
                            size: PartnerTypography.titleLarge,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            schedule.enabled
                                ? AppIcons.bellRing
                                : AppIcons.pause,
                            size: AppIconSize.sm,
                            color: statusColor,
                          ),
                          const SizedBox(width: AppSpacing.xs),
                          Text(
                            !schedule.enabled
                                ? '已暂停'
                                : schedule.blockedBy != null
                                ? '需处理'
                                : '已开启',
                            style: PartnerTypography.cardTitle(
                              colors,
                              size: PartnerTypography.bodySmall,
                              color: statusColor,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    _scheduleTiming(schedule),
                    style: context.textTheme.titleSmall?.copyWith(
                      color: colors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    schedule.message.trim().isEmpty
                        ? '未填写提醒正文'
                        : schedule.message.trim(),
                    style: context.textTheme.bodyMedium?.copyWith(
                      color: colors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  _ScheduleFact(
                    icon: AppIcons.calendarClock,
                    label: '下一次',
                    value: _nextText(schedule),
                    muted: schedule.next == null,
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  _ScheduleFact(
                    icon: AppIcons.history,
                    label: '上一次',
                    value: outcome,
                    warn: outcomeWarns,
                    muted: schedule.lastOutcome?.trim().isEmpty ?? true,
                  ),
                ],
              ),
            ),
          ),
          Divider(
            height: PartnerTheme.borderWidthThin,
            thickness: AppSpacing.dividerWidth,
            color: colors.dividerLine,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Row(
              children: [
                Expanded(
                  child: AppButton(
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    width: AppButtonWidth.fill,
                    label: '编辑',
                    onPressed: actionsEnabled ? onEdit : null,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: AppButton(
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    width: AppButtonWidth.fill,
                    label: schedule.enabled ? '暂停' : '恢复',
                    loading: busy,
                    loadingLabel: '提交中',
                    onPressed: actionsEnabled ? onToggle : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ScheduleFact extends StatelessWidget {
  const _ScheduleFact({
    required this.icon,
    required this.label,
    required this.value,
    this.warn = false,
    this.muted = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool warn;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final labelStyle = context.textTheme.bodySmall?.copyWith(
      color: colors.textSecondary,
    );
    final valueColor = warn
        ? colors.statusWarning
        : muted
        ? colors.textSecondary
        : colors.textPrimary;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: AppIconSize.sm, color: colors.textSecondary),
        const SizedBox(width: AppSpacing.s1_5),
        Expanded(
          child: Text.rich(
            TextSpan(
              style: labelStyle,
              children: [
                TextSpan(text: '$label：'),
                TextSpan(
                  text: value,
                  style: labelStyle?.copyWith(
                    color: valueColor,
                    fontWeight: muted ? FontWeight.w400 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

String _clockText(int minuteOfDay) {
  if (minuteOfDay < 0 || minuteOfDay >= 24 * 60) return '--:--';
  final hour = (minuteOfDay ~/ 60).toString().padLeft(2, '0');
  final minute = (minuteOfDay % 60).toString().padLeft(2, '0');
  return '$hour:$minute';
}

List<int> _validWeekdays(Iterable<int> days) {
  return days.where((day) => day >= 1 && day <= 7).toSet().toList()..sort();
}

String _weekdayText(Iterable<int> weekdays) {
  final days = _validWeekdays(weekdays);
  if (days.isEmpty) return '星期未设置';
  if (days.length == 7) return '每天';
  if (days.length == 5 && days.every((day) => day <= 5)) return '工作日';
  if (days.length == 2 && days[0] == 6 && days[1] == 7) return '周末';
  const names = ['一', '二', '三', '四', '五', '六', '日'];
  return '每${days.map((day) => '周${names[day - 1]}').join('、')}';
}

String _scheduleTiming(PhoneSchedule schedule) =>
    '${_weekdayText(schedule.weekdays)} ${_clockText(schedule.minuteOfDay)}';

String _nextText(PhoneSchedule schedule) {
  if (schedule.blockedBy == 'notifications') return '请开启通知权限';
  if (schedule.blockedBy == 'alarms') return '请允许精确闹钟';
  final next = schedule.next;
  if (next != null) return next.toLocal().toUiDateTime();
  return schedule.enabled ? '暂未安排' : '已暂停';
}

String _outcomeText(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return '还没有记录';
  return switch (value.toLowerCase()) {
    'shown' || 'displayed' || 'delivered' || 'notified' => '已显示通知',
    'missed' || 'skipped' || 'expired' => '已错过',
    'unconfirmed' || 'unknown' || 'pending' => '未确认是否显示',
    'submitted' => '已提交通知，未确认是否显示',
    'blocked' => '未获通知权限',
    'failed' => '没有显示成功',
    _ => value,
  };
}

bool _outcomeWarns(String? raw) {
  final value = raw?.trim().toLowerCase() ?? '';
  if (value.isEmpty) return false;
  return value.contains('错过') ||
      value.contains('未确认') ||
      value.contains('失败') ||
      value == 'missed' ||
      value == 'unconfirmed' ||
      value == 'failed' ||
      value == 'skipped' ||
      value == 'expired';
}
