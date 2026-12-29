import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:crypto/crypto.dart';

import '../config/app_version.dart';

enum DiagnosticArea {
  app('应用运行'),
  pair('设备配对'),
  task('任务处理'),
  model('模型调用'),
  file('文件传输'),
  sync('数据同步'),
  storage('资料存储'),
  network('设备连接'),
  ui('界面'),
  reminder('任务提醒'),
  action('执行步骤'),
  marker('问题标记'),
  performance('性能'),
  nav('页面切换'),
  worker('执行端'),
  router('调度'),
  observe('观察'),
  terminal('终端'),
  update('更新'),
  modelChoice('模型选择');

  const DiagnosticArea(this.label);
  final String label;
}

enum DiagnosticState {
  start('开始'),
  ok('完成'),
  fail('失败'),
  wait('等待'),
  retry('重试'),
  cancel('已取消'),
  timeout('超时'),
  offline('未连接'),
  denied('未授权'),
  crash('异常退出'),
  info('记录'),
  debug('调试'),
  warn('警告'),
  marked('已标记'),
  skipped('已跳过'),
  pending('待执行'),
  running('执行中'),
  unresolved('待核实');

  const DiagnosticState(this.label);
  final String label;
  bool get problem => const {
    fail,
    timeout,
    offline,
    denied,
    crash,
    warn,
    unresolved,
  }.contains(this);
}

enum DiagnosticCode {
  reminderOff('提醒已关闭，跳过排程'),
  noTime('没有可提醒的时间'),
  badOverride('提醒设置无效'),
  noTrigger('未算出应响时间'),
  skipped('本轮未排程'),
  done('任务已结束'),
  scheduled('排程已受理'),
  exactDenied('精确闹钟权限被拒绝'),
  rejected('排程未受理'),
  attempted('尝试排程，结果未知'),
  kept('保留原排程'),
  deferred('暂缓排程'),
  past('应响时间已过'),
  later('超出排程范围'),
  cancelled('撤销排程'),
  persistFailed('排程账本写入失败'),
  userCancelled('用户取消'),
  superseded('已由新计划替代'),
  conflict('版本冲突'),
  revoked('授权已撤销'),
  abandoned('放弃追查'),
  hashMismatch('校验不符'),
  manualMark('用户标记'),
  modelSaved('选择已保存'),
  displayed('页面已载入所选模型'),
  displayMismatch('页面和已选模型不符'),
  modelReady('模型已装配'),
  modelMatch('实际请求与已选模型一致'),
  modelMismatch('实际请求与已选模型不符'),
  modelOverride('本次请求指定了模型'),
  modelCall('模型请求'),
  connection('设备通信'),
  boot('应用启动'),
  turn('伙伴对话'),
  stall('界面卡顿'),
  processExit('进程退出'),
  trace('操作轨迹'),
  native('原生诊断'),
  observed('采样记录'),
  stored('存储操作'),
  uiEvent('页面操作'),
  refresh('刷新'),
  gap('部分日志未能读取'),
  taskRead('读取任务'),
  taskChange('变更任务'),
  peerModels('电脑模型目录'),
  pairing('设备配对'),
  peerOffice('电脑工作区'),
  chatRead('读取会话'),
  chatSend('发送对话'),
  noteRead('笔记同步'),
  attachment('附件传输'),
  approval('等待确认'),
  syncWorkspace('同步工作区'),
  bundle('资料导出'),
  routine('例行任务'),
  memory('记忆维护'),
  slowFrame('慢帧'),
  modelRetry('模型请求重试'),
  historyFail('历史写回失败'),
  systemCancelled('已撤销'),
  syncLog('发送运行日志'),
  logRecord('运行记录');

  const DiagnosticCode(this.label);
  final String label;
}

enum DiagnosticEntry {
  coldStart('冷启动'),
  settingsChanged('设置变更'),
  taskChanged('任务变更');

  const DiagnosticEntry(this.label);
  final String label;
}

enum DiagnosticSource { phone, desktop }

/// Never interpolate a request, path, model response or exception into an event.
/// Only an operation identifier (never an account or device) may link two events.
final class DiagnosticEvent {
  const DiagnosticEvent._(
    this.t,
    this.area,
    this.state,
    this.ms,
    this.ref,
    this.source, [
    this.device = '',
    this.code,
    this.entry,
    this.step,
    this.due,
    this.count,
    this.timing,
    this.link,
  ]);
  final int t;
  final DiagnosticArea area;
  final DiagnosticState state;
  final int ms;
  final String ref;
  final DiagnosticSource source;
  // Local grouping only. Never serialized or sent to the public reader.
  final String device;
  final DiagnosticCode? code;
  final DiagnosticEntry? entry;
  final int? step, due, count;
  final Map<String, int>? timing;
  final String? link;
  static const metrics = {
    'authMs',
    'readyMs',
    'sentMs',
    'firstMs',
    'readMs',
    'bytes',
  };
  static const links = {
    'lan',
    'p2p',
    'turn',
    'relay',
    'privateTcp',
    'unmeasured',
  };

  String get description => code?.label ?? area.label;
  DiagnosticEvent forDevice(String id) => DiagnosticEvent._(
    t,
    area,
    state,
    ms,
    ref,
    source,
    id,
    code,
    entry,
    step,
    due,
    count,
    timing,
    link,
  );

  factory DiagnosticEvent.at(
    DateTime time,
    DiagnosticArea area,
    DiagnosticState state, {
    int elapsed = 0,
    String? operation,
    DiagnosticCode? code,
    DiagnosticEntry? entry,
    int? step,
    int? due,
    int? count,
    Map<String, int>? timing,
    String? link,
    required DiagnosticSource source,
  }) {
    final ref = operation == null || operation.isEmpty || operation.length > 128
        ? ''
        : sha256.convert(utf8.encode(operation)).toString().substring(0, 16);
    return DiagnosticEvent._(
      time.millisecondsSinceEpoch,
      area,
      state,
      elapsed.clamp(0, 3600000),
      ref,
      source,
      '',
      code,
      entry,
      step,
      due,
      count,
      timing,
      link,
    );
  }

  Map<String, Object> local() => {
    't': t,
    'area': area.name,
    'state': state.name,
    'ms': ms,
    'ref': ref,
    if (code != null) 'code': code!.name,
    if (entry != null) 'entry': entry!.name,
    'step': ?step,
    'due': ?due,
    'count': ?count,
    'timing': ?timing,
    'link': ?link,
  };

  static DiagnosticEvent? read(Object? raw, DiagnosticSource source) {
    if (raw is! Map ||
        raw.keys.any(
          (k) => !const {
            't',
            'area',
            'state',
            'ms',
            'ref',
            'code',
            'entry',
            'step',
            'due',
            'count',
            'timing',
            'link',
          }.contains(k),
        )) {
      return null;
    }
    final code = DiagnosticCode.values.asNameMap()[raw['code']];
    final entry = DiagnosticEntry.values.asNameMap()[raw['entry']];
    if (raw.containsKey('code') && code == null ||
        raw.containsKey('entry') && entry == null) {
      return null;
    }
    for (final key in ['step', 'count', 'due']) {
      final val = raw[key];
      if (raw.containsKey(key) &&
          (val is! int ||
              val < 0 ||
              val > (key == 'due' ? 4102444800000 : 1000000))) {
        return null;
      }
    }
    final timing = raw['timing'];
    if (raw.containsKey('timing') &&
        (timing is! Map ||
            timing.isEmpty ||
            timing.length > metrics.length ||
            timing.entries.any(
              (entry) =>
                  !metrics.contains(entry.key) ||
                  entry.value is! int ||
                  entry.value < 0 ||
                  entry.value > 2147483647,
            ))) {
      return null;
    }
    if (raw.containsKey('link') && !links.contains(raw['link'])) return null;
    final t = raw['t'], ms = raw['ms'], ref = raw['ref'];
    final area = DiagnosticArea.values.asNameMap()[raw['area']];
    final state = DiagnosticState.values.asNameMap()[raw['state']];
    if (t is! int ||
        t <= 0 ||
        t > 4102444800000 ||
        ms is! int ||
        ms < 0 ||
        ms > 3600000 ||
        ref is! String ||
        ref.length > 32 ||
        ref.contains(RegExp('[^a-f0-9]')) ||
        area == null ||
        state == null) {
      return null;
    }
    return DiagnosticEvent._(
      t,
      area,
      state,
      ms,
      ref,
      source,
      '',
      code,
      entry,
      raw['step'] as int?,
      raw['due'] as int?,
      raw['count'] as int?,
      (timing as Map?)?.cast<String, int>(),
      raw['link'] as String?,
    );
  }

  static List<DiagnosticEvent> decodePhone(String payload) {
    if (utf8.encode(payload).length > DiagnosticPart.maxBytes) {
      throw const FormatException();
    }
    return DiagnosticPart.parse(jsonDecode(payload)).events;
  }
}

/// One part of an immutable selection. Version 1 remains readable for
/// previously paired devices and existing pending files.
final class DiagnosticPart {
  DiagnosticPart._(
    this.events,
    this.batch,
    this.index,
    this.parts,
    this.total,
    this.digest,
  );
  final String? digest;
  static Digest _hash(List<DiagnosticEvent> events) => sha256.convert(
    utf8.encode(jsonEncode([for (final row in events) row.local()])),
  );
  Digest get contentHash => _hash(events);
  static String manifest(Iterable<Digest> hashes) =>
      sha256.convert([for (final hash in hashes) ...hash.bytes]).toString();
  final List<DiagnosticEvent> events;
  final String? batch;
  final int index, parts, total;
  static const maxEvents = 200;
  static const maxBytes = 65536;
  static const maxParts = 4096;
  static String partId(String batch, int index) => index == 0
      ? batch
      : sha256
            .convert(utf8.encode('$batch:$index'))
            .toString()
            .substring(0, 32);
  static final idPattern = RegExp(r'^[0-9a-f]{32}$');

  String encode() => jsonEncode({
    'v': batch == null ? 1 : 2,
    if (batch != null) ...{
      'batch': batch,
      'index': index,
      'parts': parts,
      'total': total,
      'digest': digest,
    },
    'events': [for (final row in events) row.local()],
  });

  static List<String> split(String id, List<DiagnosticEvent> events) {
    final groups = <List<DiagnosticEvent>>[];
    var start = 0, bytes = 0;
    // Allow room for the manifest and separators, including the final part.
    for (final (i, row) in events.indexed) {
      final length = utf8.encode(jsonEncode(row.local())).length + 1;
      if (i - start == maxEvents || bytes + length > maxBytes - 256) {
        groups.add(events.sublist(start, i));
        start = i;
        bytes = 0;
      }
      bytes += length;
    }
    if (start < events.length) groups.add(events.sublist(start));
    final count = groups.length;
    if (count == 0 || count > maxParts) throw const FormatException();
    final digest = count == 1 ? null : manifest(groups.map(_hash));
    final payloads = <String>[];
    for (var i = 0; i < count; i++) {
      final part = DiagnosticPart._(
        groups[i],
        count == 1 ? null : id,
        i,
        count,
        events.length,
        digest,
      );
      final payload = part.encode();
      if (utf8.encode(payload).length > maxBytes) throw const FormatException();
      payloads.add(payload);
    }
    return payloads;
  }

  static DiagnosticPart parse(Object? raw, {String? id}) {
    if (raw is! Map || raw['v'] is! int || raw['events'] is! List) {
      throw const FormatException();
    }
    final rows = raw['events'] as List;
    if (rows.isEmpty || rows.length > maxEvents) throw const FormatException();
    String? batch;
    int index = 0, parts = 1, total = rows.length;
    if (raw['v'] == 1 && raw.length == 2) {
      // Complete legacy payload.
    } else if (raw['v'] == 2 &&
        raw.length == 7 &&
        raw['digest'] is String &&
        RegExp(r'^[a-f0-9]{64}$').hasMatch(raw['digest'] as String) &&
        raw['batch'] is String &&
        raw['index'] is int &&
        raw['parts'] is int &&
        raw['total'] is int) {
      batch = raw['batch'] as String;
      index = raw['index'] as int;
      parts = raw['parts'] as int;
      total = raw['total'] as int;
      if (!idPattern.hasMatch(batch) ||
          parts < 2 ||
          parts > maxParts ||
          index < 0 ||
          index >= parts ||
          total < parts ||
          total > parts * maxEvents ||
          (id != null && id != partId(batch, index))) {
        throw const FormatException();
      }
    } else {
      throw const FormatException();
    }
    return DiagnosticPart._(
      [
        for (final row in rows)
          DiagnosticEvent.read(row, DiagnosticSource.phone) ??
              (throw const FormatException()),
      ],
      batch,
      index,
      parts,
      total,
      raw['digest'] as String?,
    );
  }
}

/// Local files contain timestamps. Public reports use only relative time and
/// consecutive references, scoped to one immutable preview.
final class DiagnosticReport {
  DiagnosticReport._(
    this.attachment,
    this.summary,
    this.count,
    this.available,
    this.centered,
  );
  static const int limit = 400;
  final int available;
  final bool centered;
  final String attachment, summary;
  final int count;

  Future<File> saveAttachment(Directory folder) async {
    final dir = await folder.createTemp('LingPartner-');
    final file = File(p.join(dir.path, 'diagnostic.txt'));
    await file.writeAsString(attachment, flush: true);
    return file;
  }

  factory DiagnosticReport.create(
    Iterable<DiagnosticEvent> selection, {
    required bool windows,
    required bool personal,
    DiagnosticEvent? focus,
    String version = AppVersion.version,
  }) {
    final indexed = selection.indexed.toList()
      ..sort((a, b) {
        final time = a.$2.t.compareTo(b.$2.t);
        return time != 0 ? time : a.$1.compareTo(b.$1);
      });
    final ordered = [for (final row in indexed) row.$2];
    final index = focus != null
        ? ordered.indexOf(focus)
        : ordered.lastIndexWhere((e) => e.state == DiagnosticState.marked);
    final lastStart = (ordered.length - limit).clamp(0, ordered.length);
    final from = index == -1
        ? lastStart
        : (index - limit ~/ 2).clamp(0, lastStart);
    final events = ordered.skip(from).take(limit).toList();
    if (ordered
            .where((e) => e.source == DiagnosticSource.phone)
            .map((e) => e.device)
            .toSet()
            .length >
        1) {
      throw const FormatException();
    }
    final ids = <String, int>{};
    final app =
        RegExp(r'^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}(?:\+[0-9]{1,9})?$')
            .hasMatch(version)
        ? version
        : 'unknown';
    final rows = <Map<String, Object>>[];
    final start = events.isEmpty ? 0 : events.first.t;
    for (final item in events) {
      if (item.t - start > 604800000) throw const FormatException();
      rows.add({
        'source': item.source.name,
        'offset': item.t - start,
        'area': item.area.name,
        'state': item.state.name,
        'ms': (item.ms / 10).round() * 10,
        if (item.code != null) 'code': item.code!.name,
        if (item.entry != null) 'entry': item.entry!.name,
        if (item.step != null) 'step': item.step!,
        'ref': item.ref.isEmpty
            ? 0
            : ids.putIfAbsent(item.ref, () => ids.length + 1),
      });
    }
    final text = const JsonEncoder.withIndent('  ').convert({
      'v': 1,
      'app': app,
      'platform': windows ? 'windows' : 'android',
      'edition': personal ? 'personal' : 'community',
      'events': rows,
    });
    if (utf8.encode(text).length > 128 * 1024) throw const FormatException();
    final issues = events.where((e) => e.state.problem).toList();
    final lines = <String>[
      '灵伙伴 · ${personal ? '个人版' : '社区版'} · ${windows ? 'Windows' : 'Android'} $app',
      '手机 ${events.where((e) => e.source == DiagnosticSource.phone).length} 条，电脑 ${events.where((e) => e.source == DiagnosticSource.desktop).length} 条',
      if (events.isEmpty) '没有可用的诊断事件。',
      for (final item
          in events
              .where(
                (e) =>
                    e.code != null &&
                    {
                      DiagnosticArea.reminder,
                      DiagnosticArea.modelChoice,
                      DiagnosticArea.marker,
                      DiagnosticArea.action,
                    }.contains(e.area),
              )
              .toList()
              .reversed
              .take(6)
              .toList()
              .reversed)
        '+${((item.t - start) / 1000).toStringAsFixed(1)} 秒  ${item.area.label} · ${item.description}',
      if (events.isNotEmpty && issues.isEmpty) '请补充预期结果和实际表现。',
      for (final item in issues.reversed.take(5).toList().reversed)
        '+${((item.t - start) / 1000).toStringAsFixed(1)} 秒  ${item.source == DiagnosticSource.phone ? '手机' : '电脑'} · ${item.area.label} · ${item.state.label}',
    ];
    return DiagnosticReport._(
      text,
      lines.join('\n'),
      events.length,
      ordered.length,
      index != -1,
    );
  }
}
