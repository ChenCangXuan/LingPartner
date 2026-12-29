import 'dart:io';
import 'dart:convert';

import 'package:dshpartner/business/reminder_coordinator.dart';
import 'package:dshpartner/business/reminder_occurrence.dart';
import 'package:dshpartner/business/task_time.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_event.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_store.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_outbox.dart';
import 'package:dshpartner/core/diagnostics/log_projection.dart';
import 'package:dshpartner/data/db/databases.dart';
import 'package:dshpartner/remote/partner_link/partner_diagnostics.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Value;

import 'package:path/path.dart' as p;
import 'package:dshpartner/desktop/companion/desktop_diagnostics_store.dart';
import 'package:dshpartner/desktop/local_rpc.dart';
import 'package:dshpartner/desktop/partner_link_control.dart';
import 'package:dshpartner/desktop/storage_root.dart' show DesktopChannel;
import 'package:dshpartner/desktop/companion/desktop_peer.dart';
import 'package:dshpartner/remote/partner_link/partner_device_exchange.dart';
import 'package:dshpartner/remote/partner_link/partner_link_base.dart';
import 'package:dshpartner/remote/partner_link/partner_link_channel.dart';
import 'package:dshpartner/remote/partner_link/partner_link_host_session.dart';
import 'package:dshpartner/remote/partner_link/partner_link_identity.dart';
import 'package:dshpartner/remote/partner_link/partner_link_service.dart';
import 'package:dshpartner/remote/partner_link/partner_link_transport.dart';
import 'package:dshpartner/remote/partner_link/partner_work_preview.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/sqlite_test_bootstrap.dart';

const _account = PartnerLinkAccountContext(
  account: 'pair@example.test',
  origin: 'https://example.test',
);
const _connector = PartnerLinkTcpTransportConnector();
const _id = '0123456789abcdef0123456789abcdef';
const _payload =
    '{"v":1,"events":[{"t":1700000000000,"area":"app","state":"ok","ms":10,"ref":"ab"}]}';

PartnerLinkService _service(String name) => PartnerLinkService(
  store: MemoryPartnerLinkSecretStore(),
  deviceLabel: name,
  devicePlatform: name,
  appChannel: name,
  accountProvider: () async => _account,
);

class _Alarm implements ReminderAlarmSink {
  _Alarm(this.answer);
  final String answer;
  int requests = 0;
  @override
  Future<String> schedule({
    required int alarmKey,
    required DateTime triggerAt,
    required String occurrenceId,
    required String title,
    required String body,
    required String alarmKind,
  }) async {
    requests++;
    return answer;
  }

  @override
  Future<void> cancel({required int alarmKey}) async {}
}

void main() {
  bindSqliteForTests();
  final refused = throwsA(isA<PartnerLinkRefusal>());
  late Directory base;
  late PartnerLinkService host;
  late PartnerLinkService phone;
  late PartnerWorkPreview client;
  late PartnerWorkPreview server;
  late DesktopPartnerLinkControl control;
  late DesktopDiagnosticsStore store;
  late DesktopPeer peer;
  final calls = <String>[];
  final active = <PartnerLinkChannel>{};

  setUp(() async {
    calls.clear();
    base = await Directory.systemTemp.createTemp('dsh-diag-exchange-');
    host = _service('desktop');
    phone = _service('phone');
    store = DesktopDiagnosticsStore(
      channel: 'personal',
      localAppData: base.path,
    );
    control = DesktopPartnerLinkControl(
      service: host,
      store: host.secretStore,
      accountProvider: () async => _account,
      sessionFactory: ({required offer}) => PartnerLinkHostSession.bind(
        service: host,
        offer: offer,
        address: '127.0.0.1',
      ),
    );
    expect((await control.poll('offer.owner'))['ok'], isTrue);
    final begin = await control.poll('begin');
    final offer = phone.parseOffer(begin['code'] as String);
    final listen = control.handle('listen');
    final join = phone.accept(
      await _connector.connect(offer.endpoint),
      offer: offer,
      account: _account.account,
      expectedOrigin: _account.origin,
      scopes: PartnerLinkScopes.all,
      approved: true,
      manualApproval: (sas, scopes) async {
        final review = await listen;
        expect(review['sas'], sas);
        return true;
      },
    );
    await listen;
    expect((await control.handle('complete'))['ok'], isTrue);
    client = PartnerWorkPreview(phone, (await join).credential);
    server = PartnerWorkPreview(
      host,
      (await host.current(account: _account.account, origin: _account.origin))!,
    );
    await client.remember(offer.endpoint);

    peer = DesktopPeer(
      preview: server,
      owner: LocalRpcIdentity(
        channel: DesktopChannel.personal,
        instanceId: 'instance',
        clientId: 'client',
        serverPid: pid,
        clientPid: pid,
      ),
      onPersonalChanged: () {},
      active: () => true,
      request: (caller, method, params) async => throw LocalRpcError.forbidden,
      diagnostics: (params, recheck) async {
        calls.add('desktop.diagnostics');
        await recheck();
        final digest = await store.save(
          session: server.credential.sessionId,
          peerDeviceId: server.credential.peerDeviceId,
          id: params['id'] as String,
          payload: params['payload'] as String,
        );
        return <String, Object?>{
          'saved': true,
          'id': params['id'],
          'session': server.credential.sessionId,
          'sha256': digest,
        };
      },
    );
    final listener = await PartnerWorkListener.bind(offer.endpoint);
    final subscription = listener.connections.listen((transport) async {
      final channel = PartnerLinkChannel(transport);
      active.add(channel);
      try {
        await server.serve(
          channel,
          () async => [],
          onRequest: (channel, raw) => peer.handleFrame(channel, raw),
        );
      } on Object catch (_) {
        // 撤销后的连接关闭属于预期路径。
      } finally {
        active.remove(channel);
      }
    });
    addTearDown(() async {
      await subscription.cancel();
      await listener.close();
      await Future.wait<void>([
        for (final channel in active.toList()) channel.close(),
      ]);
      await control.close();
      if (base.existsSync()) await base.delete(recursive: true);
    });
  });

  test('本人全权限设备经真实加密链路提交并收到落盘回执，同编号重发幂等', () async {
    final exchange = PartnerDeviceExchange(client);
    final reply = await exchange.call(
      _connector,
      PartnerDeviceExchange.diagnosticsMethod,
      {'action': 'submit', 'id': _id, 'payload': _payload},
    );
    expect(reply['saved'], isTrue);
    expect(reply['id'], _id);
    expect(reply['session'], client.credential.sessionId);
    expect(calls, ['desktop.diagnostics']);
    final saved = File(
      p.join(
        base.path,
        'LingPartner',
        'diagnostics',
        'phones',
        DesktopDiagnosticsStore.deviceTag(
          session: client.credential.sessionId,
          peerDeviceId: server.credential.peerDeviceId,
        ),
        '$_id.json',
      ),
    );
    expect(await saved.readAsString(), _payload);
    final repeated = await exchange.call(
      _connector,
      PartnerDeviceExchange.diagnosticsMethod,
      {'action': 'submit', 'id': _id, 'payload': _payload},
    );
    expect(repeated['saved'], isTrue);
    expect(calls.length, 2);

    final refused = throwsA(isA<PartnerLinkRefusal>());
    await expectLater(
      exchange.call(_connector, PartnerDeviceExchange.diagnosticsMethod, {
        'action': 'submit',
        'id': _id,
        'payload': '{"v":1,"events":[{"t":1,"area":"app","state":"ok","ms":1,"ref":"","x":1}]}',
      }),
      refused,
    );
    expect(calls.length, 3);
  });

  test('仅凭公开原因码构造任务级关闭对照，不附加不合法的提前量', () {
    const time = TaskTime(plannedStart: '2026-12-30T09:00');
    const off = ReminderOverride(taskId: '1', mode: ReminderMode.off);
    const withOverride = ReminderEvalInput(time: time, override: off);
    const normal = ReminderEvalInput(time: time);
    expect(ReminderEvaluator.decide(withOverride), ReminderDecision.skipOff);
    expect(ReminderEvaluator.triggerAt(withOverride), isNull);
    expect(ReminderEvaluator.decide(normal), ReminderDecision.schedule);
    expect(ReminderEvaluator.triggerAt(normal), isNotNull);
  });

  for (final (scenario, disabled, result, decision) in [
    ('disabled', true, 'ok', DiagnosticCode.reminderOff),
    ('enabled', false, 'ok', DiagnosticCode.scheduled),
    ('denied', false, 'exact-alarm-denied', DiagnosticCode.exactDenied),
  ]) {
    test('提醒从原日志经配对保存到公开附件 $scenario', () async {
      final day = DateTime.now().subtract(const Duration(seconds: 2));
      final db = TaskDatabase(NativeDatabase.memory());
      AppLogger.resetForTesting();
      final log = AppLogger.instance;
      addTearDown(() async {
        AppLogger.resetForTesting();
        await db.close();
      });
      final original = Directory(p.join(base.path, 'original'));
      await log.init(overrideDir: original.path);
      final id = await db
          .into(db.tasks)
          .insert(
            TasksCompanion.insert(
              title: 'SYNTHETIC-PRIVATE-TITLE',
              content: const Value('SYNTHETIC-PRIVATE-NOTE'),
              plannedStart: Value(day.add(const Duration(hours: 2))),
              createdAt: day,
              updatedAt: day,
            ),
          );
      if (disabled) {
        await db
            .into(db.taskReminderOverrides)
            .insert(
              TaskReminderOverridesCompanion.insert(
                taskId: Value(id),
                mode: const Value('off'),
                updatedAt: day,
              ),
            );
      }
      final sink = _Alarm(result);
      final coordinator = ReminderCoordinator(
        taskDatabase: db,
        ledger: OccurrenceLedger(),
        defaultsReader: const AbsentReminderDefaultsReader(),
        logicalDayReader: const AbsentLogicalDaySettingsReader(),
        sink: sink,
      );
      final applied = await coordinator.recomputeAndApply(
        entry: RecomputeEntry.taskChanged,
        now: day,
        persist: (_) async => null,
      );
      expect(sink.requests, disabled ? 0 : 1);
      expect(applied.scheduleErrors.isEmpty, result == 'ok');
      expect(log.recentErrorCount, 0);
      final logFile = File(
        p.join(original.path, 'reminders-${AppLogger.logDateStamp(day)}.log'),
      );
      final raw = await logFile.readAsString();
      expect(
        raw,
        contains(disabled ? 'detail=skip-off' : 'detail=result=$result'),
      );
      final mobile = DiagnosticStore(
        Directory(p.join(base.path, 'diagnostics')),
        windows: false,
        original: LogProjection(log),
      );
      await mobile.prepare();
      final selected = await mobile.read();
      expect(selected.single.code, decision);
      expect(selected.single.state.problem, result != 'ok');
      final box = DiagnosticOutbox(
        mobile,
        session: () async => client.credential.sessionId,
        deliver: ({required session, required id, required payload}) =>
            PartnerDiagnostics.submit(
              client,
              session: session,
              id: id,
              payload: payload,
            ),
      );
      expect(
        await box.enqueue(selected, client.credential.sessionId),
        DeliveryStatus.sent,
      );
      final desktop = DiagnosticStore(
        Directory(p.join(base.path, 'LingPartner', 'diagnostics')),
        windows: true,
      );
      final files = await desktop.phones
          .list(recursive: true)
          .where((f) => f is File && f.path.endsWith('.json'))
          .cast<File>()
          .toList();
      final received = await files.single.readAsString();
      final rows = await desktop.read();
      expect(rows.single.local(), selected.single.local());
      expect(rows.single.code, decision);
      final report = DiagnosticReport.create(
        rows,
        windows: true,
        personal: false,
      );
      final attachment = await report.saveAttachment(base);
      final public = await attachment.readAsString();
      expect(report.summary, contains(decision.label));
      expect(jsonDecode(public)['events'][0]['code'], decision.name);
      for (final val in [
        'SYNTHETIC-PRIVATE',
        'operationId',
        'occurrenceKey',
        'taskId',
      ]) {
        expect(received + public, isNot(contains(val)));
      }
      for (final val in [
        rows.single.ref,
        rows.single.t.toString(),
        'due',
        rows.single.device,
      ]) {
        expect(public + report.summary, isNot(contains(val)));
      }
      final root = Platform.environment['LING_LOG_COMPARISON'];
      if (root != null && root.isNotEmpty) {
        final folder = Directory(p.join(root, scenario));
        await folder.create(recursive: true);
        await logFile.copy(p.join(folder.path, 'phone.log'));
        await files.single.copy(p.join(folder.path, 'desktop.json'));
        await attachment.copy(p.join(folder.path, 'diagnostic.txt'));
        await File(p.join(folder.path, 'summary.txt'))
            .writeAsString(report.summary);
      }
    });
  }

  test('配对链路跨包 250 条完整送达且保留第一步', () async {
    final mobile = DiagnosticStore(
      Directory(p.join(base.path, 'out')),
      windows: false,
    );
    final box = DiagnosticOutbox(
      mobile,
      session: () async => client.credential.sessionId,
      deliver: ({required session, required id, required payload}) =>
          PartnerDiagnostics.submit(
            client,
            session: session,
            id: id,
            payload: payload,
          ),
    );
    final at = DateTime.now().subtract(const Duration(seconds: 2));
    final source = [
      for (var i = 0; i < 250; i++)
        DiagnosticEvent.at(
          at.add(Duration(milliseconds: i)),
          DiagnosticArea.action,
          i == 0 ? DiagnosticState.start : DiagnosticState.ok,
          source: DiagnosticSource.phone,
          step: i,
        ),
    ];
    expect(
      await box.enqueue(source, client.credential.sessionId),
      DeliveryStatus.sent,
    );
    final desktop = DiagnosticStore(
      Directory(p.join(base.path, 'LingPartner', 'diagnostics')),
      windows: true,
    );
    final rows = await desktop.read();
    expect(rows.map((row) => row.local()), source.map((row) => row.local()));
    expect(calls, hasLength(2));
  });

  test('撤销后旧凭据不能继续提交诊断', () async {
    await phone.revoke(account: _account.account, origin: _account.origin);
    await expectLater(
      PartnerDeviceExchange(client).call(
        _connector,
        PartnerDeviceExchange.diagnosticsMethod,
        {'action': 'submit', 'id': _id, 'payload': _payload},
      ),
      refused,
    );
    expect(calls, isEmpty);
  });
}
