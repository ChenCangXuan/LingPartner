import 'dart:convert';
import 'dart:io';

import 'package:dshpartner/desktop/companion/desktop_diagnostics_store.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/core/diagnostics/log_projection.dart';

import 'package:dshpartner/core/diagnostics/diagnostic_event.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_outbox.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late DateTime now;
  late DiagnosticStore phone, desktop;
  DiagnosticEvent sample({DiagnosticSource source = DiagnosticSource.phone}) =>
      DiagnosticEvent.at(
        now,
        DiagnosticArea.task,
        DiagnosticState.timeout,
        source: source,
        elapsed: 1500,
        operation: 'irrelevant-address-123',
      );
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('partner-diagnostics-');
    now = DateTime.now();
    phone = DiagnosticStore(
      Directory(p.join(temp.path, 'mobile')),
      windows: false,
      clock: () => now,
    );
    desktop = DiagnosticStore(
      Directory(p.join(temp.path, 'pc')),
      windows: true,
      clock: () => now,
    );
    await phone.prepare();
    await desktop.prepare();
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test('手机切换后保留本地来源并拒绝跨设备公开', () async {
    final data = jsonEncode({
      'v': 1,
      'events': [sample().local()],
    });
    for (final tag in ['phone1', 'phone2']) {
      final parent = await Directory(p.join(desktop.phones.path, tag))
          .create(recursive: true);
      await File(p.join(parent.path, 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json'))
          .writeAsString(data);
    }
    final events = await desktop.read();
    expect(events, hasLength(2));
    expect(events.map((e) => e.device).toSet(), {'phone1', 'phone2'});
    expect(
      () => DiagnosticReport.create(events, windows: true, personal: false),
      throwsFormatException,
    );
    expect(
      DiagnosticReport.create(
        [events.first],
        windows: true,
        personal: false,
      ).attachment,
      isNot(contains('phone1')),
    );
  });

  test('待发副本删除失败后禁止定时补发，重开仍能识别停止标记', () async {
    final queue = DiagnosticOutbox(
      phone,
      session: () async => 'one',
      deliver: ({required session, required id, required payload}) async =>
          fail('stopped'),
    );
    final obstructed = await Directory(p.join(phone.root.path, 'pending.json'))
        .create();
    expect(await queue.cancel(), DeliveryStatus.cancelBlocked);
    final restarted = DiagnosticOutbox(
      phone,
      session: () async => 'one',
      deliver: ({required session, required id, required payload}) async =>
          fail('stopped'),
    );
    expect(await restarted.retry(), DeliveryStatus.cancelBlocked);
    await obstructed.delete();
    expect(await restarted.cancel(), DeliveryStatus.cancelled);
  });

  test('停止标记创建失败且未删掉原副本，重开应用也不自动补发', () async {
    var calls = 0;
    DiagnosticOutbox openQueue() => DiagnosticOutbox(
      phone,
      session: () async => 'one',
      deliver: ({required session, required id, required payload}) async {
        calls++;
        throw const SocketException('offline');
      },
    );
    final queue = openQueue();
    expect(await queue.enqueue([sample()], 'one'), DeliveryStatus.pending);
    final obstruction = await Directory(p.join(phone.root.path, 'stop-sending'))
        .create();
    expect(await queue.cancel(), DeliveryStatus.cancelBlocked);
    expect(await queue.retry(), DeliveryStatus.cancelBlocked);
    expect(
      await File(p.join(phone.root.path, 'pending.json')).exists(),
      isTrue,
    );
    await obstruction.delete();
    final restarted = openQueue();
    expect(await restarted.retry(), DeliveryStatus.awaitingConfirmation);
    expect(await restarted.retry(), DeliveryStatus.awaitingConfirmation);
    expect(calls, 1);
    expect(await restarted.cancel(), DeliveryStatus.cancelled);
    expect(calls, 1);
  });

  test('附件是预览当时的不可变内容，离线阅读器能够读取应用输出', () async {
    final report = DiagnosticReport.create(
      [sample()],
      windows: true,
      personal: false,
    );
    final file = await report.saveAttachment(temp);
    expect(await file.readAsString(), report.attachment);
    expect(p.basename(file.path), 'diagnostic.txt');
    final result = await Process.run(
      Platform.isWindows ? 'python' : 'python3',
      [
        '-X',
        'utf8',
        '-B',
        'scripts/diagnostic_reader.py',
        file.path,
        '--summary',
      ],
    );
    expect(result.exitCode, 0);
    expect(jsonDecode(result.stdout)['events'], 1);
  });

  test('只允许固定字段和事件类型，预览不泄漏原始时间和稳定编号', () {
    final item = sample();
    for (final extra in [
      {'url': 'private'},
      {'ref': 'private'},
      {'ms': -1},
      {'area': 'private'},
      {'state': 'private'},
      {'t': '2'},
      {'ms': true},
      {'state': 'crash\nsecret'},
    ]) {
      expect(
        DiagnosticEvent.read({
          ...item.local(),
          ...extra,
        }, DiagnosticSource.phone),
        isNull,
      );
    }
    final report = DiagnosticReport.create(
      [item, sample(source: DiagnosticSource.desktop)],
      windows: true,
      personal: false,
      version: 'malicious/path',
    );
    final raw = jsonDecode(report.attachment);
    expect(raw['app'], 'unknown');
    expect(raw['events'][0]['ref'], 1);
    expect(raw['events'][1]['ref'], 1);
    for (final secret in [
      'malicious',
      'irrelevant-address-123',
      item.ref,
      item.t.toString(),
    ]) {
      expect(report.attachment + report.summary, isNot(contains(secret)));
    }
    expect(report.count, 2);
  });

  test('受理后没有回执时按原编号补发，电脑时间线合并且清理不碰业务库', () async {
    final item = sample();
    await phone.append(item);
    await desktop.append(sample(source: DiagnosticSource.desktop));
    final ids = <String>[];
    Future<String> session() async => 'one';
    Future<void> push({
      required String session,
      required String id,
      required String payload,
    }) async {
      ids.add(id);
      final peer = await Directory(p.join(desktop.phones.path, 'device'))
          .create(recursive: true);
      final target = File(p.join(peer.path, '$id.json'));
      if (await target.exists()) {
        expect(await target.readAsString(), payload);
      } else {
        await target.writeAsString(payload, flush: true);
        throw const SocketException('lost receipt');
      }
    }

    final queue = DiagnosticOutbox(phone, session: session, deliver: push);
    expect(
      await queue.enqueue(await phone.read(), 'one'),
      DeliveryStatus.pending,
    );
    final restored = DiagnosticOutbox(phone, session: session, deliver: push);
    expect(await restored.retry(), DeliveryStatus.awaitingConfirmation);
    expect(ids, hasLength(1));
    expect(await restored.retry(confirmed: true), DeliveryStatus.sent);
    expect(ids, hasLength(2));
    expect(ids.toSet(), hasLength(1));
    final content = await desktop.read();
    expect(
      content.map((e) => e.source).toSet(),
      DiagnosticSource.values.toSet(),
    );
    final unrelated = File(p.join(desktop.root.path, 'notes.db'));
    await unrelated.writeAsString('fixture');
    await desktop.clear();
    expect(await desktop.read(), isEmpty);
    expect(await unrelated.readAsString(), 'fixture');
    expect(await phone.read(), hasLength(1));
  });

  test('换机、撤权、取消或超时不向任何其他目标提交', () async {
    String? current = 'one';
    var sends = 0;
    final queue = DiagnosticOutbox(
      phone,
      session: () async => current,
      deliver: ({required session, required id, required payload}) async {
        sends++;
        expect(session, 'one');
        throw const SocketException('offline');
      },
    );
    for (final next in ['two', null]) {
      current = 'one';
      expect(await queue.enqueue([sample()], 'one'), DeliveryStatus.pending);
      current = next;
      expect(await queue.retry(), DeliveryStatus.revoked);
    }
    current = 'one';
    await queue.enqueue([sample()], 'one');
    expect(await queue.cancel(), DeliveryStatus.cancelled);
    await queue.retry();
    await queue.enqueue([sample()], 'one');
    now = now.add(const Duration(hours: 24));
    expect(await queue.retry(), DeliveryStatus.expired);
    expect(sends, 4);
  });

  test('跨日和同一时间的重复记录分开保存，丢回执重试不混入新数据', () async {
    final log = AppLogger.instance;
    AppLogger.appInfoProvider = () async => (version: '1.0.0', versionCode: 1);
    addTearDown(() {
      AppLogger.appInfoProvider = null;
      AppLogger.resetForTesting();
    });
    final legacy = Directory(p.join(temp.path, 'legacy'));
    await log.init(overrideDir: legacy.path);
    final basis = DateTime(now.year, now.month, now.day, 0, 1);
    final old = basis.subtract(const Duration(minutes: 2));
    final head = AppLogger.formatLogTimestamp(old);
    for (final index in ['', '-2', '-10']) {
      final file = File(
        p.join(legacy.path, 'app-${AppLogger.logDateStamp(old)}$index.log'),
      );
      await file.writeAsString('$head | INFO | tag=UI | DEMO-PRIVATE$index\n');
    }
    log.audit(AuditLogChannel.engineActions, 'action', {
      'operationId': 'SYNTHETIC-ID',
      'stepIndex': '3',
      'status': 'committed',
    }, at: basis);
    log.i('SYNTHETIC-NOTE', tag: LogTag.ui);
    await log.writeMarker(route: 'SYNTHETIC-PATH', note: 'SYNTHETIC-NOTE');
    final store = DiagnosticStore(
      phone.root,
      windows: false,
      original: LogProjection(log),
    );
    final snapshot = await store.read(window: const Duration(days: 2));
    expect(
      snapshot.where((e) => e.t == old.millisecondsSinceEpoch),
      hasLength(3),
    );
    expect(
      snapshot.where((e) => e.area == DiagnosticArea.action).single.step,
      3,
    );
    expect(
      snapshot.where((e) => e.area == DiagnosticArea.marker),
      hasLength(1),
    );
    expect(
      snapshot.where((e) => e.area == DiagnosticArea.ui).length,
      greaterThanOrEqualTo(4),
    );
    final archive = DiagnosticReport.create(
      snapshot,
      windows: false,
      personal: false,
    );
    for (final raw in ['DEMO-PRIVATE', 'SYNTHETIC', 'operationId', 'mark-']) {
      expect(
        archive.attachment +
            jsonEncode(snapshot.map((e) => e.local()).toList()),
        isNot(contains(raw)),
      );
    }
  });

  test('3001 条全到，断线重试去掉重发包，保留相同内容的真实操作', () async {
    final receiver = DesktopDiagnosticsStore(
      channel: 'community',
      localAppData: temp.path,
    );
    final received = DiagnosticStore(
      Directory(p.join(temp.path, 'LingPartnerCommunity', 'diagnostics')),
      windows: true,
      clock: () => now,
    );
    final first = DiagnosticEvent.at(
      now,
      DiagnosticArea.task,
      DiagnosticState.start,
      source: DiagnosticSource.phone,
    );
    final rows = [
      first,
      for (var n = 1; n < 3000; n++) sample(),
      DiagnosticEvent.at(
        now,
        DiagnosticArea.task,
        DiagnosticState.ok,
        source: DiagnosticSource.phone,
      ),
    ];
    final ids = <String>{};
    var lost = false;
    final q = DiagnosticOutbox(
      phone,
      session: () async => 'one',
      deliver: ({required session, required id, required payload}) async {
        ids.add(id);
        await receiver.save(
          session: session,
          peerDeviceId: 'demo',
          id: id,
          payload: payload,
        );
        if (!lost && ids.length == 2) {
          lost = true;
          throw const SocketException('lost receipt');
        }
      },
    );
    expect(await q.enqueue(rows, 'one'), DeliveryStatus.pending);
    expect(await received.read(), isEmpty);
    expect(received.incomplete, isTrue);
    expect(await q.retry(), DeliveryStatus.sent);
    final after = await received.read();
    expect(ids, hasLength(16));
    expect(after, hasLength(3001));
    expect(received.incomplete, isFalse);
    expect(after.first.state, DiagnosticState.start);
    expect(after.last.state, DiagnosticState.ok);
    expect(
      after.where((e) => e.state == DiagnosticState.timeout),
      hasLength(2999),
    );
  });

  test('合法格式的前序内容发生变化必须拒绝整批确认，异常退出遗留临时文件不阻断重试', () async {
    final receiver = DesktopDiagnosticsStore(
      channel: 'community',
      localAppData: temp.path,
    );
    const batch = '12121212121212121212121212121212';
    final chunks = DiagnosticPart.split(batch, List.filled(201, sample()));
    final dir = await Directory(
      p.join(
        temp.path,
        'LingPartnerCommunity',
        'diagnostics',
        'phones',
        DesktopDiagnosticsStore.deviceTag(session: 'one', peerDeviceId: 'demo'),
      ),
    ).create(recursive: true);
    await File(p.join(dir.path, '.$batch.tmp')).writeAsString('interrupted');
    await receiver.save(
      session: 'one',
      peerDeviceId: 'demo',
      id: batch,
      payload: chunks.first,
    );
    final first = File(p.join(dir.path, '$batch.json'));
    final changed = (await first.readAsString()).replaceFirst(
      'timeout',
      'offline',
    );
    await first.writeAsString(changed);
    await expectLater(
      receiver.save(
        session: 'one',
        peerDeviceId: 'demo',
        id: DiagnosticPart.partId(batch, 1),
        payload: chunks.last,
      ),
      throwsFormatException,
    );
  });

  test('损坏的行只影响自身，后面仍能看到连接细节和标记，公开时删除端侧计时', () async {
    AppLogger.resetForTesting();
    final log = AppLogger.instance;
    AppLogger.appInfoProvider = () async => (version: '1.0.0', versionCode: 1);
    addTearDown(() {
      AppLogger.appInfoProvider = null;
      AppLogger.resetForTesting();
    });
    final legacy = Directory(p.join(temp.path, 'legacy'));
    await log.init(overrideDir: legacy.path);
    final file = File(p.join(legacy.path, log.currentLogFileName!));
    await file.writeAsBytes([0xff, 10], mode: FileMode.append);
    log.i(
      'partner.link op=desktop.tasks.read ok=true action=other path=lan authMs=8 readyMs=21 sentMs=24 firstMs=30 readMs=32 totalMs=34 bytes=980',
      tag: LogTag.perf,
    );
    await log.writeMarker(route: 'private');
    await log.writeMarker(route: 'private');
    final store = DiagnosticStore(
      phone.root,
      windows: false,
      original: LogProjection(log),
    );
    final rows = await store.read();
    expect(store.original!.omitted, 1);
    expect(rows.where((e) => e.code == DiagnosticCode.gap), hasLength(1));
    expect(
      rows.where((e) => e.code == DiagnosticCode.manualMark),
      hasLength(2),
    );
    final record = rows.singleWhere((e) => e.code == DiagnosticCode.taskRead);
    expect(record.timing?['firstMs'], 30);
    expect(record.link, 'lan');
    final packet = DiagnosticPart.split(
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      rows,
    ).single;
    expect(packet, contains('firstMs'));
    final report = DiagnosticReport.create(
      rows,
      windows: false,
      personal: false,
    );
    for (final secret in ['firstMs', 'timing', 'private', '980', 'lan']) {
      expect(report.attachment, isNot(contains(secret)));
    }
  });

  test('公开报告定位到早先标记而非一律截取末尾，超出范围时说明条数', () {
    final marker = DiagnosticEvent.at(
      now,
      DiagnosticArea.marker,
      DiagnosticState.marked,
      source: DiagnosticSource.phone,
      code: DiagnosticCode.manualMark,
    );
    final items = [marker, ...List.filled(600, sample())];
    final report = DiagnosticReport.create(
      items,
      windows: false,
      personal: false,
    );
    expect(report.available, 601);
    expect(report.count, 400);
    expect(report.attachment, contains('manualMark'));
    expect(report.centered, isTrue);
  });

  test('个人版切换日志目录后取齐时段内两边记录，旧目录消失须明确缺口', () async {
    AppLogger.resetForTesting();
    final log = AppLogger.instance;
    addTearDown(AppLogger.resetForTesting);
    final old = Directory(p.join(temp.path, 'old'));
    await log.init(overrideDir: old.path);
    log.i('before', tag: LogTag.ui);
    await log.refreshStorage(overrideDir: p.join(temp.path, 'new'));
    log.i('after', tag: LogTag.nav);
    final projection = LogProjection(log);
    final store = DiagnosticStore(
      phone.root,
      windows: false,
      original: projection,
    );
    final both = await store.read();
    expect(
      both.map((e) => e.area),
      containsAll([DiagnosticArea.ui, DiagnosticArea.nav]),
    );
    expect(projection.omitted, 0);
    await old.rename(p.join(temp.path, 'unavailable'));
    final available = await store.read();
    expect(available.map((e) => e.area), contains(DiagnosticArea.nav));
    expect(available.map((e) => e.code), contains(DiagnosticCode.gap));
    expect(projection.omitted, 1);
  });

  test('后到的末包不能跳过首包直接确认', () async {
    final receiver = DesktopDiagnosticsStore(
      channel: 'community',
      localAppData: temp.path,
    );
    const batch = '11111111111111111111111111111111';
    final chunks = DiagnosticPart.split(batch, List.filled(201, sample()));
    await expectLater(
      receiver.save(
        session: 'one',
        peerDeviceId: 'demo',
        id: DiagnosticPart.partId(batch, 1),
        payload: chunks.last,
      ),
      throwsA(isA<FileSystemException>()),
    );
  });
  test('每包最多两百条，全部二百五十条送达，恢复时遇到未知行仍能读后续合法记录', () async {
    await phone.append(sample());
    final log = await phone.local.list().first;
    await File(log.path).writeAsString(
      'bad\n${jsonEncode(sample().local())}\n',
      mode: FileMode.append,
    );
    expect(await phone.read(), hasLength(2));
    expect(phone.incomplete, isTrue);
    final sizes = <int>[];
    final queue = DiagnosticOutbox(
      phone,
      session: () async => 'one',
      deliver: ({required session, required id, required payload}) async {
        final decoded = DiagnosticEvent.decodePhone(payload);
        expect(decoded.length, lessThanOrEqualTo(200));
        sizes.add(decoded.length);
      },
    );
    expect(
      await queue.enqueue([
        for (int i = 0; i < 250; i++) sample(),
        sample(source: DiagnosticSource.desktop),
      ], 'one'),
      DeliveryStatus.sent,
    );
    expect(sizes, [200, 50]);
    now = now.add(const Duration(days: 8));
    expect(await phone.read(window: const Duration(days: 7)), isEmpty);
    expect(await log.exists(), isFalse);
  });
}
