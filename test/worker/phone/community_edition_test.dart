import 'package:dshpartner/app/settings/settings_index.dart';
import 'package:dshpartner/app/settings/pages/settings_diagnostics_page.dart';
import 'package:dshpartner/app/update_panel.dart';
import 'package:dshpartner/devtest/automation_keys.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dshpartner/services/app_update_service.dart';
import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'package:dshpartner/core/config/model_catalog_controller.dart';
import 'package:dshpartner/core/config/router_model_config.dart';
import 'package:dshpartner/core/config/router_secret_store.dart';
import 'package:dshpartner/core/config/router_settings.dart';
import 'package:dshpartner/core/config/upstream_model_discovery.dart';
import 'package:dshpartner/core/logging/log_storage.dart';
import 'package:dshpartner/worker/phone/intercept_rules.dart';
import 'package:dshpartner/worker/phone/mail_accounts.dart';
import 'package:dshpartner/worker/phone/notification_hub.dart';
import 'package:dshpartner/worker/phone/phone_carrier.dart';
import 'package:dshpartner/worker/phone/phone_tool_families.dart';
import 'package:dshpartner/worker/phone/phone_tool_registry.dart';
import 'package:flutter_test/flutter_test.dart';

/// 空账号库：注册表构造只需要一个 MailAccountStore，不碰网络。
class _EmptyAccounts implements MailAccountStore {
  @override
  Future<List<MailAccountRecord>> list() async => const <MailAccountRecord>[];

  @override
  Future<MailAccountRecord?> byId(String accountId) async => null;

  @override
  Future<MailAccountRecord?> defaultAccount() async => null;

  @override
  Future<void> save(MailAccountRecord record, {String? password}) async {}

  @override
  Future<void> remove(String accountId) async {}

  @override
  Future<String?> password(String accountId) async => null;
}

/// 记录模型请求的客户端：只关心「这次请求带没带 log_upload 的 schema」。
PhoneToolRegistry _build() {
  final InterceptRuleStore rules = InMemoryInterceptRuleStore();
  return buildPhoneToolRegistry(
    carrier: const AbsentPhoneCarrier(),
    rules: rules,
    hub: PhoneNotificationHub(rules: rules),
    accounts: _EmptyAccounts(),
  );
}

void main() {
  EditionPorts.install();
  testWidgets('社区版仅保留本机日志和版本信息', (tester) async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(appName:'Test',packageName:'com.dshpartner.dshpartner.community',
      version:'1.0.0',buildNumber:'1',buildSignature:'');
    await tester.pumpWidget(const MaterialApp(home:Scaffold(body:SettingsDiagnosticsPage())));
    await tester.pump();
    expect(find.byKey(AutomationKeys.settingsDiagnosticsUploadLogs),findsNothing);
    expect(find.byType(UpdatePanel),findsNothing);
    expect(find.byKey(AutomationKeys.settingsDiagnosticsLogsToggle),findsNothing);
    expect(find.text('仅保存在本机'),findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('settings.diagnosticCenter')));
    await tester.pumpAndSettle();
    expect(find.byKey(AutomationKeys.settingsDiagnosticsLogsToggle),findsOneWidget);
    expect(find.byKey(AutomationKeys.settingsDiagnosticsUploadLogs),findsNothing);
    expect(find.text('个人归档'),findsNothing);
  });


  test('社区版刷新只读取手填模型，个人目录入口不可用', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = RouterSettings(secrets: InMemorySecretStore());
    final url = Uri.parse('https://manual.example.invalid/v1');
    final manual = RouterModelConfig(
      providerDisplayName: '手填',
      baseUrl: url,
      defaultModelId: 'sample',
    );
    expect(await settings.saveManual(manual, 'fixture-manual'), isTrue);
    var loads = 0;
    var calls = 0;
    final controller = ModelCatalogController(
      settings: settings,
      catalogLoader: () async {
        loads++;
        return null;
      },
      discoverer:
          ({
            required Uri baseUrl,
            required String apiKey,
            String protocol = 'openai-completions',
          }) async {
            calls++;
            expect(baseUrl, url);
            expect(apiKey, 'fixture-manual');
            expect(protocol, 'openai-completions');
            return const UpstreamDiscoveryResult(ok: true);
          },
    );
    addTearDown(controller.dispose);
    await controller.hydrateFromCache();
    await controller.refreshChannel('owner');
    expect(calls, 0);
    await controller.refreshAll();
    expect(calls, 1);
    expect(loads, 0);
    expect(controller.channels.keys, ['manual']);
    final old = RouterSettings.changeRevision.value;
    final selected = manual.copyWith(defaultModelId: 'other');
    expect(await settings.selectManualModel(selected, old), isTrue);
    expect(await settings.selectManualModel(manual, old), isFalse);
    final source = await settings.readModelSource();
    expect(source.route, isNull);
    expect(source.config!.defaultModelId, 'other');
    expect(source.apiKey, 'fixture-manual');
    expect(
      await settings.selectManualModel(
        manual.copyWith(
          baseUrl: Uri.parse('https://manual.example.invalid/proxy/v1'),
        ),
        RouterSettings.changeRevision.value,
      ),
      isFalse,
    );
    expect((await settings.readModelAccess()).config!.baseUrl, url);
  });

  test('Community cannot expose or resolve the personal diagnostic tool', () {
    final registry = _build();
    expect(registry.contains('log_upload'), isFalse);
    expect(registry.tool('log_upload'), isNull);
    expect(PhoneToolFamilies.all, isNot(contains('log')));
    // 44 个工具里社区版去掉个人版专属的 `log_upload`，剩 43 个。
    expect(PhoneToolNames.all, hasLength(43));
    expect(validatePhoneRegistry(registry), isEmpty);
    expect(EditionPorts.owner, isNull);
    expect(LogStorage.prefersPublicDirectory, isFalse);
    expect(() => bindLogStorageEdition(() => true), throwsStateError);
    expect(LogStorage.prefersPublicDirectory, isFalse);
    expect(() => EditionPorts.install(), throwsStateError);
  });

  test(
    'Community retains normal settings but cannot deep-link to owner tools',
    () {
      expect(SettingsPageId.tryParse('devTools'), isNull);
      expect(SettingsPageId.tryParse('models'), SettingsPageId.models);
      expect(
        SettingsPageId.tryParse('diagnostics'),
        SettingsPageId.diagnostics,
      );
      expect(
        SettingsGroup.appAndSystem.pages,
        isNot(contains(SettingsPageId.devTools)),
      );
    },
  );

  test('Community rejects old and mismatched feeds', () {
    expect(kUpdateManifestUrl, isEmpty);
    expect(matchesInstalledEdition({}), isFalse);
    expect(
      matchesInstalledEdition({
        'edition': 'owner',
        'applicationId': 'com.dshpartner.dshpartner',
      }),
      isFalse,
    );
    expect(
      matchesInstalledEdition({
        'edition': 'community',
        'applicationId': 'com.dshpartner.dshpartner',
      }),
      isFalse,
    );
    expect(
      matchesInstalledEdition({
        'edition': 'community',
        'applicationId': 'com.dshpartner.dshpartner.community',
      }),
      isTrue,
    );
  });
}
