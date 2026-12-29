import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_date_time_picker.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_section_title.dart';
import '../../../widgets/common/app_sheet_content.dart';
import '../../../widgets/common/app_toggle.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../partner_card_parts.dart';
import 'night_sleep_state.dart';

export 'night_sleep_state.dart';

part 'night_sleep_status.dart';
part 'night_sleep_page.dart';
part 'night_sleep_editors.dart';
part 'night_sleep_records.dart';

/// 对话和掌控看板共用的只读摘要。只有明确的详情按钮能离开原位置。
class NightSleepSummary extends StatelessWidget {
  const NightSleepSummary({super.key, required this.view, this.onOpen});

  final NightSleepView view;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final records = view.familyMissed;
    final count = records?.length ?? 0;
    final closed = view.phase == NightPhase.restored;
    final label = switch (view.phase) {
      _ when !view.unlocked => '查看详情',
      NightPhase.recoveryNeeded || NightPhase.restoring => '查看恢复情况',
      _ when count > 0 => '查看家人未接',
      NightPhase.restored => '查看本次记录',
      NightPhase.active => '查看安睡安排',
      _ => '查看睡前检查',
    };
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _NightHeader(view: view, summary: true),
        if (view.unlocked)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.md,
              AppSpacing.lg,
              AppSpacing.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!view.showRecords || view.phase == NightPhase.active)
                  _SummaryFacts(view),
                if (view.showRecords)
                  _Fact(
                    icon: AppIcons.history,
                    text: records == null
                        ? '家人未接记录待核实'
                        : count == 0
                        ? '没有家人未接来电'
                        : '家人未接来电 $count 通',
                  ),
              ],
            ),
          ),
      ],
    );
    final open = onOpen == null
        ? null
        : Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.xs,
              AppSpacing.md,
              AppSpacing.md,
            ),
            child: AppButton(
              width: AppButtonWidth.fill,
              size: AppButtonSize.small,
              variant: closed || !view.unlocked
                  ? AppButtonVariant.neutral
                  : AppButtonVariant.primary,
              label: label,
              onPressed: onOpen,
            ),
          );
    return PartnerCardSurface(
      child: LayoutBuilder(
        builder: (context, bounds) {
          // 消息流自己滚动。看板若给了固定高度，只滚动正文，保留详情入口。
          final limited = bounds.hasBoundedHeight;
          final tiny = bounds.maxHeight < kMinInteractiveDimension * 2;
          final body = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (limited && !tiny)
                Flexible(
                  child: SingleChildScrollView(primary: false, child: content),
                )
              else
                content,
              ?open,
            ],
          );
          return tiny
              ? SingleChildScrollView(primary: false, child: body)
              : body;
        },
      ),
    );
  }
}

class _SummaryFacts extends StatelessWidget {
  const _SummaryFacts(this.view);
  final NightSleepView view;

  @override
  Widget build(BuildContext context) {
    final plan = view.plan;
    final names = view.selected;
    final family = names.map((n) => n.name).toSet().take(3).join('、');
    final time = plan.restoreTime;
    final independent =
        view.finding(NightCheck.offline).verdict == NightVerdict.passed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Fact(
          icon: AppIcons.users,
          text: view.familyProblem != null
              ? '响铃名单待核对'
              : '响铃名单 · $family${names.length > 3 ? '等 ${names.length} 个号码' : ''}',
        ),
        const _Fact(icon: AppIcons.readAloudOff, text: '其他来电静音、不振动，不挂断、不改网络'),
        _Fact(
          icon: plan.remindMissed ? AppIcons.bell : AppIcons.bellOff,
          text: plan.remindMissed ? '仅家人未接再提醒一次，不自动拨号' : '今晚不追加未接提醒',
        ),
        _Fact(
          icon: AppIcons.clock,
          text: time != null && view.validTime
              ? '${_clock(time)} · ${view.restoreNote ?? '计划恢复本次改动'}'
              : '恢复时间待选择',
        ),
        _Fact(
          icon: AppIcons.smartphone,
          text: independent ? '手机独立执行，电脑可以关机' : '手机能否独立执行还需核实',
        ),
      ],
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
    child: PartnerCardLabel(
      icon: icon,
      color: context.tokenColors.textSecondary,
      child: Text(text, style: context.textTheme.bodyMedium),
    ),
  );
}

String _clock(TimeOfDay time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

/// 看板的只读入口。设备设置不能替代 [NightSleepPage] 所需的来电与恢复核实。
class NightPreflightPage extends StatefulWidget {
  const NightPreflightPage({
    super.key,
    required this.inspect,
    this.onConfigure,
  });

  final VoidCallback? onConfigure;

  /// 每次重新读取本机状态。callLogAccess 只查权限，不读取通话记录。
  final Future<Map<String, bool?>> Function() inspect;

  @override
  State<NightPreflightPage> createState() => _NightPreflightPageState();
}

enum _PreflightProblem {
  locked('请解锁手机后重试', AppIcons.lock),
  unknown('无法确认手机是否已解锁', AppIcons.lock),
  failed('未能读取手机设置', AppIcons.warning);

  const _PreflightProblem(this.message, this.icon);
  final String message;
  final IconData icon;
}

class _NightPreflightPageState extends State<NightPreflightPage>
    with WidgetsBindingObserver {
  int _request = 0;
  bool _busy = false;
  Map<String, bool?>? _settings;
  _PreflightProblem? _problem;

  bool get _foreground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inspect();
  }

  @override
  void didUpdateWidget(NightPreflightPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.inspect != widget.inspect) _inspect();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _inspect();

  // 离开前台就清空。即使旧请求在下次解锁后才返回，也不能显示上次的结果。
  Future<void> _inspect({bool manual = false}) async {
    if (manual && (_busy || !_foreground)) return;
    final request = ++_request;
    setState(() {
      _busy = _foreground;
      _settings = null;
      _problem = null;
    });
    if (!_foreground) return;
    Map<String, bool?>? settings;
    _PreflightProblem? problem;
    try {
      final result = await widget.inspect().timeout(
        const Duration(seconds: 10),
      );
      if (!mounted || request != _request || !_foreground) return;
      switch (result['unlocked']) {
        case true:
          settings = Map.unmodifiable(result);
        case false:
          problem = _PreflightProblem.locked;
        case null:
          problem = _PreflightProblem.unknown;
      }
    } catch (_) {
      problem = _PreflightProblem.failed;
    }
    if (!mounted || request != _request || !_foreground) return;
    setState(() {
      _busy = false;
      _settings = settings;
      _problem = problem;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final problem = _problem;
    return PrimaryPageScaffold(
      title: '睡前检查',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: PageListEdge(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.onConfigure == null)
                      const _PreflightHeader()
                    else
                      Text(
                        '查看手机来电和铃声设置。开启或结束安睡，请进入今晚安睡。',
                        style: context.textTheme.bodyMedium,
                      ),
                    const SizedBox(height: AppSpacing.lg),
                    if (_settings case final settings?)
                      _PreflightFacts(settings)
                    else if (_foreground)
                      Semantics(
                        liveRegion: true,
                        child: AppEmptyState(
                          size: EmptyStateSize.section,
                          icon: problem?.icon ?? AppIcons.clock,
                          title: problem?.message ?? '正在读取手机设置',
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (_foreground)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
              child:
                  widget.onConfigure != null &&
                      _settings != null &&
                      problem == null
                  ? AppButton(
                      width: AppButtonWidth.fill,
                      label: '进入今晚安睡',
                      onPressed: _busy ? null : widget.onConfigure,
                    )
                  : AppButton(
                      width: AppButtonWidth.fill,
                      label: problem == null ? '重新检查' : '重试',
                      loading: _busy,
                      loadingLabel: '正在检查',
                      onPressed: _busy ? null : () => _inspect(manual: true),
                    ),
            ),
        ],
      ),
    );
  }
}

class _PreflightHeader extends StatelessWidget {
  const _PreflightHeader();

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return PartnerCardSurface(
      child: ColoredBox(
        color: colors.primaryTint1,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final illustrate = bounds.maxWidth >= PartnerTypography.h3 * 16;
            return Stack(
              children: [
                if (illustrate)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: CustomPaint(
                      size: const Size(
                        AppSpacing.space16 + AppSpacing.lg,
                        AppSpacing.space16,
                      ),
                      painter: _Sky(colors.primary, false),
                    ),
                  ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    AppSpacing.lg,
                    AppSpacing.lg,
                    illustrate
                        ? AppSpacing.space16 + AppSpacing.lg
                        : AppSpacing.lg,
                    AppSpacing.lg,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '今晚安睡尚未开启',
                        style: PartnerTypography.cardTitle(
                          colors,
                          size: PartnerTypography.h3,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Text(
                        '目前无法保证只让家人来电响铃。',
                        style: context.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        '本次检查未更改手机设置。',
                        style: context.textTheme.bodySmall?.copyWith(
                          color: colors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _PreflightFacts extends StatelessWidget {
  const _PreflightFacts(this.settings);

  final Map<String, bool?> settings;

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme.bodyMedium?.copyWith(
      color: context.tokenColors.textSecondary,
    );
    Widget row(
      String title,
      String key,
      String yes,
      String no, {
      String? note,
    }) {
      final value = switch (settings[key]) {
        true => yes,
        false => no,
        null => '未知',
      };
      return MergeSemantics(
        child: AppSheetRow(
          title: Text(title),
          subtitle: note == null ? null : Text(note),
          trailing: Text(value, style: style),
        ),
      );
    }

    final callRisk =
        settings['voiceCapable'] != true || settings['airplaneMode'] != false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const AppSectionTitle('来电与铃声'),
        if (callRisk)
          const _Fact(icon: AppIcons.warning, text: '现在可能接不到电话')
        else if (settings['ringAudible'] != true)
          const _Fact(icon: AppIcons.warning, text: '家人来电可能不会响铃'),
        row('电话功能', 'voiceCapable', '支持', '不支持'),
        row('飞行模式', 'airplaneMode', '已开启', '已关闭'),
        row('当前铃声', 'ringAudible', '有声', '无声'),
        const SizedBox(height: AppSpacing.md),
        const AppSectionTitle('通知与权限'),
        row('勿扰管理权限', 'notificationPolicyAccess', '已允许', '未允许'),
        row('应用通知', 'notificationsEnabled', '已开启', '已关闭'),
        row('精确定时权限', 'canScheduleExactAlarms', '已允许', '未允许'),
        row('通话记录权限', 'callLogAccess', '已允许', '未允许', note: '只查权限，不读取通话记录'),
      ],
    );
  }
}
