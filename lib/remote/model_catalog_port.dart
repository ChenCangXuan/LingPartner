/// T12 的宿主侧模型目录读取口：`list_worker_models` 的数据来源。
///
/// 抽象为什么放在 lib/remote 而不是 lib/router/tools：生产实现要读宿主 Harness
/// 的模型目录，只有 lib/remote 允许引 `dsh_client`；工具层
/// （lib/router/tools/model_tools.dart）只依赖这个抽象、不引那个包，于是
/// 「工具面不 import 那个包」由依赖方向本身保证，不靠自觉。反向的
/// lib/router -> lib/remote 是允许的（先例：lib/router/tools/worker_assignment_port.dart
/// 引 lib/remote/host_link.dart）；反过来 lib/remote 一律不引 lib/router（06 §6.1 的分工）。
///
/// 本文件只做形状搬运：把宿主返回的模型目录摊平成 JSON 安全的键值投影
/// （providers / routableProviders / failures）。available、reason 与
/// cooldownUntil 三项一律在工具层派生——适配层不判断可用性，也不自建连接链
/// （连接归 host_link 与 remote_session_port，这里只借一个「取 client 的函数」）。
library;

import 'package:dsh_client/dsh_client.dart'
    show
        DshClient,
        DshConnectionState,
        ModelCatalog,
        ModelInfo,
        ProviderGroup,
        ReasoningEffort;

/// 宿主侧模型目录的读取口。
///
/// 返回 JSON 安全的键值投影而不是 `dsh_client` 的类型：工具结果要能直接进模型
/// 上下文，工具层也不该看见 vendored 包的类型。键名与工具层一致：
///
///     {
///       providers: [{id, name, models: [{id, name, description,
///                    defaultEffort, reasoningEfforts: [{id, name, description}]}]}],
///       routableProviders: [providerId],
///       failures: [{provider, name, message}]
///     }
abstract class ModelCatalogPort {
  Future<Map<String, Object?>> readCatalog();
}

/// 生产实现：从已连上的宿主读 `session/modelCatalog`。
///
/// 持「取 client 的函数」而不是 client 快照：启动期还没连上、后续连上的时候
/// 同一个实例仍然可用（与 RemoteSessionPort 同一取舍）。
///
/// 没连上时抛 [StateError]：这是装配层的缺陷（真端口只该在连上之后注入），
/// 不伪装成空目录——空目录会被读成「宿主没有任何模型」。
final class RemoteModelCatalogPort implements ModelCatalogPort {
  RemoteModelCatalogPort({required DshClient? Function() clientProvider})
      // 公开参数名必须保留：装配层按 clientProvider 传，不能改成私有初始化形参。
      // ignore: prefer_initializing_formals
      : _clientProvider = clientProvider;

  final DshClient? Function() _clientProvider;

  @override
  Future<Map<String, Object?>> readCatalog() async {
    final DshClient? client = _clientProvider();
    if (client == null || client.mux.state != DshConnectionState.connected) {
      throw StateError('model_catalog_not_connected');
    }
    final ModelCatalog catalog = await client.listModels();
    return <String, Object?>{
      'providers': <Object?>[
        for (final ProviderGroup group in catalog.groups) _group(group),
      ],
      'routableProviders': <Object?>[...catalog.routableProviders],
      'failures': <Object?>[
        for (final ({String provider, String name, String message}) failure
            in catalog.failures)
          <String, Object?>{
            'provider': failure.provider,
            'name': failure.name,
            'message': failure.message,
          },
      ],
    };
  }
}

/// 把一个 provider 分组摊平（models 保持宿主顺序）。
Map<String, Object?> _group(ProviderGroup group) => <String, Object?>{
      'id': group.id,
      'name': group.name,
      'models': <Object?>[
        for (final ModelInfo model in group.models) _model(model),
      ],
    };

/// 把一个模型摊平（description 与 defaultEffort 允许缺失，原样搬 null）。
Map<String, Object?> _model(ModelInfo model) => <String, Object?>{
      'id': model.id,
      'name': model.name,
      'description': model.description,
      'defaultEffort': model.defaultEffort,
      'reasoningEfforts': <Object?>[
        for (final ReasoningEffort effort in model.efforts)
          <String, Object?>{
            'id': effort.id,
            'name': effort.name,
            'description': effort.description,
          },
      ],
    };
