// Community uses only these contracts. Only main_owner imports implementations.
import 'dart:async';

import 'package:flutter/services.dart' show appFlavor;
import 'package:flutter/widgets.dart' show Widget;

import '../core/config/router_model_config.dart';
import '../core/config/router_settings.dart';
import '../core/config/upstream_model_discovery.dart';
import '../core/logging/log_storage.dart' show bindLogStorageEdition;
import '../worker/local/local_tool.dart';

typedef UpstreamModelsDiscoverer = Future<UpstreamDiscoveryResult> Function({
  required Uri baseUrl,
  required String apiKey,
  String protocol,
});

abstract interface class ModelChannel {
  String get route;
  String get name;
  String get baseUrl;
  List<String> get models;
}

abstract interface class ModelCatalog {
  List<ModelChannel> get providers;
}

typedef RoutineProbe = Future<Map<String, Object?>> Function({
  String? routineId,
  int? advanceSeconds,
  Map<String, Object?>? create,
});
typedef InspectorProbe = Future<Map<String, Object?>> Function(String, String?);

abstract interface class OwnerPorts {
  Widget devTools();
  Widget uploadCard();
  Widget logStorageControl({
    required bool shared,
    required Future<void> Function() onReturn,
  });
  List<LocalTool> diagnosticTools();
  Future<ModelCatalog?> loadCatalog();
  String get catalogScope;

  /// 只允许已领取的渠道访问自己的地址。授权失效时不发出请求。
  Future<UpstreamDiscoveryResult?> discoverChannel({
    required String route,
    required Uri baseUrl,
    required UpstreamModelsDiscoverer discoverer,
  });
  void profileChanged();
  Future<String?> applyChannel({
    required RouterSettings settings,
    required UpstreamModelsDiscoverer? discoverer,
    required ModelCatalog? catalog,
    required String route,
    required String modelId,
    String? effort,
  });
  Future<({RouterModelConfig? config, String? apiKey, String? route})>
  fallbackModel({
    String? route,
    RouterModelConfig? selection,
    bool recoverReference = false,
  });
  Widget profileActions({
    required bool busy,
    required Future<void> Function() onChanged,
  });
  Future<String?> fallbackVoiceKey();
  void bindDiagnostics();
  ZoneSpecification? printZone();
  void bindDebug();
  Future<void> startDebug();
  void setRoutineProbe(RoutineProbe probe);
  void setInspectorProbe(InspectorProbe probe);
}

abstract final class EditionPorts {
  static OwnerPorts? _owner;
  static OwnerPorts? get owner => _owner;
  static bool get personal => _owner != null;
  static bool _installed = false;

  static void install({OwnerPorts? personalPorts}) {
    if (_installed) throw StateError('Edition already installed');
    final flavor = appFlavor?.toLowerCase();
    final expected = personalPorts == null ? 'community' : 'owner';
    if (flavor != null &&
        flavor != '${expected}arm64' &&
        flavor != '${expected}x64') {
      throw StateError('Entry point does not match Android edition');
    }
    bindLogStorageEdition(() => personal);
    _owner = personalPorts;
    _installed = true;
  }
}
