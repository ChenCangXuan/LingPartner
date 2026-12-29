part of 'night_sleep.dart';

extension _CheckText on NightCheck {
  String get nameForUser => switch (this) {
    NightCheck.calls => '电话能正常打进来',
    NightCheck.family => '家人和号码已核对',
    NightCheck.ringing => '家人来电可按原设置响铃',
    NightCheck.exceptions => '其他联系人和重复来电均请求静音',
    NightCheck.vibration => '由系统处理静音与振动',
    NightCheck.missedCalls => '能识别家人的未接来电',
    NightCheck.notifications => '已允许发送未接提醒',
    NightCheck.timer => '能按时恢复',
    NightCheck.offline => '手机可以独立执行',
  };

  String get warning => switch (this) {
    NightCheck.calls => '现在可能接不到电话',
    NightCheck.family => '家人名单还要核对',
    NightCheck.ringing => '家人来电可能不会响铃',
    NightCheck.exceptions => '其他来电也可能响铃',
    NightCheck.vibration => '这台手机仍可能振动',
    NightCheck.missedCalls => '无法可靠识别家人未接来电',
    NightCheck.notifications => '未接提醒可能被勿扰拦住',
    NightCheck.timer => '还不能确认按时恢复',
    NightCheck.offline => '还不能确认手机能独立执行',
  };

  String get fix => switch (this) {
    NightCheck.calls => '检查来电通路',
    NightCheck.family => '检查联系人',
    NightCheck.ringing => '检查铃声',
    NightCheck.exceptions => '核对放行规则',
    NightCheck.vibration => '检查振动设置',
    NightCheck.missedCalls => '检查未接权限',
    NightCheck.notifications => '检查提醒权限',
    NightCheck.timer => '检查定时权限',
    NightCheck.offline => '检查手机权限',
  };
}

typedef _Headline = ({
  String title,
  String subtitle,
  IconData icon,
  bool alert,
});

_Headline _headline(NightSleepView view, _Pending? pending) {
  _Headline message(
    String title,
    String subtitle, {
    bool alert = false,
    IconData? icon,
  }) => (
    title: title,
    subtitle: subtitle,
    alert: alert,
    icon: icon ?? (alert ? AppIcons.warning : AppIcons.moon),
  );

  if (!view.unlocked) {
    return message('解锁后查看安睡详情', '名单和未接记录只在手机解锁后显示。', icon: AppIcons.lock);
  }
  if (pending != null) {
    return switch (pending) {
      _Pending.start => message(
        '还没确认是否开启',
        '等手机核对后再决定下一步。',
        icon: AppIcons.clock,
      ),
      _Pending.end => message('还没确认恢复', '正在等待手机核对本次设置。', icon: AppIcons.clock),
      _Pending.plan => message(
        '安排变更待核实',
        '收到新的检查结果后才能开启。',
        icon: AppIcons.clock,
      ),
    };
  }
  final problem = view.firstProblem;
  final active = view.phase == NightPhase.active;
  final note = view.restoreNote;
  switch (view.phase) {
    case NightPhase.checking:
      return message('正在检查来电和恢复条件', '尚未开启', icon: AppIcons.clock);
    case NightPhase.starting:
      return message('正在等待手机确认开启', '还不能确认家人来电会响铃。', icon: AppIcons.clock);
    case NightPhase.startUnconfirmed:
      return message('还没确认是否开启', '请先核对手机状态，避免重复开启。', alert: true);
    case NightPhase.restoring:
      return message('正在核对恢复结果', '只恢复本次仍在控制的设置。', icon: AppIcons.clock);
    case NightPhase.recoveryNeeded:
      return message('还没确认恢复', note ?? '请检查仍受影响的设置，保留手动调整。', alert: true);
    case NightPhase.restored:
      return message('安睡已结束', note ?? '手机已确认恢复结果。', icon: AppIcons.sunrise);
    case NightPhase.draft:
    case NightPhase.active:
      if (!active &&
          problem == NightCheck.family &&
          view.plan.numberIds.isEmpty) {
        return message(
          '选择允许响铃的家人',
          view.choices.isEmpty ? '先允许访问联系人，再按号码选择。' : '只放行勾选的号码，名单保存在这台手机。',
        );
      }
      if (problem != null || view.revision.trim().isEmpty) {
        var title = '还不能确认家人来电会响铃';
        if (problem != null) {
          final finding = view.finding(problem);
          if (problem == NightCheck.timer && !view.validTime) {
            title = '请先选好恢复时间';
          } else if (finding.verdict != NightVerdict.unknown ||
              !const {
                NightCheck.calls,
                NightCheck.family,
                NightCheck.ringing,
              }.contains(problem)) {
            title = problem.warning;
          }
        }
        final reason = problem == null ? null : view.finding(problem).detail;
        final status = active ? '安睡中，需重新检查' : '尚未开启，以下是计划';
        return message(
          title,
          [
            status,
            if (reason != null && reason.trim().isNotEmpty) reason,
            if (!active &&
                (problem == NightCheck.missedCalls ||
                    problem == NightCheck.notifications))
              '可先检查权限，或选择今晚不追加提醒。',
          ].join('\n'),
          alert: true,
        );
      }
      return active
          ? message(
              '安睡中，允许家人来电响铃',
              '手机正在执行 · ${_clock(view.plan.restoreTime!)} 结束',
            )
          : message('开启后允许家人来电响铃', '手机检查通过 · 尚未开启');
  }
}

class _NightHeader extends StatelessWidget {
  const _NightHeader({required this.view, this.summary = false, this.pending});
  final NightSleepView view;
  final bool summary;
  final _Pending? pending;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final headline = _headline(view, pending);
    final warning = headline.alert;
    final ink = warning ? colors.statusError : colors.primaryText;
    final done = view.phase == NightPhase.restored;
    return Semantics(
      liveRegion: true,
      child: ColoredBox(
        color: warning ? colors.statusWarningTint : colors.primaryTint1,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final illustrate =
                view.unlocked &&
                pending == null &&
                !warning &&
                !view.inProgress &&
                bounds.maxWidth >= PartnerTypography.h3 * 16;
            return Stack(
              children: [
                if (illustrate)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: ExcludeSemantics(
                      child: CustomPaint(
                        size: const Size(
                          AppSpacing.space16 + AppSpacing.lg,
                          AppSpacing.space16,
                        ),
                        painter: _Sky(colors.primary, done),
                      ),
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
                      PartnerCardLabel(
                        icon: headline.icon,
                        color: ink,
                        child: Text(
                          summary ? '今晚安睡' : _caption(view),
                          style: PartnerTypography.cardTitle(
                            colors,
                            size: PartnerTypography.bodySmall,
                            color: ink,
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Text(
                        headline.title,
                        style: PartnerTypography.cardTitle(
                          colors,
                          size: summary
                              ? PartnerTypography.titleLarge
                              : PartnerTypography.h3,
                          color: warning ? ink : colors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        headline.subtitle,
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

  String _caption(NightSleepView view) {
    if (!view.unlocked) return '隐私保护';
    if (pending == _Pending.end) return '恢复情况';
    if (pending == _Pending.start) return '开启情况';
    return switch (view.phase) {
      NightPhase.restoring ||
      NightPhase.recoveryNeeded ||
      NightPhase.restored => '恢复情况',
      NightPhase.active => '本次安排',
      NightPhase.starting || NightPhase.startUnconfirmed => '开启情况',
      _ => '睡前检查',
    };
  }
}

/// 月亮和晨光只占标题右侧余白。需要处理风险时整块宽度留给文字。
class _Sky extends CustomPainter {
  const _Sky(this.ink, this.day);
  final Color ink;
  final bool day;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final paint = Paint()..color = ink.withValues(alpha: .8);
    final disc = Path()
      ..addOval(
        Rect.fromCircle(center: Offset(.46 * w, .31 * h), radius: h * .2),
      );
    canvas.drawPath(
      day
          ? disc
          : Path.combine(
              PathOperation.difference,
              disc,
              Path()..addOval(
                Rect.fromCircle(
                  center: Offset(.53 * w, .23 * h),
                  radius: h * .18,
                ),
              ),
            ),
      paint,
    );
    for (final (x, y) in const [(.18, .41), (.78, .21), (.65, .52)]) {
      canvas.drawCircle(Offset(x * w, y * h), AppSpacing.quarter, paint);
    }
    for (final (start, alpha) in const [(0.0, .11), (.26, .18), (.59, .33)]) {
      canvas.drawPath(
        Path()
          ..moveTo(start * w, h)
          ..cubicTo(
            (start + .2) * w,
            .58 * h,
            .72 * w,
            (.8 + start * .4) * h,
            w,
            (.46 + start * .65) * h,
          )
          ..lineTo(w, h)
          ..close(),
        paint..color = ink.withValues(alpha: alpha),
      );
    }
  }

  @override
  bool shouldRepaint(_Sky oldDelegate) =>
      oldDelegate.day != day || oldDelegate.ink != ink;
}
