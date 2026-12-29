import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../../core/config/dsh_provider_profile.dart';
import '../../core/config/upstream_model_discovery.dart';
import 'desktop_magpie.dart';

import 'package:dsh_remote/dsh_remote.dart' show SecretStore;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' show IOClient;

import '../../core/config/router_model_config.dart';
import '../../core/config/router_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/partner_link/partner_link_account.dart'
    show WindowsPartnerLinkSecretStore;
import '../../router/model_client.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/partner_model_manager.dart';
import '../desktop_preference_widgets.dart';
import '../storage_root.dart' show DesktopChannel;
import '../windows_storage_host.dart' show WindowsStorageHost;

part 'desktop_model_dialog.dart';
part 'desktop_model_book.dart';

/// 窗口和后台按同一渠道独立创建。每轮生成前调用 [client]，不跨轮缓存客户端。
final class DesktopModelAccess {
  DesktopModelAccess.forChannel(DesktopChannel channel)
    : this(channel: channel, secrets: _WindowsSecrets());

  DesktopModelAccess({
    required this.channel,
    required this._secrets,
    this._clientFactory,
  }) : _slot = 'desktop.${channel.name}.companion.model';

  final DesktopChannel channel;
  final String _slot;
  final SecretStore _secrets;
  final http.Client Function()? _clientFactory;

  RouterSettings _settings() =>
      RouterSettings(secretKey: _slot, secrets: _AtomicSecrets(_secrets));

  /// Each turn takes a single snapshot, including the protocol and the credential.
  Future<RouterModelClient?> client() async {
    try {
      final book = await _book();
      final source = book.active;
      if (source == null) return null;
      return _client(book.selected!, source.key, source.api);
    } on Object {
      throw StateError('无法读取这台电脑上的模型设置，请重试。');
    }
  }

  http.Client _http(Uri url, String key) => _ModelHttpClient(
    _clientFactory?.call() ??
        (_loopback(url)
            ? IOClient(HttpClient()..findProxy = (_) => 'DIRECT')
            : http.Client()),
    anonymous: key.isEmpty,
  );

  HttpRouterModelClient _client(
    RouterModelConfig config,
    String key,
    DshProviderApi api, {
    bool probe = false,
  }) => HttpRouterModelClient(
    maxTransientRetries: probe ? 0 : 3,
    baseUrl: config.baseUrl,
    modelId: config.defaultModelId,
    protocol: config.protocol ?? api,
    defaultMaxOutputTokens: config.maxOutputTokens,
    defaultReasoningEffort: config.reasoningEffort,
    supportedEfforts: config.supportedEfforts,
    apiKey: key,
    allowKeylessLoopback: key.isEmpty && _loopback(config.baseUrl),
    clientFactory: () => _http(config.baseUrl, key),
  );

  Future<DesktopMagpieMatch> _matchMagpie(
    Uri url,
    List<RouterModelConfig> models,
  ) async {
    final detected = await DesktopMagpie.discover(channel: channel);
    if (detected == null || detected.baseUrl != url) {
      throw const _ModelProblem('没有确认这台电脑上的 Magpie 服务。');
    }
    return detected.match(models.map((m) => m.defaultModelId));
  }

  Future<ModelValues> localModels(ModelValues request) async {
    final result = await manage(request);
    if (request['action'] != 'read' ||
        result['error'] != null ||
        sourcesOf(result).isNotEmpty) {
      return result;
    }
    final detected = await DesktopMagpie.discover(channel: channel);
    return {
      ...result,
      if (detected != null) 'localMagpie': detected.baseUrl.toString(),
    };
  }

  Future<bool> openManager(BuildContext context) async {
    final detected = await DesktopMagpie.discover(channel: channel);
    if (!context.mounted) return false;
    return PartnerModelManager.open(
      context,
      manage,
      localMagpie: detected?.baseUrl,
    );
  }

  Future<bool> configure(BuildContext context) async =>
      await AppCenterDialog.showBuilder<bool>(
        context,
        builder: (_) => _ModelDialog(this),
      ) ??
      false;
}

bool _loopback(Uri uri) =>
    uri.host == 'localhost' ||
    InternetAddress.tryParse(uri.host)?.isLoopback == true;

bool _validKey(String key) => !RegExp(r'[^\x21-\x7e]').hasMatch(key);

Uri? _baseUrl(String input) {
  final raw = input.trim();
  if (RegExp(r'[\s\\]').hasMatch(raw)) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.host.contains('%') ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.port < 1 ||
      uri.port > 65535 ||
      (uri.scheme != 'https' && !(uri.scheme == 'http' && _loopback(uri)))) {
    return null;
  }
  // 同时接受基础地址和完整的 Chat Completions 地址，通用客户端会拼接后缀。
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  for (final suffix in const ['/chat/completions']) {
    if (path.endsWith(suffix)) {
      return uri.replace(path: path.substring(0, path.length - suffix.length));
    }
  }
  return uri.replace(path: path);
}

/// 复用当前 Windows 用户的 DPAPI 和密文原子替换。系统账号与渠道都参与索引。
final class _WindowsSecrets implements SecretStore {
  late final _store = WindowsPartnerLinkSecretStore.device();
  late final _user = WindowsStorageHost().userId;

  @override
  Future<String?> read(String key) => _store.read('$_user.$key');

  @override
  Future<void> write(String key, String value) =>
      _store.write('$_user.$key', value);

  @override
  Future<void> delete(String key) => _store.delete('$_user.$key');
}

final class _AtomicSecrets implements RouterSecretStore {
  const _AtomicSecrets(this._store);
  final SecretStore _store;

  @override
  Future<String?> read(String key) => _store.read(key);

  @override
  Future<void> write(String key, String plaintext) =>
      _store.write(key, plaintext);

  @override
  Future<void> delete(String key) => _store.delete(key);
}

final class _ModelHttpClient extends http.BaseClient {
  _ModelHttpClient(this._inner, {required this.anonymous});
  final http.Client _inner;
  final bool anonymous;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.followRedirects = false;
    if (anonymous) {
      request.headers.remove(HttpHeaders.authorizationHeader);
      request.headers.remove('x-api-key');
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
