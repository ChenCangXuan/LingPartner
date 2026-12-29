part of 'night_sleep.dart';

enum _Pending { start, end, plan }

/// 放在已有导航栈。原消息与看板订阅同一个上层状态，不在此复制安睡结果。
class NightSleepPage extends StatefulWidget {
  const NightSleepPage({super.key, required this.state, required this.actions});

  /// 一个页面绑定一部手机的一次安排。锁屏、撤权、编辑或设备回报时发布新快照。
  final ValueListenable<NightSleepView> state;
  final NightSleepActions actions;

  @override
  State<NightSleepPage> createState() => _NightSleepPageState();
}

class _NightSleepPageState extends State<NightSleepPage> {
  bool _busy = false;
  NightSleepView? _feedbackFor;
  String? _feedback;
  _Pending? _pending;
  final Map<String, String> _snoozed = {};

  NightSleepActions get actions => widget.actions;

  bool _current(NightSleepView view) =>
      mounted && identical(widget.state.value, view) && !_busy;

  // 设备状态变化后，旧弹窗只可关闭。动作发出后等上层重新发布，绝不本地推断完成。
  Future<void> _send(
    NightSleepView view,
    NightAction? action, {
    _Pending? pending,
    String? snoozeId,
    bool expectUpdate = true,
  }) async {
    if (!_current(view) ||
        action == null ||
        (view.unlocked && view.inProgress)) {
      return;
    }
    if (snoozeId != null) {
      if (_snoozed[snoozeId] == view.revision) return;
      _snoozed[snoozeId] = view.revision;
    }
    setState(() {
      _busy = true;
      _feedback = null;
      _pending = pending ?? (_feedbackFor == view ? _pending : null);
      _feedbackFor = view;
    });
    String? message;
    try {
      await action(view);
      if (expectUpdate) message = '还没收到手机的核实结果，请重新检查。';
    } catch (_) {
      message = '操作结果未确认，请检查手机状态后再试。';
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = message;
        });
      }
    }
  }

  Future<void> _enable(NightSleepView view) async {
    if (!view.ready || !_current(view)) return;
    final agreed = await _ask(
      context,
      widget.state,
      view,
      title: '确认今晚的安排',
      confirm: '确认开启',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final number in view.selected)
            _Fact(
              icon: AppIcons.userCheck,
              text: '${number.name} · ${number.hint}',
            ),
          const _Fact(
            icon: AppIcons.readAloudOff,
            text: '向系统请求静音其他来电，保留接听和通话记录。部分隐藏号码或振动仍由系统控制。',
          ),
          _Fact(
            icon: AppIcons.bell,
            text: view.plan.remindMissed ? '仅家人未接再提醒一次，不自动拨号。' : '今晚不追加未接提醒。',
          ),
          if (view.finding(NightCheck.ringing).detail case final String detail)
            _Fact(icon: AppIcons.readAloud, text: detail),
          _Fact(
            icon: AppIcons.clock,
            text: '${_clock(view.plan.restoreTime!)} 恢复本次改动，保留你后来的手动调整。',
          ),
        ],
      ),
    );
    if (agreed && _current(view)) {
      await _send(view, actions.onEnable, pending: _Pending.start);
    }
  }

  Future<void> _end(NightSleepView view) async {
    final agreed = await AppConfirmDialog.show(
      context,
      title: '提前结束安睡？',
      content: '现在结束本次安排，只恢复仍由它控制的设置。保留你的手动调整和其他规则。',
      confirmLabel: '确认结束',
    );
    if (agreed == true && _current(view)) {
      await _send(view, actions.onEnd, pending: _Pending.end);
    }
  }

  Future<void> _consent(NightSleepView view, String detail) async {
    final agreed = await _ask(
      context,
      widget.state,
      view,
      title: '今晚临时打开铃声？',
      confirm: '同意并重查',
      body: Text('$detail\n\n其他通知也可能发声。现在只重新检查，等你确认开启后才调整声音。'),
    );
    if (agreed && _current(view)) {
      await _send(view, actions.onConsentAndCheck, pending: _Pending.plan);
    }
  }

  Future<void> _edit(NightSleepView view, _Edit field) async {
    if (!_current(view) || !view.unlocked || view.phase != NightPhase.draft) {
      return;
    }
    final draft = await _editPlan(context, widget.state, view, field);
    if (draft == null || !_current(view)) return;
    final save = actions.onSaveAndCheck;
    if (save != null) {
      await _send(
        view,
        (current) => save(current, draft),
        pending: _Pending.plan,
      );
    }
  }

  Widget _button(String label, VoidCallback? press, {bool secondary = false}) =>
      AppButton(
        label: label,
        width: AppButtonWidth.fill,
        variant: secondary
            ? AppButtonVariant.neutral
            : AppButtonVariant.primary,
        onPressed: _busy ? null : press,
      );

  Widget _primary(NightSleepView view) {
    Widget run(String label, NightAction? action, {bool expectUpdate = true}) =>
        _button(
          label,
          action == null
              ? null
              : () => _send(view, action, expectUpdate: expectUpdate),
        );
    if (_busy) return _button('正在等手机回应', null);
    if (!view.unlocked) return run('解锁后查看', actions.onUnlock);
    if (_feedbackFor == view && _pending != null) {
      return run(
        '核对手机状态',
        view.phase == NightPhase.active
            ? actions.onVerifyRecovery ?? actions.onCheck
            : actions.onCheck,
      );
    }
    switch (view.phase) {
      case NightPhase.checking:
        return _button('正在检查', null);
      case NightPhase.starting:
        return _button('正在确认开启', null);
      case NightPhase.startUnconfirmed:
        return run('核对是否已开启', actions.onCheck);
      case NightPhase.restoring:
        return _button('正在核对恢复结果', null);
      case NightPhase.recoveryNeeded:
        return run('重新核对恢复情况', actions.onVerifyRecovery);
      case NightPhase.restored:
        return _button(
          '返回',
          () => Navigator.of(context).maybePop(),
          secondary: true,
        );
      case NightPhase.active:
        return _button(
          '提前结束安睡',
          actions.onEnd == null ? null : () => _end(view),
          secondary: true,
        );
      case NightPhase.draft:
        if (view.ready) {
          return actions.onEnable == null
              ? _button('当前无法开启', null)
              : _button(
                  '开启到 ${_clock(view.plan.restoreTime!)}',
                  () => _enable(view),
                );
        }
        final problem = view.firstProblem;
        if (problem == NightCheck.family &&
            view.selectable.isNotEmpty &&
            (view.familyProblem != null || actions.fixes[problem] == null) &&
            actions.onSaveAndCheck != null) {
          return _button('核对家人名单', () => _edit(view, _Edit.family));
        }
        if (problem == NightCheck.timer &&
            !view.validTime &&
            actions.onSaveAndCheck != null) {
          return _button('选择恢复时间', () => _edit(view, _Edit.time));
        }
        if (problem == NightCheck.ringing &&
            view.finding(NightCheck.ringing).verdict ==
                NightVerdict.needsConsent) {
          final detail = view.finding(NightCheck.ringing).detail;
          if (detail != null &&
              detail.trim().isNotEmpty &&
              actions.onConsentAndCheck != null) {
            return _button('确认响铃方式', () => _consent(view, detail));
          }
        }
        if (problem != null && actions.fixes[problem] != null) {
          return run(problem.fix, actions.fixes[problem], expectUpdate: false);
        }
        if ((problem == NightCheck.missedCalls ||
                problem == NightCheck.notifications) &&
            actions.onSaveAndCheck != null &&
            actions.onCheck == null) {
          return _button(
            '调整未接提醒',
            () => _edit(view, _Edit.reminder),
            secondary: true,
          );
        }
        return run(
          actions.onCheck == null ? '暂时无法检查' : '重新检查',
          actions.onCheck,
        );
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<NightSleepView>(
    valueListenable: widget.state,
    builder: (context, view, _) {
      final pending = _feedbackFor == view && view.unlocked ? _pending : null;
      final editable =
          view.phase == NightPhase.draft &&
          pending == null &&
          actions.onSaveAndCheck != null &&
          !_busy;
      final error = _feedbackFor == view ? _feedback : null;
      final canRefresh =
          !_busy &&
          pending == null &&
          actions.onCheck != null &&
          (view.ready ||
              view.phase == NightPhase.active ||
              (view.phase == NightPhase.draft &&
                  actions.fixes[view.firstProblem] != null));
      return PrimaryPageScaffold(
        title: '今晚安睡',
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
                      PartnerCardSurface(
                        child: _NightHeader(view: view, pending: pending),
                      ),
                      if (view.unlocked) ...[
                        if (view.notice case final String note)
                          _Fact(icon: AppIcons.info, text: note),
                        if (view.showRecords)
                          _MissedSection(
                            view: view,
                            state: widget.state,
                            busy: _busy || view.inProgress || pending != null,
                            actions: actions,
                            snoozed: _snoozed,
                            send: _send,
                          ),
                        if (pending == null &&
                            (!view.showRecords ||
                                view.phase == NightPhase.active)) ...[
                          const SizedBox(height: AppSpacing.lg),
                          _PlanRows(
                            view: view,
                            edit: editable
                                ? (field) => _edit(view, field)
                                : null,
                          ),
                          const SizedBox(height: AppSpacing.lg),
                          _Checks(
                            view: view,
                            onCheck: canRefresh
                                ? () => _send(view, actions.onCheck)
                                : null,
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (error != null && view.unlocked)
              Semantics(
                liveRegion: true,
                child: Text(
                  error,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: context.tokenColors.statusError,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
              child: _primary(view),
            ),
          ],
        ),
      );
    },
  );
}

class _Checks extends StatefulWidget {
  const _Checks({required this.view, required this.onCheck});
  final NightSleepView view;
  final VoidCallback? onCheck;

  @override
  State<_Checks> createState() => _ChecksState();
}

class _ChecksState extends State<_Checks> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    final colors = context.tokenColors;
    final shown = view.requiredChecks.where(
      (check) =>
          _expanded || view.finding(check).verdict != NightVerdict.passed,
    );
    final count = view.requiredChecks.length;
    final passed = view.requiredChecks
        .where((c) => view.finding(c).verdict == NightVerdict.passed)
        .length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle(
          '手机检查 · $passed / $count 通过',
          trailing: AppButton(
            label: _expanded ? '收起' : '查看全部',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: () => setState(() => _expanded = !_expanded),
          ),
        ),
        for (final check in shown)
          Builder(
            builder: (context) {
              final result = view.finding(check);
              final ok = result.verdict == NightVerdict.passed;
              final pending = result.verdict == NightVerdict.unknown;
              return AppSheetRow(
                leading: Icon(
                  ok
                      ? AppIcons.checkCircle
                      : pending
                      ? AppIcons.clock
                      : AppIcons.warning,
                  color: ok
                      ? colors.statusSuccess
                      : pending
                      ? colors.textSecondary
                      : colors.statusError,
                  size: AppIconSize.md,
                ),
                title: Text(
                  pending
                      ? '待核实 · ${check.nameForUser}'
                      : ok
                      ? check.nameForUser
                      : check.warning,
                ),
                subtitle: result.detail == null ? null : Text(result.detail!),
              );
            },
          ),
        if (widget.onCheck != null)
          AppButton(
            label: '重新核对手机状态',
            width: AppButtonWidth.fill,
            size: AppButtonSize.small,
            variant: AppButtonVariant.text,
            onPressed: widget.onCheck,
          ),
      ],
    );
  }
}
