import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../bootstrap/edition_ports.dart';

import '../logging/app_logger.dart';
import '../logging/log_window.dart';
import 'diagnostic_event.dart';

/// Read the app's existing files on demand. Never send a log line, marker
/// note, path, arbitrary error or a cached preview of user text.
class LogProjection {
  LogProjection(this.logger);
  final AppLogger logger;
  int omitted = 0;
  int metadataOnly = 0;

  Future<void> load(
    DateTime since,
    DateTime until,
    void Function(DiagnosticEvent) emit,
  ) async {
    omitted = 0;
    metadataOnly = 0;
    sharedUnverified = false;
    await logger.flush();
    for (final crumb in logger.recentBreadcrumbs(limit: 40)) {
      final at = LogWindow.timestampOf(crumb);
      if (at == null || at.isBefore(since) || at.isAfter(until)) continue;
      final category = crumb.split(' ').elementAtOrNull(1)?.split(':').first;
      final area = switch (category) {
        'nav' || 'route' => DiagnosticArea.nav,
        'boot' => DiagnosticArea.app,
        'lifecycle' || 'ui' => DiagnosticArea.ui,
        'router' => DiagnosticArea.router,
        'worker' => DiagnosticArea.worker,
        'model' => DiagnosticArea.model,
        _ => null,
      };
      if (area != null) {
        emit(
          DiagnosticEvent.at(
            at,
            area,
            DiagnosticState.info,
            source: DiagnosticSource.phone,
            code: DiagnosticCode.trace,
          ),
        );
      }
    }
    final current = logger.logDirPath;
    if (current == null) omitted++;
    final roots = <String>{?current};
    final old = logger.previousLogDir;
    if (old != null) roots.add(old);
    // Personal builds may have switched log locations since the first
    // event in the selected window. Never look up an owner's files on community.
    if (Platform.isAndroid && EditionPorts.personal) {
      if (logger.storage.isPublic) {
        try {
          final local = Directory(
            p.join((await getApplicationSupportDirectory()).path, 'logs'),
          );
          if (await local.exists()) roots.add(local.path);
        } on Object {
          omitted++;
        }
      } else if (old == null) {
        // No evidence that shared storage is readable after a cold start.
        sharedUnverified = true;
      }
    }
    for (final path in roots) {
      try {
        final dir = Directory(path);
        if (!await dir.exists() || await FileSystemEntity.isLink(path)) {
          omitted++;
          continue;
        }
        await _readDirectory(dir, since, until, emit);
      } on Object {
        omitted++;
      }
    }
  }

  bool sharedUnverified = false;

  Future<void> _readDirectory(
    Directory dir,
    DateTime since,
    DateTime until,
    void Function(DiagnosticEvent) emit,
  ) async {
    for (final channel in ['app', ...AuditLogChannel.all]) {
      for (final file in await LogWindow.shards(dir, channel)) {
        try {
          if ((await file.lastModified()).isBefore(since) && channel == 'app') {
            continue;
          }
          await for (final row in LogWindow.lines(
            file,
            since,
            until: until,
            onMalformed: () {
              omitted++;
            },
          )) {
            if (row.text.isEmpty ||
                row.text.contains(' | header | version=') &&
                    row.text.split(' | ').elementAtOrNull(1) == 'header') {
              continue;
            }
            final at = row.at;
            if (at == null || row.text.length > 65536) {
              omitted++;
              continue;
            }
            final item = project(channel, at, row.text);
            if (item == null) {
              omitted++;
              continue;
            }
            if (item.code == DiagnosticCode.logRecord) metadataOnly++;
            emit(item);
          }
        } on Object {
          omitted++;
        }
      }
    }
    await for (final file in dir.list(followLinks: false)) {
      if (file is! File) continue;
      final name = p.basename(file.path);
      try {
        if (RegExp(r'^mark-\d{8}-\d{6}(?:-\d+)?\.json$').hasMatch(name)) {
          if (await file.length() > 65536) {
            omitted++;
            continue;
          }
          final map = jsonDecode(await file.readAsString());
          final at = map is Map && map['at'] is String
              ? DateTime.tryParse(map['at'])
              : null;
          if (at == null) {
            omitted++;
            continue;
          }
          if (!at.isBefore(since) && !at.isAfter(until)) {
            emit(
              DiagnosticEvent.at(
                at,
                DiagnosticArea.marker,
                DiagnosticState.marked,
                code: DiagnosticCode.manualMark,
                source: DiagnosticSource.phone,
              ),
            );
          }
        } else if (AppLogger.isDiagnosticLogName(name)) {
          final time = await file.lastModified();
          if (time.isBefore(since) || time.isAfter(until)) continue;
          final exit = name.endsWith('-exit.log');
          final stall = name.endsWith('-anr.log');
          emit(
            DiagnosticEvent.at(
              time,
              stall ? DiagnosticArea.performance : DiagnosticArea.app,
              exit
                  ? DiagnosticState.info
                  : stall
                  ? DiagnosticState.timeout
                  : name.endsWith('-crash.log')
                  ? DiagnosticState.crash
                  : DiagnosticState.warn,
              code: exit
                  ? DiagnosticCode.processExit
                  : stall
                  ? DiagnosticCode.stall
                  : DiagnosticCode.native,
              source: DiagnosticSource.phone,
            ),
          );
        }
      } on Object {
        omitted++;
      }
    }
  }

  static int? _number(String? value) {
    final n = int.tryParse(value ?? '');
    return n != null && n >= 0 && n <= 1000000 ? n : null;
  }

  static DiagnosticEvent? project(String channel, DateTime at, String line) {
    final parts = line.split(' | ');
    if (parts.length < 3) return null;
    if (channel == 'app') return _app(at, parts);
    final fields = <String, String>{};
    for (final item in parts.skip(2)) {
      final eq = item.indexOf('=');
      if (eq <= 0 || fields.containsKey(item.substring(0, eq))) return null;
      fields[item.substring(0, eq)] = item.substring(eq + 1);
    }
    if (channel == AuditLogChannel.reminders && parts[1] == 'reminder.decide') {
      final detail = fields['detail'];
      final (state, code) = switch (fields['reason']) {
        'scheduled' => switch (detail) {
          'result=ok' => (DiagnosticState.ok, DiagnosticCode.scheduled),
          'result=exact-alarm-denied' => (
            DiagnosticState.denied,
            DiagnosticCode.exactDenied,
          ),
          String d when d.startsWith('result=') => (
            DiagnosticState.fail,
            DiagnosticCode.rejected,
          ),
          _ => (DiagnosticState.unresolved, DiagnosticCode.attempted),
        },
        'skipped-quiet' => switch (detail) {
          'skip-off' => (DiagnosticState.skipped, DiagnosticCode.reminderOff),
          'skip-no-time' => (DiagnosticState.skipped, DiagnosticCode.noTime),
          'invalid-override' => (
            DiagnosticState.denied,
            DiagnosticCode.badOverride,
          ),
          'trigger-at-null' => (
            DiagnosticState.skipped,
            DiagnosticCode.noTrigger,
          ),
          _ => (DiagnosticState.skipped, DiagnosticCode.skipped),
        },
        'skipped-done' => (DiagnosticState.skipped, DiagnosticCode.done),
        'kept' => (DiagnosticState.ok, DiagnosticCode.kept),
        'cancelled' => (DiagnosticState.cancel, DiagnosticCode.cancelled),
        'deferred' => (
          DiagnosticState.wait,
          switch (detail) {
            'trigger-at-past' => DiagnosticCode.past,
            'beyond-lookahead' => DiagnosticCode.later,
            _ => DiagnosticCode.deferred,
          },
        ),
        'persist-failed' => (
          DiagnosticState.fail,
          DiagnosticCode.persistFailed,
        ),
        _ => (null, null),
      };
      if (state == null) return null;
      final due = DateTime.tryParse(fields['triggerAt'] ?? '')
          ?.millisecondsSinceEpoch;
      final id = fields['taskId'] ?? fields['occurrenceKey'];
      return DiagnosticEvent.at(
        at,
        DiagnosticArea.reminder,
        state,
        source: DiagnosticSource.phone,
        code: code,
        operation: id == null ? null : 'reminder:$id',
        count: _number(fields['count']),
        due: due != null && due > 0 && due <= 4102444800000 ? due : null,
        entry: switch (fields['entry']) {
          'cold-start' => DiagnosticEntry.coldStart,
          'settings-changed' => DiagnosticEntry.settingsChanged,
          'task-changed' => DiagnosticEntry.taskChanged,
          _ => null,
        },
      );
    }
    if (channel == AuditLogChannel.engineActions && parts[1] == 'action') {
      final state = switch (fields['status']) {
        'pending' => DiagnosticState.pending,
        'running' => DiagnosticState.running,
        'failed' => DiagnosticState.fail,
        'committed' => DiagnosticState.ok,
        'unknown' => DiagnosticState.unresolved,
        _ => null,
      };
      if (state == null) return null;
      final reason = switch (fields['reasonCode']) {
        'grant-revoked' => DiagnosticCode.revoked,
        'user-cancelled' => DiagnosticCode.userCancelled,
        'version-conflict' => DiagnosticCode.conflict,
        'hash-mismatch' => DiagnosticCode.hashMismatch,
        'superseded' => DiagnosticCode.superseded,
        _ => switch (fields['disposition']) {
          'cancelled' => DiagnosticCode.systemCancelled,
          'abandoned' => DiagnosticCode.abandoned,
          _ => null,
        },
      };
      return DiagnosticEvent.at(
        at,
        DiagnosticArea.action,
        state,
        source: DiagnosticSource.phone,
        code: reason,
        step: _number(fields['stepIndex']),
        operation: fields['operationId'],
      );
    }
    return null;
  }

  static DiagnosticEvent? _app(DateTime at, List<String> parts) {
    if (parts.length < 4 || !parts[2].startsWith('tag=')) return null;
    var area = switch (parts[2].substring(4)) {
      LogTag.ui => DiagnosticArea.ui,
      LogTag.nav => DiagnosticArea.nav,
      LogTag.model => DiagnosticArea.model,
      LogTag.router => DiagnosticArea.router,
      LogTag.observe => DiagnosticArea.observe,
      LogTag.engine => DiagnosticArea.task,
      LogTag.worker => DiagnosticArea.worker,
      LogTag.file => DiagnosticArea.file,
      LogTag.ipc => DiagnosticArea.network,
      LogTag.db => DiagnosticArea.storage,
      LogTag.terminal => DiagnosticArea.terminal,
      LogTag.update => DiagnosticArea.update,
      LogTag.perf => DiagnosticArea.performance,
      _ => DiagnosticArea.app,
    };
    final level = switch (parts[1]) {
      'DEBUG' => DiagnosticState.debug,
      'INFO' => DiagnosticState.info,
      'WARN' => DiagnosticState.warn,
      'ERROR' => DiagnosticState.fail,
      _ => null,
    };
    if (level == null) return null;
    var state = level;
    final text = parts[3];
    var code = DiagnosticCode.logRecord;
    var elapsed = 0;
    Map<String, int>? timing;
    String? link;
    if (text.startsWith('model-selection ')) {
      area = DiagnosticArea.modelChoice;
      code = switch (text) {
        'model-selection saved' => DiagnosticCode.modelSaved,
        'model-selection displayed match' => DiagnosticCode.displayed,
        'model-selection displayed mismatch' => DiagnosticCode.displayMismatch,
        'model-selection request match' => DiagnosticCode.modelMatch,
        'model-selection request mismatch' => DiagnosticCode.modelMismatch,
        'model-selection request override' => DiagnosticCode.modelOverride,
        _ => DiagnosticCode.logRecord,
      };
    } else if (text.startsWith('ISOLATE_STALL ') ||
        text.startsWith('ISOLATE_LAG ')) {
      area = DiagnosticArea.performance;
      code = DiagnosticCode.stall;
      elapsed =
          int.tryParse(
            RegExp(r' lagMs=(\d+)').firstMatch(text)?.group(1) ?? '',
          ) ??
          0;
    } else if (text.startsWith('partner.link op=')) {
      area = DiagnosticArea.network;
      final fields = <String, String>{};
      for (final token in text.split(' ')) {
        final split = token.indexOf('=');
        if (split > 0) {
          fields[token.substring(0, split)] = token.substring(split + 1);
        }
      }
      code = switch (fields['op']) {
        'desktop.todo' || 'desktop.tasks.read' => DiagnosticCode.taskRead,
        'desktop.tasks.change' ||
        'desktop.chat.task' => DiagnosticCode.taskChange,
        'desktop.models' => DiagnosticCode.peerModels,
        'desktop.pair.handset' => DiagnosticCode.pairing,
        'desktop.office' || 'desktop.check' => DiagnosticCode.peerOffice,
        'desktop.chat.read' => DiagnosticCode.chatRead,
        'desktop.chat.send' => DiagnosticCode.chatSend,
        'desktop.chat.note' ||
        'desktop.chat.noteOriginals' => DiagnosticCode.noteRead,
        'desktop.chat.upload' ||
        'desktop.chat.collectionOriginal' => DiagnosticCode.attachment,
        'desktop.chat.decide' => DiagnosticCode.approval,
        'desktop.diagnostics' => DiagnosticCode.syncLog,
        _ => DiagnosticCode.connection,
      };
      if (DiagnosticEvent.links.contains(fields['path'])) link = fields['path'];
      for (final key in DiagnosticEvent.metrics) {
        final val = int.tryParse(fields[key] ?? '');
        if (val != null && val >= 0 && val <= 2147483647) {
          (timing ??= {})[key] = val;
        }
      }
      if (text.contains(' ok=true ')) state = DiagnosticState.ok;
      if (text.contains(' ok=false ')) state = DiagnosticState.fail;
      elapsed =
          int.tryParse(
            RegExp(r' totalMs=(\d+)').firstMatch(text)?.group(1) ?? '',
          ) ??
          0;
    } else if (text.startsWith('应用启动 version=')) {
      code = DiagnosticCode.boot;
    } else if (text.startsWith('伙伴对话 ok=')) {
      code = DiagnosticCode.turn;
      if (text.startsWith('伙伴对话 ok=false ')) state = DiagnosticState.fail;
    } else if (text.startsWith('model-client-ready ')) {
      code = DiagnosticCode.modelReady;
    } else if (text.startsWith('model-failure ') ||
        text.startsWith('model-usage-estimated ')) {
      code = DiagnosticCode.modelCall;
    } else {
      code = switch (text.split(' ').first) {
        'bundle' => DiagnosticCode.bundle,
        'host_workspace_sync' ||
        'host_kit_sync' => DiagnosticCode.syncWorkspace,
        'routine' => DiagnosticCode.routine,
        'MEMORY' || 'rollups' || 'rollup' => DiagnosticCode.memory,
        'SLOW_FRAME' => DiagnosticCode.slowFrame,
        '模型请求重试' => DiagnosticCode.modelRetry,
        'history-writeback-failed' => DiagnosticCode.historyFail,
        _ => DiagnosticCode.logRecord,
      };
    }
    return DiagnosticEvent.at(
      at,
      area,
      state,
      source: DiagnosticSource.phone,
      code: code,
      elapsed: elapsed,
      timing: timing,
      link: link,
    );
  }
}
