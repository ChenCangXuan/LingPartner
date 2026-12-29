import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../../observe/automation/automation_flow_exchange.dart';
import '../local_rpc_types.dart';

/// Independent changes wait on the desktop. Only the head can be handed
/// to the paired phone, which alone applies the revision and arms the alarm.
class DesktopFlowMailbox {
  DesktopFlowMailbox(this.db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS phone_schedule(pair TEXT PRIMARY KEY, snapshot TEXT, updated INTEGER, pending TEXT, last TEXT)',
    );
  }
  final Database db;

  _Changes _changes(String pair) {
    final row = db.select('SELECT pending FROM phone_schedule WHERE pair=?', [
      pair,
    ]).firstOrNull;
    return _Changes(row?['pending'] as String?);
  }

  RpcValues _read(String pair) {
    final row = db.select('SELECT * FROM phone_schedule WHERE pair=?', [
      pair,
    ]).firstOrNull;
    final changes = _Changes(row?['pending'] as String?);
    return {
      'pair': pair,
      if (row != null) ...{
        'snapshot': jsonDecode(row['snapshot'] as String),
        'updated': row['updated'],
        if (changes.queue.isNotEmpty) 'pending': changes.queue.first,
        if (changes.queue.length > 1)
          'following': changes.queue.skip(1).toList(),
        if (changes.conflicts.isNotEmpty) 'conflicts': changes.conflicts,
        if (row['last'] case final String raw) 'last': jsonDecode(raw),
      },
    };
  }

  void _save(String pair, _Changes changes) {
    db.execute('UPDATE phone_schedule SET pending=? WHERE pair=?', [
      changes.encode(),
      pair,
    ]);
  }

  RpcValues window(String? pair, RpcValues params) {
    if (pair == null || pair.isEmpty) return {'error': '请先配对本人的手机。'};
    final view = _read(pair);
    if (params['action'] == 'flowStatus' && params.length == 1) return view;
    final op = params['operation'];
    if (op is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(op) ||
        params['id'] != pair ||
        view['snapshot'] == null) {
      throw LocalRpcError.conflict;
    }
    final changes = _changes(pair);
    if (params['action'] == 'flowCancel' && params.length == 3) {
      final target = changes.queue
          .where((item) => item['operation'] == op)
          .firstOrNull;
      if (target == null) return {...view, 'error': '这次修改已不在等待列表里，请核对手机状态。'};
      if (target['issued'] != false) {
        return {...view, 'error': '修改已发出，请等手机确认后再调整。'};
      }
      changes.queue.remove(target);
      changes.remember(op);
      _save(pair, changes);
      return _read(pair);
    }
    if (params['action'] != 'flowQueue' ||
        params['id'] != pair ||
        params['operation'] is! String ||
        params['text'] is! String ||
        params.length != 4 ||
        view['snapshot'] == null) {
      throw LocalRpcError.conflict;
    }
    final command = jsonDecode(params['text'] as String);
    if (command is! FlowPacket || !AutomationFlowExchange.valid(command)) {
      throw LocalRpcError.invalidParams;
    }
    final packet = {'operation': op, 'command': command, 'issued': false};
    for (final row in [...changes.queue, view['last']]) {
      if (row is FlowPacket && row['operation'] == op) {
        if (jsonEncode(row['command']) != jsonEncode(command)) {
          throw LocalRpcError.conflict;
        }
        return view;
      }
    }
    if (changes.closed.contains(op)) throw LocalRpcError.conflict;
    if (changes.queue.length >= 32 ||
        changes.queue.any((e) => _target(e) == command['id'])) {
      throw LocalRpcError.busy;
    }
    final rows = ((view['snapshot'] as RpcValues)['rows'] as List)
        .cast<RpcValues>();
    final existing = rows
        .map((r) => r['flow'] as RpcValues)
        .where((flow) => flow['flowId'] == command['id'])
        .firstOrNull;
    if ((existing?['revision'] ?? 0) != command['base']) {
      throw LocalRpcError.conflict;
    }
    changes.queue.add(packet);
    if (utf8.encode(changes.encode()).length > 64000) throw LocalRpcError.busy;
    _save(pair, changes);
    return _read(pair);
  }

  RpcValues phone(String pair, RpcValues request) {
    if (pair.isEmpty || request['pair'] != pair) throw LocalRpcError.denied;
    final snapshot = request['snapshot'];
    if (request['action'] != 'flowSync' ||
        snapshot is! RpcValues ||
        snapshot['rows'] is! List ||
        (snapshot['rows'] as List).length > 32 ||
        snapshot['limited'] is! bool ||
        utf8.encode(jsonEncode(snapshot)).length >
            AutomationFlowExchange.maxBytes + 160 ||
        !const {'rows', 'limited', 'alarm'}.containsAll(snapshot.keys) ||
        snapshot['alarm'] != null && snapshot['alarm'] is! bool) {
      throw LocalRpcError.invalidParams;
    }
    final seen = <String>{};
    for (final row in snapshot['rows'] as List) {
      if (row is! RpcValues ||
          !const {
            'flow',
            'active',
            'status',
            'runAt',
            'next',
          }.containsAll(row.keys) ||
          row['active'] is! bool ||
          ['next', 'status', 'runAt'].any(
            (key) =>
                row.containsKey(key) &&
                (row[key] is! String || (row[key] as String).length > 64),
          )) {
        throw LocalRpcError.invalidParams;
      }
      final flow = AutomationFlowExchange.decode(row['flow']);
      if (flow == null || flow.revision == 0 || !seen.add(flow.flowId)) {
        throw LocalRpcError.invalidParams;
      }
    }
    final view = _read(pair);
    final changes = _changes(pair);
    final waiting = changes.queue.firstOrNull;
    final ack = request['received'];
    final matched =
        ack != null &&
        waiting != null &&
        waiting['issued'] == true &&
        waiting['operation'] == ack;
    if (ack != null &&
        !const {
          'applied',
          'wakeUnconfirmed',
          'conflict',
          'failed',
          'rejected',
        }.contains(request['status'])) {
      throw LocalRpcError.invalidParams;
    }
    final previous = matched
        ? {...waiting, 'status': request['status']}
        : view['last'];
    if (ack != null && !matched) {
      // A delayed receipt cannot replace the current phone snapshot.
      return {'pair': pair};
    }
    if (matched) {
      final sent = changes.queue.removeAt(0);
      changes.remember(sent['operation'] as String);
      if ((sent['command'] as RpcValues)['op'] == 'edit') {
        changes.conflicts.removeWhere((p) => _target(p) == _target(sent));
        if (request['status'] == 'conflict') changes.conflicts.add(sent);
      }
    } else if (waiting != null) {
      // Persist before returning. Once a packet may be on the wire it cannot
      // be recalled, even after the app restarts or loses the receipt.
      waiting['issued'] = true;
    }
    db.execute(
      'INSERT OR REPLACE INTO phone_schedule(pair,snapshot,updated,pending,last) VALUES(?,?,?,?,?)',
      [
        pair,
        jsonEncode(snapshot),
        DateTime.now().millisecondsSinceEpoch,
        changes.encode(),
        previous == null ? null : jsonEncode(previous),
      ],
    );
    return {
      'pair': pair,
      if (!matched && waiting != null)
        'pending': {
          'operation': waiting['operation'],
          'command': waiting['command'],
        },
      if (matched && changes.queue.isNotEmpty) 'more': true,
    };
  }
}

Object? _target(RpcValues packet) => (packet['command'] as RpcValues)['id'];

class _Changes {
  final queue = <RpcValues>[];
  final conflicts = <RpcValues>[];
  final closed = <String>[];
  _Changes(String? raw) {
    if (raw == null) return;
    final data = jsonDecode(raw) as RpcValues;
    if (data.containsKey('command')) {
      // Earlier builds did not distinguish an unsent packet from a lost reply.
      queue.add({...data, 'issued': true});
      return;
    }
    queue.addAll((data['queue'] as List).cast<RpcValues>());
    conflicts.addAll((data['conflicts'] as List).cast<RpcValues>());
    closed.addAll((data['closed'] as List).cast<String>());
  }

  void remember(String operation) {
    closed.add(operation);
    if (closed.length > 256) closed.removeAt(0);
  }

  String encode() =>
      jsonEncode({'queue': queue, 'closed': closed, 'conflicts': conflicts});
}
