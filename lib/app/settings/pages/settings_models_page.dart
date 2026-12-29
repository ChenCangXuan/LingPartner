/// 「大脑与模型」二级页：**一套按渠道归组的目录**，点模型即选定。
///
/// ## 只有一份目录
///
/// 修前这页同时摆着「内置通道胶囊」「自动发现结果」「固定五档强度」「手动看图
/// 开关」四套说法：点通道写一次、点发现结果只改表单、点保存才真生效，用户要
/// 先在一处选模型、再滚到另一处按保存。现在合并成一条路：
///
/// 1. 首屏一张卡说清「现在用的是什么」：模型名、渠道与地区、强度、看图能力；
/// 2. 点进去是按渠道归组的模型列表，首屏定位当前项，可搜名称或渠道；
/// 3. 点模型——上游声明了可选档位就先选档位，没有档位就直接生效；
/// 4. 一次写入、读回确认后才更新首屏。取消、失败、请求过期都保留原选择。
///
/// 连接信息（地址、密钥、测试连接、扫码领取）收进「管理渠道」，页面上不再
/// 有第二个保存按钮。
///
/// ## 看图能力只如实转述上游
///
/// 明确支持、明确纯文本、上游没声明是三种情况。没声明时既不说能看，也不说
/// 不能看，更不给用户一个自己打标签的开关——图片输入与图片输出是两种能力，
/// 谁也不从谁推断。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:dshpartner/bootstrap/edition_ports.dart';

import '../../../core/config/model_catalog_cache.dart';
import '../../../core/config/model_catalog_controller.dart';
import '../../../core/config/router_model_config.dart';
import '../../../core/config/router_settings.dart';
import 'mobile_provider_sheet.dart';
import '../../../core/config/upstream_model_discovery.dart';
import 'model_labels.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../data/db/token_usage_store.dart';
import '../../../devtest/automation_keys.dart';
import '../../../router/metered_model_client.dart' show TokenUsageCaller;
import '../../../router/model_client.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_pill.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'model_usage.dart';
part 'model_catalog_sheet.dart';
part 'model_connection_editor.dart';
part 'model_channel_sheet.dart';

/// 模型页。
///
/// [modelDiscoverer] 与 [channelCatalogLoader] 仅供测试注入：前者给目录刷新
/// 用的上游探测，后者给渠道清单（缺省读个人配置）。[catalogCache] 同样可注入，
/// 测试用内存偏好即可。
class SettingsModelsPage extends StatefulWidget {
  const SettingsModelsPage({
    super.key,
    required this.settings,
    this.modelDiscoverer,
    this.channelCatalogLoader,
    this.usageStore,
    this.catalogCache,
    this.catalogController,
    this.phoneOptions,
  });

  final RouterSettings settings;
  final PhoneOptions? phoneOptions;
  final UpstreamModelsDiscoverer? modelDiscoverer;
  final Future<ModelCatalog?> Function()? channelCatalogLoader;

  /// 用量统计的读取入口（只读）。
  ///
  /// 生产由 `SettingsHost` 传 `TokenUsageStore(layer.partnerDatabase)`；
  /// 传 null 时整张卡不出现（没有库就没有可读的用量，不拿 0 冒充）。
  final TokenUsageStore? usageStore;

  /// 目录缓存（缺省读 SharedPreferences）。
  final ModelCatalogCache? catalogCache;

  /// 外部注入的目录协调者（App 级共用一份时传它，页面不再自建）。
  final ModelCatalogController? catalogController;

  @override
  State<SettingsModelsPage> createState() => _SettingsModelsPageState();
}

class _SettingsModelsPageState extends State<SettingsModelsPage> {
  late final TextEditingController _provider;
  late final TextEditingController _baseUrl;
  late final TextEditingController _modelId;
  late final TextEditingController _apiKey;
  late final TextEditingController _contextWindowCtrl;
  late final TextEditingController _maxOutputCtrl;
  final FocusNode _baseUrlFocus = FocusNode();

  bool _hasKey = false;
  bool _busy = false;
  String? _status;
  bool _statusIsError = false;
  bool _formFeedback = false;
  bool _showAdvanced = false;

  /// 手填连接默认收起：已经有渠道可选时，它是低频路径，不该占据首屏。
  /// 一条渠道都没有时由 [_loadChannels] 自动展开——那时它是唯一的路。
  bool _showChannelDetail = false;
  String? _reasoningEffort;
  List<String> _supportedEfforts = const <String>[];

  /// 资产解析结果（渠道清单的来源）。null = 还没读完或资产缺失。
  ModelCatalog? _catalog;
  List<ModelChannel> _channels = const <ModelChannel>[];
  bool _channelsLoading = true;

  /// 当前生效的配置（用户那份或渠道回落），只用于判「当前使用」。
  RouterModelConfig? _activeConfig;
  String? _activeRoute;
  int _loadSeq = 0, _channelSeq = 0;
  final _sourceRevision = ValueNotifier<int>(0);

  /// 目录协调者：后台刷新与页面读同一份目录。
  ModelCatalogController? _catalogController;
  bool _ownsController = false;

  /// 用量统计读数。null = 还没读完、没注入 store、或读失败——三种情况都不画卡。
  _UsageSummary? _usage;

  @override
  void initState() {
    super.initState();
    _provider = TextEditingController();
    _baseUrl = TextEditingController();
    _modelId = TextEditingController();
    _apiKey = TextEditingController();
    _contextWindowCtrl = TextEditingController();
    _maxOutputCtrl = TextEditingController();
    RouterSettings.addConfigChangeListener(_onConfigChange);
    _bindController();
    _load();
    _loadChannels();
    unawaited(_loadUsage());
  }

  void _bindController() {
    final ModelCatalogController? injected = widget.catalogController;
    if (injected != null) {
      _catalogController = injected;
      _ownsController = false;
    } else {
      _catalogController = ModelCatalogController(
        settings: widget.settings,
        cache: widget.catalogCache,
        discoverer: widget.modelDiscoverer,
        catalogLoader: widget.channelCatalogLoader,
      );
      _ownsController = true;
    }
    _catalogController!.revision.addListener(_onCatalogChanged);
  }

  void _onCatalogChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    RouterSettings.removeConfigChangeListener(_onConfigChange);
    _catalogController?.revision.removeListener(_onCatalogChanged);
    if (_ownsController) _catalogController?.dispose();
    _sourceRevision.dispose();
    _provider.dispose();
    _baseUrl.dispose();
    _modelId.dispose();
    _apiKey.dispose();
    _contextWindowCtrl.dispose();
    _maxOutputCtrl.dispose();
    _baseUrlFocus.dispose();
    super.dispose();
  }

  /// [refresh] 为 true 时顺手拉一次目录（进页面只读缓存与后台结果，不重复拉）。
  ///
  /// [keepDraft] 为 true 时只更新「当前生效」的读数，不动表单里的文本——
  /// 用户正在填的地址不该被一次后台配置变化清掉。
  Future<void> _load({bool refresh = false, bool keepDraft = false}) async {
    final seq = ++_loadSeq;
    final revision = RouterSettings.changeRevision.value;
    final (config: config, apiKey: key, route: route) = await widget.settings
        .readModelSource();
    if (!mounted ||
        seq != _loadSeq ||
        revision != RouterSettings.changeRevision.value) {
      return;
    }
    setState(() {
      _activeRoute = route;
      _activeConfig = config;
      _hasKey = key != null && key.isNotEmpty;
      // 密钥草稿只能与输入时的地址一起留存。后台刷新不替它改地址。
      if (keepDraft || _apiKey.text.isNotEmpty) return;
      _provider.text = config?.providerDisplayName ?? '';
      _baseUrl.text = config?.baseUrl.toString() ?? '';
      _modelId.text = config?.defaultModelId ?? '';
      _reasoningEffort = config?.reasoningEffort;
      _supportedEfforts = config?.supportedEfforts ?? const <String>[];
      _contextWindowCtrl.text = config?.contextWindow?.toString() ?? '';
      _maxOutputCtrl.text = config?.maxOutputTokens?.toString() ?? '';
    });
    RouterSettings.recordModelUse(revision,_activeConfig?.defaultModelId,displayed:true);
    if (refresh) {
      unawaited(
        _catalogController?.refreshAll(
          preferRoute: _selectedChannel(config)?.route,
        ),
      );
    }
  }

  void _onConfigChange() {
    // 配置变了只刷新渠道清单与当前值，绝不替换用户正在编辑的文本。
    final keepDraft = _hasUnsavedFormChanges;
    _channels = const [];
    _catalog = null;
    if (_activeRoute != null) {
      _activeConfig = null;
      _hasKey = false;
    }
    _activeRoute = null;
    _sourceRevision.value++;
    unawaited(_loadChannels());
    unawaited(_load(keepDraft: keepDraft));
  }

  Future<void> _loadChannels() async {
    final seq = ++_channelSeq;
    final revision = RouterSettings.changeRevision.value;
    final owner = EditionPorts.owner;
    final loader = owner == null
        ? null
        : widget.channelCatalogLoader ?? owner.loadCatalog;
    ModelCatalog? catalog;
    try {
      catalog = await loader?.call();
    } catch (_) {
      catalog = null;
    }
    final access = await widget.settings.readModelSource();
    if (!mounted ||
        seq != _channelSeq ||
        revision != RouterSettings.changeRevision.value) {
      return;
    }
    final List<ModelChannel> channels =
        catalog?.providers ?? const <ModelChannel>[];
    setState(() {
      _activeRoute = access.route;
      _activeConfig = access.config;
      _catalog = catalog;
      _channels = channels;
      _channelsLoading = false;
      // 一条渠道都没有：把手动填写展开，那是此刻唯一能往下走的路。
      if (channels.isEmpty) _showChannelDetail = true;
    });
    _sourceRevision.value++;
  }

  /// 读一次用量（页面每次重新进入都新建 State，所以「重进即刷新」自然成立）。
  Future<void> _loadUsage() async {
    final TokenUsageStore? store = widget.usageStore;
    if (store == null) return;
    _UsageSummary? summary;
    try {
      final List<TokenUsageDayTotal> daily = await store.queryDailyTotals(
        days: 14,
      );
      final DateTime now = DateTime.now();
      final String fromDay = _dayKeyOf(now.subtract(const Duration(days: 13)));
      final String toDay = _dayKeyOf(now);
      final List<TokenUsageByCaller> byCaller = await store.queryByCaller(
        fromDay: fromDay,
        toDay: toDay,
      );
      summary = _UsageSummary.build(
        daily: daily,
        byCaller: byCaller,
        today: now,
      );
    } catch (_) {
      summary = null;
    }
    if (!mounted) return;
    setState(() => _usage = summary);
  }

  static String _dayKeyOf(DateTime local) {
    final String y = local.year.toString().padLeft(4, '0');
    final String m = local.month.toString().padLeft(2, '0');
    final String d = local.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  ModelChannel? _selectedChannel(RouterModelConfig? config) {
    if (config == null || _activeRoute == null) return null;
    for (final channel in _channels) {
      if (channel.route == _activeRoute &&
          Uri.tryParse(channel.baseUrl) == config.baseUrl) {
        return channel;
      }
    }
    return null;
  }

  String get _channelAndRegion => modelChannelAndRegion(
    _activeConfig,
    _selectedChannel(_activeConfig)?.name,
  );

  String get _visionLabel => modelVisionLabel(_activeConfig);

  String get _effortLabel => modelEffortLabel(_activeConfig);

  SelectionAvailability get _availability =>
      _catalogController?.availabilityOf(_activeConfig) ??
      SelectionAvailability.unknown;

  /// 打开目录：先按缓存填上，再拉一次本渠道（当前渠道优先）。
  Future<void> _openCatalog() async {
    final RouterModelConfig? config = _activeConfig;
    final ModelChannel? channel = _selectedChannel(config);
    final saved = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (_) =>
          _ModelCatalogSheet(page: this, initialRoute: channel?.route),
    );
    if (!mounted || saved != true) return;
    if (_formFeedback) _status = null;
    _apiKey.clear();
    await _load();
  }

  void _finishUnconfirmedSelection() {
    setState(() {
      _formFeedback = false;
      _busy = false;
      _status = '无法确认保存，请重新检查当前配置。';
      _statusIsError = true;
    });
  }

  /// 用户选定一个模型（可选带档位）。
  ///
  /// 一次写入、读回确认；失败保留旧值并把原因写在页面状态里。
  Future<bool> _applySelection({
    required ModelChannel channel,
    required String modelId,
    String? effort,
  }) async {
    final owner = EditionPorts.owner;
    if (owner == null || !_channels.contains(channel)) return false;
    setState(() {
      _busy = true;
      _formFeedback = false;
      _status = '正在切到「${channel.name} · $modelId」…';
      _statusIsError = false;
    });
    final String? errorCode = await owner.applyChannel(
      settings: widget.settings,
      discoverer: widget.modelDiscoverer,
      catalog: _catalog,
      route: channel.route,
      modelId: modelId,
      effort: effort,
    );
    if (!mounted) return false;
    if (errorCode != null) {
      setState(() {
        _busy = false;
        _status = errorCode == 'no-dev-channel'
            ? '没有可用的个人配置，请从电脑扫码领取，或手动填写。'
            : '没能保存，原来的选择还在。请重试。';
        _statusIsError = true;
      });
      return false;
    }
    // 读回确认：只有读回来的确实变了才算成功。
    final (config: stored, apiKey: key, route: route) = await widget.settings
        .readModelSource();
    final bool landed =
        route == channel.route &&
        stored?.defaultModelId == modelId &&
        stored?.baseUrl == Uri.tryParse(channel.baseUrl);
    if (!mounted) return false;
    await _load(keepDraft: true);
    if (!mounted) return false;
    setState(() {
      _busy = false;
      _status = landed
          ? '已切到「${channel.name} · $modelId」，立刻生效。'
          : '保存没被确认，原来的选择还在。';
      _statusIsError = !landed;
    });
    if (landed) {
      _catalogController?.notifySelectionChanged();
      unawaited(_catalogController?.refreshChannel(channel.route));
      // 密钥必须跟着渠道走：读回来的 key 为空说明这条渠道没有可用凭据。
      if (key == null || key.isEmpty) {
        setState(() {
          _status = '这条渠道没有可用密钥，请到「管理渠道」补上。';
          _statusIsError = true;
        });
      }
    }
    return landed;
  }

  int? _parsePositiveInt(String text) {
    final int? parsed = int.tryParse(text.trim());
    return (parsed != null && parsed > 0) ? parsed : null;
  }

  /// 展开与收起时展示同一份草稿状态，领取配置时仍由原来的判断保护。
  bool get _hasUnsavedFormChanges {
    final RouterModelConfig? active = _activeConfig;
    if (active == null) {
      return _baseUrl.text.trim().isNotEmpty ||
          _modelId.text.trim().isNotEmpty ||
          _apiKey.text.trim().isNotEmpty;
    }
    return !active.matchesFormDraft(
      providerName: _provider.text,
      baseUrlText: _baseUrl.text,
      modelId: _modelId.text,
      multimodalFlag: active.multimodal,
      effort: _reasoningEffort,
      window: _parsePositiveInt(_contextWindowCtrl.text),
      maxOut: _parsePositiveInt(_maxOutputCtrl.text),
      typedApiKey: _apiKey.text,
    );
  }

  /// 手填连接保存（管理渠道里的那条路，不是选模型的第二条路）。
  Future<void> _save() async {
    _formFeedback = true;
    final String baseUrlText = _baseUrl.text.trim();
    final String modelId = _modelId.text.trim();
    if (baseUrlText.isEmpty) {
      setState(() {
        _status = '要填一个服务地址，例如 https://api.deepseek.com/v1';
        _statusIsError = true;
      });
      return;
    }
    final Uri? baseUrl = Uri.tryParse(baseUrlText);
    if (baseUrl == null || !baseUrl.hasScheme) {
      setState(() {
        _status = '服务地址不是合法地址，要以 http:// 或 https:// 开头';
        _statusIsError = true;
      });
      return;
    }
    if (modelId.isEmpty) {
      setState(() {
        _status = '要填一个模型名，例如 deepseek-chat';
        _statusIsError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _status = null;
    });
    final String keyText = _apiKey.text.trim();
    final candidate = RouterModelConfig(
      providerDisplayName: _provider.text.trim().isEmpty
          ? 'custom'
          : _provider.text.trim(),
      baseUrl: baseUrl,
      defaultModelId: modelId,
      reasoningEffort: _reasoningEffort,
      contextWindow: _parsePositiveInt(_contextWindowCtrl.text),
      maxOutputTokens: _parsePositiveInt(_maxOutputCtrl.text),
      supportedEfforts: _supportedEfforts,
      imageInput:
          keyText.isEmpty &&
              _activeConfig?.baseUrl == baseUrl &&
              _activeConfig?.defaultModelId == modelId
          ? _activeConfig?.imageInput
          : ImageInputSupport.unknown,
    );
    if (keyText.isEmpty &&
        _hasKey &&
        await widget.settings.readApiKeyFor(baseUrl) == null) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = '服务地址已改变，请填写新地址的密钥。';
          _statusIsError = true;
        });
      }
      return;
    }
    final ok = await widget.settings.saveManual(candidate, keyText);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (ok) {
        _hasKey = _hasKey || keyText.isNotEmpty;
        _activeConfig = candidate;
        _apiKey.clear();
      }
      _status = ok ? '已保存。' : '保存失败（写盘出错），重试一次。';
      _statusIsError = !ok;
    });
    if (ok) {
      _catalogController?.notifySelectionChanged();
      unawaited(_catalogController?.refreshManual());
    }
  }

  Future<void> _probe() async {
    _formFeedback = true;
    setState(() {
      _busy = true;
      _status = '正在测试连接…';
      _statusIsError = false;
    });
    final (config: config, apiKey: key) = await widget.settings
        .readModelAccess();
    if (config == null || key == null || key.isEmpty) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '请先填完并保存，再测试连接。';
        _statusIsError = true;
      });
      return;
    }
    try {
      final HttpRouterModelClient client = HttpRouterModelClient(
        baseUrl: config.baseUrl,
        modelId: config.defaultModelId,
        apiKey: key,
        timeout: const Duration(seconds: 20),
      );
      final ModelResponse response = await client.complete(
        const ModelRequest(
          messages: <ModelMessage>[
            ModelMessage(role: 'user', content: '只回两个字：在的'),
          ],
          maxTokens: 16,
        ),
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = response.content.trim().isEmpty
            ? '连通了，但模型没说话。'
            : '连通了：${response.content.trim()}';
        _statusIsError = false;
      });
    } on ModelException catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = _probeMessage(error.code);
        _statusIsError = true;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = _friendlyProbeError(error);
        _statusIsError = true;
      });
    }
  }

  static String _friendlyProbeError(Object error) {
    final String msg = error.toString().toLowerCase();
    if (error is TimeoutException || msg.contains('timeout')) {
      return '连接超时，请检查网络或服务地址后重试。';
    }
    if (msg.contains('socket') ||
        msg.contains('handshake') ||
        msg.contains('host')) {
      return '无法连接到服务地址，请检查网络与地址配置。';
    }
    if (msg.contains('format') || msg.contains('uri')) {
      return '服务地址或返回格式异常，请核对配置后重试。';
    }
    return '连接测试失败，请检查模型配置与网络后重试。';
  }

  static String _probeMessage(ModelErrorCode code) => switch (code) {
    ModelErrorCode.notConfigured => '还没配置。',
    ModelErrorCode.unauthorized => '密钥被拒（401/403）。检查密钥。',
    ModelErrorCode.unreachable => '连不上服务地址（含超时）。检查地址与网络。',
    ModelErrorCode.rateLimited => '被限流（429）。稍后再试。',
    ModelErrorCode.serverError => '服务端内部错误（5xx）。',
    ModelErrorCode.badResponse => '服务端回了，但内容不符合预期。',
    ModelErrorCode.cancelled => '已取消。',
  };

  /// 展开/收起手动填写；展开时把光标送到地址栏，省得再点一次。
  void _focusBaseUrl() {
    final bool opening = !_showChannelDetail;
    setState(() => _showChannelDetail = opening);
    if (!opening) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) FocusScope.of(context).requestFocus(_baseUrlFocus);
    });
  }

  void _editForm([VoidCallback? update]) {
    setState(() {
      update?.call();
      if (!_busy) _status = null;
    });
  }

  void _setEffort(String? effort) => _editForm(() => _reasoningEffort = effort);

  void _toggleLimits() => setState(() => _showAdvanced = !_showAdvanced);

  @override
  Widget build(BuildContext context) {
    final RouterModelConfig? active = _activeConfig;
    final bool hasSelection =
        active != null && active.defaultModelId.isNotEmpty;
    final SelectionAvailability availability = _availability;
    final bool hasChannels = _channels.isNotEmpty;
    final unavailable = availability == SelectionAvailability.unavailable;
    final dirty = _hasUnsavedFormChanges;
    final feedback = _status == null && !_busy
        ? null
        : SettingsCaption(
            _status ?? '正在保存…',
            key: AutomationKeys.settingsStatus,
            live: true,
            error: _statusIsError && !_busy,
          );
    final direct = _activeRoute == RouterSettings.phoneRoute;
    Future<void> directSettings() async {
      final changed = await openMobileProvider(
        context,
        settings: widget.settings,
        active: direct ? active : null,
        options: widget.phoneOptions,
      );
      if (!mounted || changed != true) return;
      _apiKey.clear();
      await _load();
    }

    return SettingsPageShell(
      title: '大脑与模型',
      child: SettingsPageBody(
        children: <Widget>[
          // 有渠道或有选择时才摆「当前模型」：一条渠道都没有时它只会把人
          // 引向一个空目录，先接渠道才是这一步该做的事。
          if (hasSelection || hasChannels)
            SettingsCard(
              key: AutomationKeys.settingsBuiltinChannels,
              title: '当前模型',
              footnote: direct
                  ? '手机使用专用密钥直连。停用后恢复原来的连接。'
                  : availability == SelectionAvailability.unavailable
                  ? '重新选一个模型，或检查连接。'
                  : (_catalogController?.effortStale == true
                        ? '这个强度已经不在模型支持的档位里了，重新选一次。'
                        : (hasSelection ? '换模型点这一行。' : '点这一行，从渠道目录里挑一个。')),
              rows: <Widget>[
                SettingsRow(
                  rowKey: AutomationKeys.partnerModelRouterRow,
                  icon: AppIcons.router,
                  title: hasSelection ? active.defaultModelId : '选择模型',
                  subtitle: hasSelection
                      ? direct
                            ? active.baseUrl.host
                            : '$_channelAndRegion · $_effortLabel · $_visionLabel'
                      : '还没有选择模型，点这里挑一个',
                  value: direct
                      ? '手机直连'
                      : unavailable
                      ? '这个模型已经不在渠道目录里'
                      : null,
                  valueColor: direct
                      ? SettingsTone.ok(context)
                      : unavailable
                      ? SettingsTone.warn(context)
                      : null,
                  endIcon: AppIcons.chevronDown,
                  onTap: _busy
                      ? null
                      : direct
                      ? directSettings
                      : _openCatalog,
                ),
              ],
            ),
          if (!_formFeedback && feedback != null) feedback,
          // 管理渠道：渠道清单、扫码领取、手动填写连接，全在这一张卡里。
          // 提示里说的「管理渠道」就是这里，不再有第二个手填入口。
          SettingsCard(
            key: AutomationKeys.settingsBuiltinChannelSource,
            title: '管理渠道',
            footnote: '密钥只存在系统密钥库里，页面上不显示。',
            rows: <Widget>[
              SettingsRow(
                rowKey: const ValueKey('settings.mobileProvider.entry'),
                icon: AppIcons.smartphone,
                title: '手机直连',
                subtitle: direct ? '更换模型或停用直连' : '选用电脑目录中的模型，单独填写密钥',
                onTap: _busy || dirty ? null : directSettings,
              ),
              if (!direct) ...[
                if (_channelsLoading)
                  const SettingsInfoRow(label: '渠道', value: '正在读取…')
                else if (!hasChannels)
                  const SettingsInfoRow(
                    key: AutomationKeys.settingsBuiltinEmpty,
                    label: '渠道',
                    value: '还没有可用渠道',
                  )
                else
                  for (final ModelChannel channel in _channels)
                    _channelRow(context, channel),
                // 手动填写：自己的地址、密钥和模型名。默认收起，要用时展开。
                SettingsRow(
                  icon: AppIcons.sliders,
                  title: '手动填写连接',
                  subtitle: dirty
                      ? '有未保存的修改'
                      : hasChannels
                      ? '用自己的地址与密钥'
                      : '填地址、密钥和模型名',
                  expanded: _showChannelDetail,
                  onTap: _focusBaseUrl,
                ),
                if (_showChannelDetail)
                  _ModelConnectionEditor(
                    page: this,
                    dirty: dirty,
                    feedback: _formFeedback ? feedback : null,
                  )
                else if (_formFeedback && feedback != null)
                  feedback,
                // 扫码领取：一条渠道都没有时，这是最省事的一条路。
                if (!_channelsLoading && EditionPorts.owner != null)
                  EditionPorts.owner!.profileActions(
                    busy: _busy || dirty,
                    onChanged: () async {
                      _apiKey.clear();
                      await Future.wait(<Future<void>>[
                        _loadChannels(),
                        _load(),
                      ]);
                      await _catalogController?.hydrateFromCache();
                    },
                  ),
              ],
            ],
          ),
          SettingsCard(
            title: '派活选模',
            rows: <Widget>[
              SettingsInfoRow(label: '派活时怎么选', value: '明确指定 → 会话默认'),
            ],
          ),
          if (_usage case final summary?) _ModelUsageSection(summary),
        ],
      ),
    );
  }

  Widget _channelRow(BuildContext context, ModelChannel channel) {
    final RouterModelConfig? active = _activeConfig;
    final bool inUse =
        active != null && _selectedChannel(active)?.route == channel.route;
    final Uri? url = Uri.tryParse(channel.baseUrl);
    return SettingsRow(
      key: ValueKey<String>(AutomationKeys.builtinChannelRowKey(channel.route)),
      icon: AppIcons.router,
      title: channel.name,
      subtitle: url == null
          ? channel.route
          : '${url.host}${url.path} · ${channel.route}',
      value: inUse ? '使用中' : null,
      valueColor: inUse ? SettingsTone.ok(context) : null,
      onTap: () => _showChannelSheet(context, this, channel),
    );
  }
}
