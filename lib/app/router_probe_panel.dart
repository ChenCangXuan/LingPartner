import 'package:dshpartner/core/config/router_settings.dart';
import 'package:flutter/material.dart';

import '../core/config/router_model_config.dart';
import '../core/config/router_secret_store.dart';
import '../core/logging/app_logger.dart';
import '../core/theme/app_spacing.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../router/event_batch.dart';
import '../router/model_client.dart';
import '../router/production_assembly_ledger.dart';
import '../router/router_assembler.dart';
import '../router/router_service.dart';
import '../router/tools/router_tools.dart';
import '../widgets/common/app_input.dart';
import 'runtime/app_runtime_container.dart';

/// 折叠**写回**结论的那一格诊断文案（契约 `04` §4.7.9）。
///
/// ## 为什么它必须出现在诊断行上
///
/// `折叠接线：折叠已接线` 只说明折叠器接上了，**不说明「这次折叠真的落库了」**：
/// 摘要可以只活在内存里，重启后又变回原文、同一区间被二次折叠。这个事实在
/// `ProductionAssemblyRecord.foldWriteBackFailed` / `.foldWriteBackStatus` 上已有，
/// 但诊断面不显示它，设备上就照样看不见——「字段存在、无人消费」。
///
/// 只出稳定码（`ok` / `failed code=<码>` / `unknown`）：不带正文、不带异常文本。
/// 没有登记记录时是 `unknown`——它与 `ok` 不是一回事，不许读成「写回正常」。
String foldWriteBackDiagnosticText(ProductionAssemblyRecord? record) {
  if (record == null) return 'unknown';
  return record.foldWriteBackStatus;
}

/// Router 自检面板（包 03 的可点入口）。
///
/// **它存在的唯一理由**：`11` §11.4.1 的第 3 类失败是「类写好了、调用点不存在」。
/// 包 03 的 Router 循环、装配器、批处理、归档触发如果只活在单测里，那么
/// 「引擎停机时对话框仍能打开」这条 RW-1 就永远只是一句设计声明。
///
/// 它同时是 RW-1 / RW-2 的**反向证据面**：这条路径完全不经过 DSH——
/// 引擎停着它照样能给出「未配置模型」或真实回复，而不会报「引擎未启动」。
///
/// 三条纪律：
/// 1. 不显示密钥（`01` §1.6.2）；
/// 2. 不在日志里写用户正文（`09` 证据纪律）；
/// 3. 未配置时给明确提示，不静默降级成假回复（契约 §0.4）。
class RouterProbePanel extends StatefulWidget {
  const RouterProbePanel({super.key, required this.personaKey});

  /// 本面板诊断的是**哪个人格**的装配（契约 `04` §4.7.9）。
  ///
  /// ## 为什么入参从「一份装配」变成「一个 personaKey」
  ///
  /// 修前面板收一个 `RouterAssembly?`，而传进来的那份是 `DevHomePage` 在
  /// `initState` 里自己 `assemble` 的**第三份**装配——它既不是轻量层那次，
  /// 也不是完整对话页那次。§4.7.9 明确禁止这种「只供自己看的装配实例」：
  /// 那样的诊断会永远报「没装折叠器」，而真实链路可能装得好好的。
  ///
  /// 现在面板只认 `personaKey`，装配从 [ProductionAssemblyLedger] 读——
  /// 读的是「该人格最近一次**真的跑过一轮对话**的那一份」，并标出入口。
  /// 面板**不装配、不缓存装配、不吞装配异常**。
  final String personaKey;

  @override
  State<RouterProbePanel> createState() => _RouterProbePanelState();
}

class _RouterProbePanelState extends State<RouterProbePanel> {
  final TextEditingController _input = TextEditingController(text: '你好');
  final InMemorySecretStore _secrets = InMemorySecretStore();

  String _status = '未运行';
  String _reply = '';
  bool _busy = false;

  /// 最近一轮的折叠不可用原因（W4-D）：null 表示本轮折叠正常（或被正常否决）。
  String? _lastFoldUnavailableReason;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 从数据层取真实 `MemoryStore`；数据层未就绪时给出明确原因，不编一个。
  RouterService? _buildService() {
    final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) {
      setState(() => _status = '数据层未就绪，请重启应用或导出日志排查');
      return null;
    }
    // 端点与模型来自包 01 的 RouterModelConfig；这里用一条显式的演示配置：
    // 真正的配置页归 06 在场包，本面板只证明链路可跑。
    // **密钥从 SecretStore 取，面板本身不持有明文**。
    final RouterModelConfig config = RouterModelConfig(
      providerDisplayName: '未配置',
      baseUrl: Uri.parse('https://api.deepseek.com/v1'),
      defaultModelId: '',
      contextWindow: 128000,
    );
    return RouterService(
      modelClient: _UnconfiguredModelClient(config: config, secrets: _secrets),
      tools: buildRouterToolRegistry(),
      memoryStore: layer.memoryStore,
    );
  }

  Future<void> _send() async {
    final RouterService? service = _buildService();
    if (service == null) return;
    setState(() {
      _busy = true;
      _status = '请求中';
      _reply = '';
    });
    try {
      final PartnerTurnResult result = await service.respond(
        PartnerTurnRequest(
          personaKey: widget.personaKey,
          userText: _input.text.trim().isEmpty ? '（空）' : _input.text.trim(),
          now: DateTime.now(),
          events: const <AttentionItem>[],
        ),
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = result.ok
            ? '完成 calls=${result.outcome.modelCalls} '
                'tools=${result.outcome.toolCalls.length} '
                'tokens=${result.outcome.usage.totalTokens}'
            : '失败 ${result.outcome.error?.name ?? 'unknown'}';
        _reply = result.ok ? result.reply : '（未配置模型或网络不可达）';
        // 每轮刷新：null 也要照写，否则上一次的旧原因会一直挂在面上。
        _lastFoldUnavailableReason = result.foldUnavailableReason;
      });
      // 只记结构化事实，不记用户正文与回复正文。
      AppLogger.instance.i(
        'router 自检 ok=${result.ok} calls=${result.outcome.modelCalls} '
        'tokens=${result.outcome.usage.totalTokens}',
        tag: LogTag.router,
      );
    } finally {
      service.close();
      if (mounted && _busy) setState(() => _busy = false);
    }
  }

  /// 折叠接线与最近一轮原因的一行摘要（W4-D）。
  ///
  /// **四态，缺一不可**（旧实现把「没装配」也写成「折叠已接线」，是无条件谎言）：
  /// 1. 该人格还没跑过一轮 → `未装配（unknown）`；
  /// 2. 跑过但装配被拦下 → `未装配（<reason>）`；
  /// 3. 就绪且折叠已接线 → `折叠已接线`；
  /// 4. 就绪但缺线 → 只显示稳定码（`no-session-window` / `no-backup-port`）。
  ///
  /// 装配那一段后面还会带**入口码**（如 `（入口 lightweight）`）：两个入口的
  /// 端口注入并不相同，只说「折叠已接线」而不说是哪条链路那次，等于把
  /// §4.7.9 要求区分的东西又抹平了。没跑过一轮时**入口段不出现**——
  /// 没有入口可标，写个空括号只是噪音。
  String _foldDiagnosticLine() {
    final ProductionAssemblyRecord? record =
        ProductionAssemblyLedger.shared.latestFor(widget.personaKey);
    final String assemblyPart = _assemblyDiagnosticText(record);
    final String turnPart = _lastFoldUnavailableReason ?? '无';
    return '折叠接线：$assemblyPart${_entrySuffix(record)}　最近一轮：$turnPart'
        '　折叠写回：${foldWriteBackDiagnosticText(record)}';
  }

  /// 装配面的四态文案。只出稳定码：不带散文、不带用户正文、不带密钥。
  ///
  /// 数据源是**登记处**而不是本面板：见 [RouterProbePanel.personaKey] 的说明。
  String _assemblyDiagnosticText(ProductionAssemblyRecord? record) {
    if (record == null) return '未装配（unknown）';
    final RouterAssembly assembly = record.assembly;
    if (!assembly.isReady) return '未装配（${_stableCode(assembly.reason)}）';
    final String? foldReason = assembly.foldUnavailableReason;
    if (foldReason == null) return '折叠已接线';
    return _stableCode(foldReason);
  }

  /// 入口段：有记录且入口码非空才出现，否则整段消失（不留空括号）。
  String _entrySuffix(ProductionAssemblyRecord? record) {
    if (record == null) return '';
    final String entry = record.entry.trim();
    if (entry.isEmpty) return '';
    return '（入口 $entry）';
  }

  /// 稳定码兜底：缺省或空串一律落到 `unknown`，不让空白被读成「没问题」。
  String _stableCode(String? code) =>
      (code == null || code.isEmpty) ? 'unknown' : code;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          controller: _input,
          label: '测试消息',
        ),
        const SizedBox(height: 8),
        ElevatedButton(
          key: AutomationKeys.routerProbe,
          onPressed: _busy ? null : _send,
          child: const Text('发一条测试对话（不经过 DSH）'),
        ),
        const SizedBox(height: 8),
        Text('状态：$_status', style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: AppSpacing.xs),
        // **折叠诊断面（W4-D）**：只显示稳定码，不显示正文、不显示密钥。
        // 装配层缺线时这一行长期可见——折叠静默永不发生是 D29 的病根，
        // 而「看不见」正是它能活那么久的原因。
        //
        // 跟着登记处重建：装配是在别处（生产入口跑完一轮之后）登记进来的，
        // 面板自己不产生这个状态，所以必须监听而不是只读一次。
        ListenableBuilder(
          listenable: ProductionAssemblyLedger.shared,
          builder: (BuildContext context, Widget? child) => Text(
            _foldDiagnosticLine(),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        if (_reply.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          Text(_reply),
        ],
      ],
    );
  }
}

/// 未配置模型时的客户端：**返回明确错误，不伪造回复**。
///
/// 这条类不是占位垃圾——它是「未配置时给出可理解失败」的唯一正确形态。
/// 契约 §0.4：体验优先，权限/配置是前提不是降级路径。伪造一条「我在这里」
/// 会让用户以为模型通了，那比报错更糟。
class _UnconfiguredModelClient implements RouterModelClient {
  _UnconfiguredModelClient({required this.config, required this.secrets});

  final RouterModelConfig config;
  final RouterSecretStore secrets;

  @override
  Future<ModelResponse> complete(ModelRequest request) async {
    final String? key = await RouterSettings(secrets:secrets).readUserApiKey();
    if (key == null || key.isEmpty || config.defaultModelId.isEmpty) {
      throw const ModelException(ModelErrorCode.notConfigured);
    }
    throw const ModelException(ModelErrorCode.notConfigured, detail: 'probe_only');
  }
}
