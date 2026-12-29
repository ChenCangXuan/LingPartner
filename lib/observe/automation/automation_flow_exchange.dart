import 'dart:convert';

import 'automation_flow.dart';
import 'automation_flow_runtime.dart';

bool _sameWire(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

typedef FlowPacket = Map<String, Object?>;

/// A phone reports its own definitions and execution status. Raw notifications,
/// collected text, worker traces and recording paths stay on the phone.
class AutomationFlowExchange {
  AutomationFlowExchange(this.runtime, this.pair);
  final AutomationFlowRuntime runtime;
  final String pair;
  static const maxBytes = 22000;

  static bool supported(AutomationFlow flow) =>
      flow.targetDevice == 'local' &&
      flow.timeZone == 'local' &&
      flow.legacySourceId == null &&
      const {'manual', 'sample'}.contains(flow.origin) &&
      flow.trigger.isClock &&
      flow.name.trim().isNotEmpty &&
      flow.name.length <= 120 &&
      RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(flow.flowId) &&
      flow.steps.length <= 32 &&
      flow.steps.every(
        (s) => const {
          'notify',
          'wait',
          'branch',
          'end',
          'loop',
          'collect',
        }.contains(s.kind),
      ) &&
      flow.validate().isEmpty;

  static AutomationFlow? decode(Object? raw) {
    if (raw is! FlowPacket || raw['revision'] is! int) return null;
    var flow = AutomationFlow.fromJson(raw);
    if (flow == null || !supported(flow)) return null;
    if (raw['revision'] == 0) flow = flow.copyWith(revision: 0);
    return _sameWire(flow.toJson(), raw) ? flow : null;
  }

  FlowPacket snapshot() {
    final rows = <FlowPacket>[];
    var limited = false;
    var bytes = 0;
    for (final flow in runtime.store.listFlows()) {
      if (!supported(flow)) continue;
      final run = runtime.latestRun(flow.flowId);
      final row = <String, Object?>{
        'flow': flow.toJson(),
        'active': runtime.isActive(flow),
        'next': ?runtime.nextAt(flow)?.toIso8601String(),
        'status': ?run?.status,
        'runAt': ?run?.updatedAt,
      };
      bytes += utf8.encode(jsonEncode(row)).length + 1;
      if (bytes > maxBytes || rows.length >= 32) {
        limited = true;
        break;
      }
      rows.add(row);
    }
    return {'rows': rows, 'limited': limited, 'alarm': runtime.alarmConfirmed};
  }

  static bool valid(FlowPacket command) {
    final op = command['op'], id = command['id'], rev = command['base'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        rev is! int ||
        rev < 0 ||
        !const {'edit', 'pause', 'enable'}.contains(op) ||
        !{
          'op',
          'base',
          'id',
          if (op == 'edit') 'flow',
        }.containsAll(command.keys) ||
        utf8.encode(jsonEncode(command)).length > maxBytes) {
      return false;
    }
    if (op != 'edit') return rev > 0;
    final flow = decode(command['flow']);
    return flow != null &&
        flow.flowId == id &&
        flow.revision == rev &&
        (rev != 0 ||
            flow.origin == 'manual' &&
                !flow.enabled &&
                flow.disabledAt == null &&
                !flow.steps.any((s) => s.kind == 'collect'));
  }

  Future<String> apply(FlowPacket command) async {
    if (!valid(command)) return 'rejected';
    final id = command['id'] as String, rev = command['base'] as int;
    final existing = runtime.store.findFlow(id);
    if (existing != null && !supported(existing)) return 'rejected';
    final op = command['op'];
    final edit = op == 'edit' ? decode(command['flow']) : null;
    // A lost reply must never re-run an edit, activate a paused rule or
    // cancel another run. Verify the complete target if the change is visible.
    if (existing != null && existing.revision == rev + 1) {
      final applied = switch (op) {
        'pause' => !runtime.isActive(existing) && existing.disabledAt != null,
        'enable' => runtime.isActive(existing),
        _ =>
          edit != null &&
              _sameWire(
                existing.toJson(),
                edit
                    .copyWith(
                      revision: existing.revision,
                      updatedAt: existing.updatedAt,
                    )
                    .toJson(),
              ),
      };
      return applied ? _outcome(existing) : 'conflict';
    }
    if ((existing?.revision ?? 0) != rev) return 'conflict';
    try {
      if (existing == null) {
        if (edit == null || rev != 0) return 'rejected';
        return _outcome(await runtime.create(edit));
      }
      if (edit != null) {
        if (edit.enabled != existing.enabled ||
            edit.disabledAt != existing.disabledAt ||
            edit.createdAt != existing.createdAt ||
            edit.origin != existing.origin ||
            edit.steps.any((s) => s.kind == 'collect') &&
                !existing.steps.any((s) => s.kind == 'collect')) {
          return 'rejected';
        }
        return _outcome(await runtime.saveEdit(edit));
      }
      return _outcome(
        op == 'enable'
            ? await runtime.enable(id, expectedRevision: rev)
            : await runtime.pause(id, expectedRevision: rev),
      );
    } on Object {
      return runtime.store.findFlow(id)?.revision == rev
          ? 'failed'
          : 'conflict';
    }
  }

  String _outcome(AutomationFlow saved) =>
      runtime.isActive(saved) && runtime.alarmConfirmed != true
      ? 'wakeUnconfirmed'
      : 'applied';

  /// Only the authenticated connection supplies the pair. Desktop never
  /// chooses a local device, timezone, or counter for the phone.
  Future<void> sync(
    Future<FlowPacket> Function(FlowPacket) request,
    Future<bool> Function() current,
  ) async {
    if (pair.isEmpty) return;
    for (var count = 0; count < 32; count++) {
      if (!await current()) return;
      final response = await request({
        'action': 'flowSync',
        'pair': pair,
        'snapshot': snapshot(),
      });
      final pending = response['pending'];
      if (response['pair'] != pair ||
          pending is! FlowPacket ||
          pending['operation'] is! String ||
          pending['command'] is! FlowPacket ||
          !await current()) {
        return;
      }
      final status = await apply(pending['command'] as FlowPacket);
      if (!await current()) return;
      final ack = await request({
        'action': 'flowSync',
        'pair': pair,
        'snapshot': snapshot(),
        'received': pending['operation'],
        'status': status,
      });
      if (ack['pair'] != pair || ack['more'] != true) return;
    }
  }
}
