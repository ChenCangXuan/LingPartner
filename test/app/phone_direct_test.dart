import 'dart:convert';
import 'dart:io';

import 'package:dshpartner/app/settings/pages/settings_models_page.dart';
import 'package:dshpartner/core/diagnostics/diagnostic_event.dart';
import 'package:dshpartner/core/diagnostics/log_projection.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/router/model_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:dshpartner/app/settings/pages/mobile_provider_sheet.dart';
import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'package:dshpartner/core/config/router_model_config.dart';
import 'package:dshpartner/core/config/router_secret_store.dart';
import 'package:dshpartner/core/config/router_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/primary_phone_test_view.dart';
import '../support/partner_delivery_capture.dart';

void main() {
  EditionPorts.install();
  late RouterSettings settings;
  final model = RouterModelConfig(
    providerDisplayName: '云端服务',
    baseUrl: Uri.parse('https://model.example.invalid/v1'),
    defaultModelId: 'Cloud Chat',
  );
  final second = model.copyWith(defaultModelId: 'Cloud Lite');
  PhoneOption row(RouterModelConfig config) =>
      (session: 'paired', source: 'studio', revision: 1, config: config);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    settings = RouterSettings(secrets: InMemorySecretStore());
  });
  test('同一服务地址启停和换模型都保留原连接，不接受不安全地址', () async {
    expect(await settings.saveManual(model, 'manual'), isTrue);
    expect(await settings.setPhoneDirect(model, 'phone'), isTrue);
    expect(await settings.readApiKey(), 'phone');
    expect(await settings.readUserApiKey(), 'manual');
    expect(await settings.setPhoneDirect(second, 'updated'), isTrue);
    expect((await settings.readModelSource()).route, RouterSettings.phoneRoute);
    expect((await settings.readConfig())?.defaultModelId, 'Cloud Lite');
    for (final url in [
      'http://site.invalid',
      'https://user@site.invalid',
      'https://site.invalid/?private',
      'https://localhost',
    ]) {
      expect(
        await settings.setPhoneDirect(
          model.copyWith(baseUrl: Uri.parse(url)),
          'rejected',
        ),
        isFalse,
      );
    }
    expect(await settings.clearPhoneDirect(), isTrue);
    expect(await settings.readApiKey(), 'manual');
    expect(await settings.readConfig(), model);
  });
  test('两次请求都成功时可区分当前选择和错误沿用旧模型，报告不含名称或请求', () async {
    final dir = await Directory.systemTemp.createTemp('model-choice-');
    AppLogger.resetForTesting();
    final log = AppLogger.instance;
    addTearDown(() async {
      AppLogger.resetForTesting();
      await dir.delete(recursive: true);
    });
    await log.init(overrideDir: dir.path);
    expect(await settings.saveManual(model, 'fake'), isTrue);
    expect(await settings.saveManual(second, 'fake'), isTrue);
    final access = await settings.readModelAccess();
    expect(access.config, second);
    final sent = <String>[];
    final mock = MockClient((request) async {
      sent.add(jsonDecode(request.body)['model'] as String);
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'synthetic'},
              'finish_reason': 'stop',
            },
          ],
          'usage': {'prompt_tokens': 2, 'completion_tokens': 1},
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    for (final route in [second, model]) {
      final client = HttpRouterModelClient(
        baseUrl: route.baseUrl,
        modelId: route.defaultModelId,
        apiKey: 'fake',
        configRevision: RouterSettings.changeRevision.value,
        client: mock,
      );
      await client.complete(
        ModelRequest(messages: [const ModelMessage.user('SYNTHETIC-SECRET')]),
      );
    }
    expect(sent, [second.defaultModelId, model.defaultModelId]);
    final rows = <DiagnosticEvent>[];
    await LogProjection(log).load(
      DateTime.now().subtract(const Duration(minutes: 1)),
      DateTime.now(),
      rows.add,
    );
    expect(
      rows
          .where((e) => e.area == DiagnosticArea.modelChoice)
          .map((e) => e.code),
      [
        DiagnosticCode.modelSaved,
        DiagnosticCode.modelSaved,
        DiagnosticCode.modelMatch,
        DiagnosticCode.modelMismatch,
      ],
    );
    final report = DiagnosticReport.create(
      rows,
      windows: false,
      personal: false,
    );
    for (final sensitive in [
      'fake',
      'SYNTHETIC-SECRET',
      model.baseUrl.host,
      model.defaultModelId,
      second.defaultModelId,
    ]) {
      expect(report.attachment + report.summary, isNot(contains(sensitive)));
    }
  });
  Future<void> shot(WidgetTester t, String name) async {
    if (PartnerDeliveryCapture.enabled) expect(rootBundle, isNotNull);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await PartnerDeliveryCapture.take(t, name, pixelRatio: 1.5);
  }

  testWidgets('直接调用目录可选、取消不写，保存后可以离线停用恢复', (t) async {
    usePrimaryPhoneTestView(t);
    var online = true;
    await PartnerDeliveryCapture.mount(
      t,
      Scaffold(
        body: SettingsModelsPage(
          settings: settings,
          phoneOptions: () async => online ? [row(model), row(second)] : [],
        ),
      ),
    );
    final entry = find.byKey(const ValueKey('settings.mobileProvider.entry'));
    await shot(t, 'models');
    await t.tap(entry);
    await shot(t, 'models-select');
    await t.tap(find.text('Cloud Chat'));
    await shot(t, 'models-key');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(await settings.readApiKey(), isNull);
    await t.tap(entry);
    await t.pumpAndSettle();
    await t.tap(find.text('Cloud Chat'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).last, 'phone-demo');
    await t.pump();
    await t.tap(find.text('保存并启用直连'));
    await t.pumpAndSettle();
    expect(await settings.readApiKey(), 'phone-demo');
    await shot(t, 'models-active');
    online = false;
    await t.tap(entry);
    await shot(t, 'models-offline');
    await t.tap(find.text('停用并恢复原连接'));
    await t.pumpAndSettle();
    expect(await settings.readApiKey(), isNull);
  });
  testWidgets('保存前目录已换设备则拒绝写入', (t) async {
    usePrimaryPhoneTestView(t);
    var count = 0;
    await PartnerDeliveryCapture.mount(
      t,
      Scaffold(
        body: SettingsModelsPage(
          settings: settings,
          phoneOptions: () async => ++count == 1 ? [row(model)] : [],
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('settings.mobileProvider.entry')));
    await t.pumpAndSettle();
    await t.tap(find.text('Cloud Chat'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).last, 'temporary');
    await t.pump();
    await t.tap(find.text('保存并启用直连'));
    await t.pumpAndSettle();
    expect(await settings.readApiKey(), isNull);
    expect(find.textContaining('配对或目录已更新'), findsOneWidget);
  });
}
