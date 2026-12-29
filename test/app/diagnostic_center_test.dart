import 'dart:io';

import 'package:dshpartner/app/settings/pages/settings_diagnostics_page.dart';
import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_event.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_outbox.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_store.dart';
import 'package:dshpartner/desktop/desktop_settings.dart';
import 'package:dshpartner/widgets/diagnostics/diagnostic_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/primary_phone_test_view.dart';
import '../support/partner_delivery_capture.dart';

class _SampleStore extends DiagnosticStore {
  _SampleStore(bool desktop) : super(Directory('unused'), windows: desktop);
  @override
  Future<List<DiagnosticEvent>> read({
    Duration window = const Duration(minutes: 10),
  }) async {
    final at = DateTime(2026, 12, 29, 10, 20);
    return [
      for (final (delta, area, state, device) in [
        (0, DiagnosticArea.task, DiagnosticState.start, DiagnosticSource.phone),
        (
          1,
          DiagnosticArea.task,
          DiagnosticState.start,
          DiagnosticSource.desktop,
        ),
        (2, DiagnosticArea.model, DiagnosticState.ok, DiagnosticSource.desktop),
        (
          3,
          DiagnosticArea.network,
          DiagnosticState.offline,
          DiagnosticSource.phone,
        ),
        (
          5,
          DiagnosticArea.network,
          DiagnosticState.retry,
          DiagnosticSource.phone,
        ),
        (
          30,
          DiagnosticArea.task,
          DiagnosticState.timeout,
          DiagnosticSource.phone,
        ),
      ])
        if (windows || device == DiagnosticSource.phone)
          DiagnosticEvent.at(
            at.add(Duration(seconds: delta)),
            area,
            state,
            source: device,
            operation: 'synthetic',
            elapsed: delta * 90,
          ),
    ];
  }
}

class _InspectionStore extends DiagnosticStore {
  _InspectionStore() : super(Directory('unused'), windows: false);
  final rows = <DiagnosticEvent>[
    DiagnosticEvent.at(
      DateTime(2026, 12, 29, 10),
      DiagnosticArea.app,
      DiagnosticState.start,
      source: DiagnosticSource.phone,
    ),
    DiagnosticEvent.at(
      DateTime(2026, 12, 29, 10, 1),
      DiagnosticArea.reminder,
      DiagnosticState.skipped,
      source: DiagnosticSource.phone,
      code: DiagnosticCode.reminderOff,
      entry: DiagnosticEntry.taskChanged,
      operation: 'sample',
    ),
  ];
  @override
  Future<List<DiagnosticEvent>> read({
    Duration window = const Duration(minutes: 10),
  }) async => List.of(rows);
  @override
  Future<void> mark() async {
    rows.add(
      DiagnosticEvent.at(
        DateTime(2026, 12, 29, 10, 2),
        DiagnosticArea.marker,
        DiagnosticState.marked,
        source: DiagnosticSource.phone,
        code: DiagnosticCode.manualMark,
      ),
    );
  }
}

class _CaptureQueue extends DiagnosticOutbox {
  _CaptureQueue(super.store)
    : super(
        session: () async => 'test',
        target: () async => (session: 'test', label: '配对电脑 · 682914'),
        deliver: ({required session, required id, required payload}) async =>
            fail('no network'),
      );
  final sent = <DiagnosticEvent>[];
  @override
  Future<DeliveryStatus> enqueue(
    List<DiagnosticEvent> selected,
    String approvedSession,
  ) async {
    expect(approvedSession, 'test');
    sent.addAll(selected);
    return DeliveryStatus.sent;
  }
}

void main() {
  EditionPorts.install();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Test',
      packageName: 'com.dshpartner.dshpartner.community',
      version: '2.32.0',
      buildNumber: '139',
      buildSignature: '',
    );
  });
  Future<void> capture(
    WidgetTester tester,
    String name, {
    bool desktop = false,
  }) async {
    // The production capture helper loads the real fonts through rootBundle.
    if (PartnerDeliveryCapture.enabled) expect(rootBundle, isNotNull);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await PartnerDeliveryCapture.take(
      tester,
      name,
      pixelRatio: desktop ? 1 : 1.5,
    );
  }

  testWidgets('全程无异常也能标记、搜索和发送，发送时重新读入新增记录', (tester) async {
    usePrimaryPhoneTestView(tester);
    final store = _InspectionStore();
    final queue = _CaptureQueue(store);
    await PartnerDeliveryCapture.mount(
      tester,
      DiagnosticPage(windows: false, outbox: queue),
    );
    await capture(tester, 'phone-reminder');
    expect(find.text('提醒已关闭，跳过排程'), findsOneWidget);
    await tester.tap(find.text('标记此刻'));
    await capture(tester, 'phone-marked');
    expect(store.rows.last.state, DiagnosticState.marked);
    await tester.tap(find.text('只看异常'));
    await tester.pumpAndSettle();
    expect(find.text('提醒已关闭，跳过排程'), findsNothing);
    store.rows.add(
      DiagnosticEvent.at(
        DateTime(2026, 12, 29, 10, 3),
        DiagnosticArea.action,
        DiagnosticState.ok,
        source: DiagnosticSource.phone,
      ),
    );
    await tester.tap(find.text('发到我的电脑'));
    await capture(tester, 'phone-delivered');
    expect(queue.sent, orderedEquals(store.rows));
    await tester.tap(find.text('只看异常'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '关闭');
    await tester.pumpAndSettle();
    expect(find.text('提醒已关闭，跳过排程'), findsOneWidget);
    expect(find.text('应用运行'), findsNothing);
    await tester.ensureVisible(find.text('预览公开报告'));
    await tester.tap(find.text('预览公开报告'));
    await capture(tester, 'phone-reminder-report');
    expect(find.textContaining('手机 4 条'), findsOneWidget);
  });

  testWidgets('从手机日志与更新查看、筛选、预览和返回，操作不自动外发', (tester) async {
    usePrimaryPhoneTestView(tester);
    DiagnosticOutbox.mobile = DiagnosticOutbox(
      _SampleStore(false),
      session: () async => 'paired',
      deliver: ({required session, required id, required payload}) async =>
          fail('unexpected delivery'),
    );
    addTearDown(() {
      DiagnosticOutbox.mobile = null;
    });
    await PartnerDeliveryCapture.mount(
      tester,
      const Scaffold(body: SettingsDiagnosticsPage()),
    );
    final fixture = await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('log-display-');
      AppLogger.resetForTesting();
      await AppLogger.instance.init(overrideDir: temp.path);
      return temp;
    });
    addTearDown(() async {
      AppLogger.resetForTesting();
      await fixture?.delete(recursive: true);
    });
    await capture(tester, 'phone-settings');
    expect(find.text('运行日志'), findsOneWidget);
    expect(find.text('存储、清理与诊断信息'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('settings.diagnosticCenter')));
    await capture(tester, 'phone-diagnostics');
    await tester.ensureVisible(find.text('存储、清理与诊断信息'));
    await tester.tap(find.text('存储、清理与诊断信息'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('存储、清理与诊断信息'));
    await capture(tester, 'phone-log-storage');
    expect(find.text('授权保存到公共目录'), findsNothing);
    expect(find.text('查看系统权限'), findsNothing);
    expect(find.textContaining('应用私有目录'), findsOneWidget);
    expect(find.text('标记此刻（仅本机）'), findsNothing);
    expect(find.text('标记此刻'), findsOneWidget);
    final clear = find.text('清除当前目录的运行日志和标记');
    await tester.ensureVisible(clear);
    await tester.tap(clear);
    await capture(tester, 'phone-clear-confirm');
    expect(find.text('清除运行日志和标记？'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('存储、清理与诊断信息'));
    await tester.tap(find.text('存储、清理与诊断信息'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('只看异常'));
    expect(find.text('发到我的电脑'), findsOneWidget);
    await tester.tap(find.text('只看异常'));
    await tester.pumpAndSettle();
    expect(find.text('重试'), findsNothing);
    await tester.ensureVisible(find.text('预览公开报告'));
    await tester.tap(find.text('预览公开报告'));
    await capture(tester, 'phone-preview');
    await tester.ensureVisible(find.text('查看附件全文'));
    await tester.tap(find.text('查看附件全文'));
    await tester.pumpAndSettle();
    expect(find.textContaining('"offset"'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('发到我的电脑'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('日志与更新'), findsOneWidget);
  });

  testWidgets('桌面设备与配合入口、双端时间线及公开报告', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(tester.view.reset);
    void idle() {}
    await PartnerDeliveryCapture.mount(
      tester,
      Scaffold(
        body: DesktopSettings(
          onStop: idle,
          onPair: idle,
          onExecution: idle,
          onStorage: idle,
          onModel: idle,
          manageProviders: true,
          onTodoSettings: idle,
          onPhoneSchedules: idle,
          appearance: const ListTile(title: Text('外观')),
        ),
      ),
    );
    await capture(tester, 'windows-settings', desktop: true);
    final link = find.byKey(const ValueKey('desktop.diagnosticCenter'));
    await tester.ensureVisible(link);
    await tester.tap(link);
    await tester.pumpAndSettle();
    expect(find.byType(DiagnosticPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await PartnerDeliveryCapture.mount(
      tester,
      DiagnosticPage(windows: true, store: _SampleStore(true)),
    );
    await capture(tester, 'windows-diagnostics', desktop: true);
    expect(find.text('电脑 · 模型调用'), findsOneWidget);
    await tester.tap(find.text('预览公开报告'));
    await capture(tester, 'windows-preview', desktop: true);
    expect(find.text('保存附件'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('手机'));
    await tester.pumpAndSettle();
    expect(find.text('电脑 · 模型调用'), findsNothing);
  });
  testWidgets('重开时让本人决定是否继续原批次发送', (tester) async {
    usePrimaryPhoneTestView(tester);
    final queue = DiagnosticOutbox(
      _SampleStore(false),
      session: () async => 'paired',
      deliver: ({required session, required id, required payload}) async =>
          fail('unexpected'),
    )..status = DeliveryStatus.awaitingConfirmation;
    await PartnerDeliveryCapture.mount(
      tester,
      DiagnosticPage(windows: false, outbox: queue),
    );
    await capture(tester, 'phone-resume');
    expect(find.text('继续发送'), findsOneWidget);
    expect(find.text('取消发送'), findsOneWidget);
    expect(find.text('发到我的电脑'), findsNothing);
  });

  testWidgets('电脑选择一部手机，切换后只看对应异常', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 860);
    addTearDown(tester.view.reset);
    final rows = await _SampleStore(true).read();
    await PartnerDeliveryCapture.mount(
      tester,
      DiagnosticPage(
        windows: true,
        store: _SampleStore(true),
        load: (_) async => [
          for (final row in rows)
            row.source == DiagnosticSource.desktop
                ? row
                : row.forDevice(
                    row.state == DiagnosticState.timeout ? 'first' : 'second',
                  ),
        ],
      ),
    );
    await capture(tester, 'windows-multi', desktop: true);
    expect(find.text('超时'), findsOneWidget);
    expect(find.text('未连接'), findsNothing);
    await tester.tap(find.text('手机 2'));
    await tester.pumpAndSettle();
    expect(find.text('超时'), findsNothing);
    expect(find.text('未连接'), findsOneWidget);
  });

  testWidgets('未配对窄屏也能复制摘要', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    await PartnerDeliveryCapture.mount(
      tester,
      DiagnosticPage(windows: false, load: (_) async => []),
    );
    await capture(tester, 'phone-empty');
    expect(find.text('发到我的电脑'), findsNothing);
    await tester.tap(find.text('预览公开报告'));
    await tester.pumpAndSettle();
    expect(find.text('复制摘要'), findsOneWidget);
    expect(find.text('分享附件'), findsNothing);
  });
}
