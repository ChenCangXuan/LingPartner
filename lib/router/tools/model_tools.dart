/// T12 宿主侧模型目录（契约 docs/spec/06-工具面.md §6.2.5）。
///
/// 一件只读工具：list_worker_models——列出宿主已注册的 provider、每个 provider
/// 下的模型与推理档位，并标注可用性。它不切模型、不读凭据、不做健康探测
/// （那是宿主的事），只把目录照搬给模型看。
///
/// 三处不能含混的形状：
///
/// 1. available 只看 routableProviders，不看 groups 是否存在。宿主会把暂无凭据
///    的 provider 也列进目录；「列出来」与「能路由」是两件事，只有后者算可用。
/// 2. reason 三级顺序：可用则整个键不出现；不可用优先原样透传宿主 failures 里
///    同 provider 的 message（不加工、多条取第一条）；宿主没说才退到稳定码
///    kModelReasonNotRoutable。模型看到的「为什么不可用」必须是宿主说的原话，
///    本层不替宿主编原因。
/// 3. cooldownUntil 键必须在，没观察时为 null。值来自**本机**的 429 观察
///    （`lib/router/model_cooldown_store.dart`）——宿主不广播冷却，只有本机
///    自己吃到限流才知道，所以这里只如实转述，绝不拿 failures 反推、也不把
///    available=false 一律当冷却中。键缺省会被读成「永不过载」，键在而值为
///    null 才是「没观察到」。
///
/// 端口抽象在 lib/remote/model_catalog_port.dart（那里可以引 dsh_client），本文件
/// 只 import 它：「工具面不 import 那个包」由依赖方向保证，不靠自觉。
library;

import '../../remote/model_catalog_port.dart';
import '../model_cooldown_store.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// 未接端口时的缺席实现：一律回 no_port:T12。
///
/// 不回空目录：空目录会被读成「宿主没有任何模型」，而事实是「这一侧没接上」。
final class AbsentModelCatalogPort implements ModelCatalogPort {
  const AbsentModelCatalogPort();

  Never _absent() => throw const DomainFailure('no_port:T12');

  @override
  Future<DomainRecord> readCatalog() => _absent();
}

/// T12 的工具名（稳定，改名即破坏历史 transcript 的兼容性）。
abstract final class ModelToolNames {
  static const String listWorkerModels = 'list_worker_models';
}

/// 不可路由且宿主没给原因时的稳定原因码。
///
/// 与宿主的失败 message 分开：一个是本层的判定，一个是宿主的原话，混用会让
/// 「宿主拒绝」与「本工程认为它不可用」变得不可分辨。
const String kModelReasonNotRoutable = 'provider_not_routable';

/// 构建 T12 族。
///
/// 端口可缺省：装配层没注入时自动装 [AbsentModelCatalogPort]，调用即回
/// no_port:T12，而不是让整张注册表起不来（与 buildTimeTools 同一取舍）。
/// [cooldowns] 是**与 `HttpRouterModelClient` 共用的那一个**冷却表实例：
/// 客户端吃 429 时写它、这里读它，两处看到同一张表才谈得上「如实」。
/// 省略即「这一侧没有观察源」，每个模型的 `cooldownUntil` 恒为 null（键仍在）。
List<RouterTool> buildModelTools({
  ModelCatalogPort? port,
  ModelCooldownStore? cooldowns,
}) {
  final ModelCatalogPort p = port ?? const AbsentModelCatalogPort();
  return <RouterTool>[
    FnRouterTool(
      spec: ToolSpec(
        name: ModelToolNames.listWorkerModels,
        family: RouterToolFamilies.model,
        description:
            '列出宿主侧已注册的模型 provider 与各 provider 下的模型、推理档位与可用性。'
            '派活需要指定 model 或遇到 model_not_found / model_ambiguous 时，先调用本工具核对最新精确模型 ID。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'provider': param('string', '已注册 provider id；省略表示全部'),
            'includeEffort': param('boolean', '是否返回推理档位，默认 true'),
          },
          required: const <String>[],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String? provider = ToolArgs.optString(args, 'provider');
        final bool includeEffort =
            ToolArgs.optBool(args, 'includeEffort', true);
        // 端口没接上（生产实现只在连上宿主后才拿得到目录）时要回契约闭集里的
        // `no_port:T12`，不能把传输层抛的 StateError 漏出去——那会一路冒到
        // 注册表兜底，模型看到的是 `tool_error:StateError`，既不在 §6.2.9 的
        // 失败码闭集里，也没告诉它「这一侧没接上」。
        //
        // 翻译只能放在这一侧：`lib/remote` 不许 import 工具层，抛不出
        // [DomainFailure]；工具层也不许 import 那个包去认它的异常类型，所以按
        // 「端口读不到目录」这一语义收 `StateError`。
        final DomainRecord catalog;
        try {
          catalog = await p.readCatalog();
        } on StateError {
          throw const DomainFailure('no_port:T12');
        }
        final List<Object?> rawProviders = _listOf(catalog['providers']);
        final Set<String> routable = <String>{
          for (final Object? id in _listOf(catalog['routableProviders']))
            if (id is String) id,
        };
        final Map<String, String> failures =
            _failureMessagesOf(catalog['failures']);
        final List<Object?> providers = <Object?>[];
        int count = 0;
        int matched = 0;
        for (final Object? raw in rawProviders) {
          if (raw is! Map) continue;
          final String providerId = _textOf(raw['id']);
          if (provider != null && providerId != provider) continue;
          matched++;
          // available 只认可路由表：groups 里列着不等于能路由。
          final bool available = routable.contains(providerId);
          final List<Object?> models = <Object?>[];
          for (final Object? rawModel in _listOf(raw['models'])) {
            if (rawModel is! Map) continue;
            final String? defaultEffort = includeEffort
                ? _optTextOf(rawModel['defaultEffort'])
                : null;
            models.add(<String, Object?>{
              'id': _textOf(rawModel['id']),
              'name': _textOf(rawModel['name']),
              'reasoningEfforts': includeEffort
                  ? _effortsOf(rawModel['reasoningEfforts'])
                  : const <Object?>[],
              // 无档位时不写该键：null 值与「没这个字段」在模型眼里不是一回事。
              'defaultEffort': ?defaultEffort,
              'available': available,
              // **键恒在**：没观察到为 null。冷却只体现在这一个字段上，
              // 不动 available、也不因冷却改 reason（任务书 §3.4）。
              'cooldownUntil': cooldowns
                  ?.cooldownUntilOf(
                    providerId: providerId,
                    modelId: _textOf(rawModel['id']),
                  )
                  ?.toUtc()
                  .toIso8601String(),
              if (!available)
                'reason': failures[providerId] ?? kModelReasonNotRoutable,
            });
          }
          count += models.length;
          providers.add(<String, Object?>{
            'id': providerId,
            'name': _textOf(raw['name']),
            'models': models,
          });
        }
        // 指名 provider 一个都没命中：是入参错，不是空目录。
        if (provider != null && matched == 0) {
          throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'provider');
        }
        return ToolResult.ok(<String, Object?>{
          'providers': providers,
          'count': count,
          'providerFilter': provider,
        });
      },
    ),
  ];
}

/// 把 Object? 安全读成列表：非列表一律当空表（形状由适配层保证）。
List<Object?> _listOf(Object? value) =>
    value is List<Object?> ? value : const <Object?>[];

/// 把 Object? 安全读成字符串：非字符串回空串（id / name 这类必有字段）。
String _textOf(Object? value) => value is String ? value : '';

/// 同 [_textOf]，但缺省回 null（defaultEffort / description 这类可缺字段）。
String? _optTextOf(Object? value) => value is String ? value : null;

/// 摊平推理档位表，保持宿主顺序。
List<Object?> _effortsOf(Object? value) {
  final List<Object?> out = <Object?>[];
  for (final Object? item in _listOf(value)) {
    if (item is! Map) continue;
    out.add(<String, Object?>{
      'id': _textOf(item['id']),
      'name': _textOf(item['name']),
      'description': _optTextOf(item['description']),
    });
  }
  return out;
}

/// failures 摊成 provider -> message；同 provider 多条只留第一条（宿主顺序）。
Map<String, String> _failureMessagesOf(Object? value) {
  final Map<String, String> out = <String, String>{};
  for (final Object? item in _listOf(value)) {
    if (item is! Map) continue;
    final Object? provider = item['provider'];
    if (provider is! String) continue;
    if (out.containsKey(provider)) continue;
    final Object? message = item['message'];
    out[provider] = message is String ? message : '';
  }
  return out;
}
