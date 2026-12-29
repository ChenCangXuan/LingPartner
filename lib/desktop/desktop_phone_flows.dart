import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../ui/partner/automation/phone_schedule_draft_dialog.dart';
import 'companion/desktop_model.dart';
import 'windows_launch.dart' show desktopChannel;

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../observe/automation/automation_flow.dart';
import '../observe/automation/automation_flow_exchange.dart';
import '../ui/partner/automation/automation_flow_editor.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/partner_surface.dart';
import '../widgets/common/primary_page_scaffold.dart';

class DesktopPhoneFlows extends StatefulWidget {
  const DesktopPhoneFlows({super.key, required this.call});
  final Future<FlowPacket> Function(FlowPacket) call;
  @override
  State<DesktopPhoneFlows> createState() => _PhoneFlowsState();
}

class _PhoneFlowsState extends State<DesktopPhoneFlows> {
  FlowPacket _view = {};
  String? _error;
  bool _busy = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh([FlowPacket? update]) async {
    if (_busy) return;
    _poll?.cancel();
    setState(() => _busy = true);
    try {
      final view = await widget.call(update ?? {'action': 'flowStatus'});
      if (!mounted) return;
      _view = view;
      _error = view['error'] as String?;
    } on Object {
      if (mounted) {
        _error = '未能确认手机安排，请刷新后核对。';
        _view = {};
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _poll = Timer(const Duration(seconds: 6), () => unawaited(_refresh()));
      }
    }
  }

  Iterable<FlowPacket> get _waiting sync* {
    if (_view['pending'] case final FlowPacket item) yield item;
    yield* (_view['following'] as List? ?? const []).cast<FlowPacket>();
  }

  FlowPacket? _waitingFor(String id) => _waiting
      .where((item) => (item['command'] as FlowPacket)['id'] == id)
      .firstOrNull;

  Widget _withdraw(String pair, FlowPacket item) {
    if (item['issued'] != false) return const Text('等待确认');
    return AppButton(
      label: '撤回',
      size: AppButtonSize.small,
      variant: AppButtonVariant.neutralText,
      onPressed: _busy
          ? null
          : () => _refresh({
              'action': 'flowCancel',
              'id': pair,
              'operation': item['operation'],
            }),
    );
  }

  Future<void> _queue(String pair, String op, AutomationFlow flow) async {
    if (!mounted) return;
    if (_view['pair'] != pair || _busy || _waitingFor(flow.flowId) != null) {
      setState(() => _error = '配对或安排已变化，请刷新后重新核对。');
      return;
    }
    final command = <String, Object?>{
      'id': flow.flowId,
      'base': flow.revision,
      'op': op,
      if (op == 'edit') 'flow': flow.toJson(),
    };
    if (!AutomationFlowExchange.valid(command)) {
      setState(() => _error = '请在手机上核对这份安排的步骤和权限。');
      return;
    }
    await _refresh({
      'action': 'flowQueue',
      'id': pair,
      'operation': const Uuid().v4(),
      'text': jsonEncode(command),
    });
  }

  Future<void> _draft(String pair) async {
    final draft = await askForSchedule(
      context,
      client: () => DesktopModelAccess.forChannel(desktopChannel).client(),
    );
    if (mounted && draft != null && _view['pair'] == pair) {
      await _edit(pair, draft);
    }
  }

  Future<void> _edit(String pair, AutomationFlow original) async {
    final draft = await showAutomationFlowEditor(context, flow: original);
    if (draft != null && mounted) await _queue(pair, 'edit', draft);
  }

  Widget _conflictRow(
    String pair,
    AutomationFlow draft,
    AutomationFlow? latest,
    bool allowed,
  ) => PartnerActionRow(
    title: '核对未生效的草稿',
    subtitle: latest == null ? draft.name : '${draft.name} · 沿用手机当前的启停状态',
    icon: AppIcons.noteDoc,
    onTap: allowed && latest != null && _waitingFor(draft.flowId) == null
        ? () => _edit(
            pair,
            latest.copyWith(
              name: draft.name,
              trigger: draft.trigger,
              steps: draft.steps,
              startStepId: draft.startStepId,
              conditions: draft.conditions,
              variables: draft.variables,
              maxLoops: draft.maxLoops,
              totalTimeoutSeconds: draft.totalTimeoutSeconds,
              resumeOnReboot: draft.resumeOnReboot,
            ),
          )
        : null,
  );

  String _when(AutomationFlow f) {
    final minutes = f.trigger.minuteOfDay!;
    final days = f.trigger.weekdays.toSet().toList()..sort();
    final label = switch (days.join()) {
      '1234567' => '每天',
      '12345' => '工作日',
      '67' => '周末',
      _ => '周${days.map((day) => '一二三四五六日'[day - 1]).join('、')}',
    };
    return '$label ${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';
  }

  String _stamp(Object? raw) {
    final value = raw is int
        ? DateTime.fromMillisecondsSinceEpoch(raw)
        : raw is String
        ? DateTime.tryParse(raw)?.toLocal()
        : null;
    if (value == null) return '';
    return '${value.month} 月 ${value.day} 日 ${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final state = _view['snapshot'] as FlowPacket?;
    final String pair = _view['pair'] as String? ?? '';
    final pending = _view['pending'] as FlowPacket?;
    final last = _view['last'] as FlowPacket?;
    final allowed = !_busy && state != null;
    final conflict = last?['status'] == 'conflict';
    final rows = (state?['rows'] as List? ?? const []).cast<FlowPacket>();
    Map<String, AutomationFlow> byId(Iterable<Object?> items) {
      final result = <String, AutomationFlow>{};
      for (final item
          in items
              .map(AutomationFlowExchange.decode)
              .whereType<AutomationFlow>()) {
        result[item.flowId] = item;
      }
      return result;
    }

    final live = byId(rows.map((row) => row['flow']));
    final drafts = byId(
      [
        ...(_view['conflicts'] as List? ?? const []).cast<FlowPacket>(),
        if (conflict && last != null) last,
      ].map((failure) => (failure['command'] as FlowPacket?)?['flow']),
    );
    final message =
        _error ??
        (pending != null
            ? '待送达。请在手机上打开灵伙伴，收到前仍按原安排执行。'
            : state == null
            ? '在已配对的手机上打开灵伙伴，等待手机同步安排。'
            : conflict
            ? '手机上已有修改，已保留手机的版本。'
            : last?['status'] == 'failed' || last?['status'] == 'rejected'
            ? '手机未接受这次修改，请到手机核对。'
            : state['alarm'] == false
            ? '手机尚未确认定时唤醒，请在手机上核对闹钟权限。'
            : '手机上次同步 · ${_stamp(_view['updated'])}');
    final colors = context.tokenColors;
    return PrimaryPageScaffold(
      title: '手机安排',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      menuItems: [
        if (allowed)
          AppOverflowMenuItem(
            label: '起草手机提醒',
            icon: AppIcons.clock,
            onTap: () => _draft(pair),
          ),
        AppOverflowMenuItem(
          label: '刷新',
          icon: AppIcons.refresh,
          onTap: () => _refresh(),
        ),
      ],
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 660),
          child: ListView(
            children: [
              if (state == null)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xl),
                  child: Text(
                    message,
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: colors.textSecondary),
                  ),
                ),
              if (state != null)
                PartnerSection(
                  title: message,
                  trailing: AppButton(
                    label: '新建',
                    icon: AppIcons.add,
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: allowed
                        ? () => _edit(pair, newNotificationSequence())
                        : null,
                  ),
                  child: Column(
                    children: [
                      for (final item in _waiting)
                        if (!live.containsKey(
                          (item['command'] as FlowPacket)['id'],
                        ))
                          PartnerActionRow(
                            title:
                                AutomationFlowExchange.decode(
                                  (item['command'] as FlowPacket)['flow'],
                                )?.name ??
                                '手机安排',
                            icon: AppIcons.clock,
                            subtitle: '待送达',
                            trailing: _withdraw(pair, item),
                            onTap: null,
                          ),
                      if (rows.isEmpty && pending == null)
                        const Padding(
                          padding: EdgeInsets.all(AppSpacing.md),
                          child: Text('可以先建一条提醒，保存后在手机上启用。'),
                        ),
                      for (final row in rows)
                        if (AutomationFlowExchange.decode(row['flow'])
                            case final flow?)
                          PartnerActionRow(
                            title: flow.name,
                            icon: AppIcons.clock,
                            subtitle: [
                              _when(flow),
                              if (row['active'] != true) '已暂停',
                              if (row['active'] == true &&
                                  row['next'] != null &&
                                  row['status'] == null)
                                '下次 ${_stamp(row['next'])}',
                              if (row['status'] case final String status)
                                '上次${AutomationFlowRunStatuses.labelFor(status)}',
                              if (_waitingFor(flow.flowId) case final change?)
                                switch ((change['command']
                                    as FlowPacket)['op']) {
                                  'enable' => '等待开启',
                                  'pause' => '等待暂停',
                                  _ => '修改待送达',
                                },
                            ].join('  ·  '),
                            onTap: allowed && _waitingFor(flow.flowId) == null
                                ? () => _edit(pair, flow)
                                : null,
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_waitingFor(flow.flowId) case final change?)
                                  _withdraw(pair, change),
                                Switch.adaptive(
                                  value: row['active'] == true,
                                  onChanged:
                                      allowed &&
                                          _waitingFor(flow.flowId) == null
                                      ? (on) => _queue(
                                          pair,
                                          on ? 'enable' : 'pause',
                                          flow,
                                        )
                                      : null,
                                ),
                              ],
                            ),
                          ),
                      if (state['limited'] == true) const Text('还有安排，请在手机上查看。'),
                    ],
                  ),
                ),
              for (final draft in drafts.values)
                _conflictRow(pair, draft, live[draft.flowId], allowed),
              const SizedBox(height: AppSpacing.lg),
              Text(
                '按手机当地时间执行，电脑关机也能提醒。',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: colors.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
