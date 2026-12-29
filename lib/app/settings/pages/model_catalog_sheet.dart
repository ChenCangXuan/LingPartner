/// 模型目录选择器：按渠道归组、可搜索、点模型即选定。
///
/// ## 一次点选就是一次决定
///
/// 上游给这条模型声明了可选档位时，点模型后接着显示档位与「由模型决定」；
/// 没有档位就直接生效——不摆第二道空步骤。再次点当前模型可以改强度。
/// 取消、退回、请求过期、保存失败都保留旧选择，只有读回确认成功才更新首屏。
part of 'settings_models_page.dart';

/// 手填连接不属于个人渠道。仅保留当前目录、地址和修订号。
final class _ManualCatalogChannel implements ModelChannel {
  _ManualCatalogChannel(this.state)
    : revision = RouterSettings.changeRevision.value;
  final ChannelCatalogState state;
  final int revision;
  @override
  String get name => '手动填写的连接';
  @override
  String get route => 'manual';
  @override
  String get baseUrl => state.baseUrl.toString();
  @override
  List<String> get models => state.models.map((m) => m.id).toList();
}

/// 目录选择面板。
class _ModelCatalogSheet extends StatefulWidget {
  const _ModelCatalogSheet({required this.page, this.initialRoute});

  final _SettingsModelsPageState page;

  /// 首屏定位到哪条渠道（当前生效那条）。
  final String? initialRoute;

  @override
  State<_ModelCatalogSheet> createState() => __ModelCatalogSheetState();
}

class __ModelCatalogSheetState extends State<_ModelCatalogSheet> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  /// 正在选档位的模型（点了模型但还没落定的那个）。
  String? _pendingModelId;
  String? _pendingRoute;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // 目录是异步拉回来的：面板必须跟着协调者重画，否则会出现「点了刷新但
    // 列表一直是空的」。这是面板自己的一份订阅，与页面那份互不影响。
    widget.page._sourceRevision.addListener(_sourceChanged);
    widget.page._catalogController?.revision.addListener(_onCatalogChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.page.mounted) return;
      final controller = widget.page._catalogController;
      if (controller == null) return;
      final RouterModelConfig? config = widget.page._activeConfig;
      final ModelChannel? channel = widget.page._selectedChannel(config);
      unawaited(
        controller.refreshAll(
          preferRoute: channel?.route ?? widget.initialRoute,
        ),
      );
    });
  }

  void _sourceChanged() {
    if (!mounted) return;
    setState(() {
      _pendingModelId = null;
      _pendingRoute = null;
    });
  }

  bool _isSelected(ModelChannel channel) {
    final page = widget.page;
    return page._activeConfig?.baseUrl == Uri.tryParse(channel.baseUrl) &&
        page._activeRoute ==
            (channel is _ManualCatalogChannel ? null : channel.route);
  }

  void _onCatalogChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    widget.page._sourceRevision.removeListener(_sourceChanged);
    widget.page._catalogController?.revision.removeListener(_onCatalogChanged);
    _search.dispose();
    super.dispose();
  }

  bool _matches(String route, String name, DiscoveredUpstreamModel model) {
    if (_query.isEmpty) return true;
    final String needle = _query.toLowerCase();
    return model.id.toLowerCase().contains(needle) ||
        model.displayName.toLowerCase().contains(needle) ||
        route.toLowerCase().contains(needle) ||
        name.toLowerCase().contains(needle);
  }

  /// 点模型：有档位就展开档位，没有就直接写。
  Future<void> _tapModel(
    ModelChannel channel,
    DiscoveredUpstreamModel model,
  ) async {
    final RouterModelConfig? active = widget.page._activeConfig;
    final bool sameModel =
        active != null &&
        active.defaultModelId == model.id &&
        _isSelected(channel);
    if (model.supportedEfforts.isNotEmpty) {
      // 有可选档位：先让用户点档位（同一个模型再点一次也是改强度）。
      setState(() {
        _pendingModelId = model.id;
        _pendingRoute = channel is _ManualCatalogChannel ? null : channel.route;
        _error = null;
      });
      return;
    }
    if (sameModel) {
      Navigator.of(context).maybePop();
      return;
    }
    await _commit(channel: channel, modelId: model.id);
  }

  Future<bool> _saveManual(
    _ManualCatalogChannel channel,
    String modelId,
    String? effort,
  ) async {
    final page = widget.page;
    final active = page._activeConfig;
    final model = channel.state.byId(modelId);
    if (!page.mounted ||
        !_isSelected(channel) ||
        active == null ||
        model == null ||
        !identical(page._catalogController?.manualChannel, channel.state) ||
        effort != null && !model.supportedEfforts.contains(effort)) {
      return false;
    }
    final selected = RouterModelConfig(
      providerDisplayName: active.providerDisplayName,
      baseUrl: active.baseUrl,
      defaultModelId: model.id,
      contextWindow: model.contextWindow,
      maxOutputTokens: model.maxOutputTokens,
      supportedEfforts: model.supportedEfforts,
      reasoningEffort: effort,
      imageInput: model.imageInput,
      outputModalities: model.outputModalities,
    );
    return page.widget.settings.selectManualModel(selected, channel.revision);
  }

  Future<void> _commit({
    required ModelChannel channel,
    required String modelId,
    String? effort,
  }) async {
    final route = ModalRoute.of<bool>(context);
    if (_saving || route == null || !route.isCurrent) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final page = widget.page;
    bool ok;
    try {
      ok = channel is _ManualCatalogChannel
          ? await _saveManual(channel, modelId, effort)
          : await widget.page._applySelection(
              channel: channel,
              modelId: modelId,
              effort: effort,
            );
    } catch (_) {
      if (page.mounted) page._finishUnconfirmedSelection();
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '无法确认保存，请重新检查当前配置。';
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (!ok) {
      setState(() => _error = '没能保存，原来的选择还在。');
      return;
    }
    if (route.isCurrent) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) =>
      PopScope<bool>(canPop: !_saving, child: _buildSheet(context));

  Widget _buildSheet(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final PartnerTokenColors tokens = context.tokenColors;
    final ModelCatalogController? controller = widget.page._catalogController;
    final RouterModelConfig? active = widget.page._activeConfig;
    final List<Widget> blocks = <Widget>[];
    final manual = controller?.manualChannel;
    final channels = <ModelChannel>[
      if (manual != null &&
          widget.page._activeRoute == null &&
          manual.baseUrl == active?.baseUrl)
        _ManualCatalogChannel(manual),
      ...widget.page._channels,
    ];
    if (channels.isEmpty) {
      // 空态要按用户此刻的处境说话：已经手填了连接的人，让他「先去填写」
      // 是自相矛盾的；他缺的是目录，不是连接。
      final bool manual = active != null;
      blocks.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
          child: Text(
            manual
                ? '你用的是手动填写的连接，渠道没有提供可选目录。要换模型，回上一页改「模型名」。'
                : '还没有可用渠道。先回「管理渠道」领取或填写。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
        ),
      );
    }
    for (final ModelChannel channel in channels) {
      final state = channel is _ManualCatalogChannel
          ? channel.state
          : controller?.ownerChannelOf(channel.route);
      final List<DiscoveredUpstreamModel> models =
          state?.models ?? const <DiscoveredUpstreamModel>[];
      final List<DiscoveredUpstreamModel> visible = models
          .where(
            (DiscoveredUpstreamModel m) =>
                _matches(channel.route, channel.name, m),
          )
          .toList(growable: false);
      final isActiveChannel = _isSelected(channel);
      blocks.add(
        _channelGroup(
          context,
          theme,
          tokens,
          channel: channel,
          state: state,
          models: visible,
          isActiveChannel: isActiveChannel,
        ),
      );
    }
    // 搜索与保存反馈留在固定区，长目录只滚动结果。极矮时由共用容器整窗滚动。
    return AppDialogSurface.confirmation(
      key: const ValueKey<String>('settings.models.catalog'),
      header: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          AppSpacing.md,
          AppSpacing.xl,
          AppSpacing.sm,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      '选择模型',
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                ),
                if (_saving)
                  const SizedBox.square(
                    dimension: AppTopBarButton.diameter,
                    child: Padding(
                      padding: EdgeInsets.all(AppSpacing.md),
                      child: CircularProgressIndicator(
                        semanticsLabel: '正在保存…',
                        strokeWidth: 2,
                      ),
                    ),
                  )
                else
                  AppTopBarButton(
                    icon: AppIcons.close,
                    surface: AppTopBarButtonSurface.plain,
                    tooltip: '关闭',
                    onPressed: () {
                      if (!_saving && ModalRoute.isCurrentOf(context) == true) {
                        Navigator.of(context).maybePop();
                      }
                    },
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            AppInput(
              key: const ValueKey<String>('settings.models.search'),
              prefixIcon: AppIcons.search,
              hint: '模型名或渠道名',
              textInputAction: TextInputAction.search,
              controller: _search,
              onChanged: (String value) =>
                  setState(() => _query = value.trim()),
            ),
            if (_error != null)
              SettingsCaption(_error!, error: true, live: true),
          ],
        ),
      ),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: blocks,
      ),
      actions: null,
    );
  }

  Widget _channelGroup(
    BuildContext context,
    ThemeData theme,
    PartnerTokenColors tokens, {
    required ModelChannel channel,
    required ChannelCatalogState? state,
    required List<DiscoveredUpstreamModel> models,
    required bool isActiveChannel,
  }) {
    final RouterModelConfig? active = widget.page._activeConfig;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(
            top: AppSpacing.sm,
            bottom: AppSpacing.xs,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  channel.name,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
              ),
              AppButton(
                label: '刷新',
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                loading: state?.loading == true,
                loadingLabel: '刷新中',
                onPressed: state?.loading == true
                    ? null
                    : () => channel is _ManualCatalogChannel
                          ? widget.page._catalogController?.refreshManual()
                          : widget.page._catalogController?.refreshChannel(
                              channel.route,
                            ),
              ),
            ],
          ),
        ),
        if (state?.errorMessage != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Text(
              '这次没刷新成功：${state!.errorMessage}。仍在用上次的目录。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: SettingsTone.warn(context),
              ),
            ),
          ),
        if (models.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Text(
              state == null || !state.hasModels
                  ? '还没有目录。点上面的「刷新」拉一次。'
                  : '没有匹配的模型。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textTertiary,
              ),
            ),
          ),
        for (final DiscoveredUpstreamModel model in models)
          _modelTile(
            channel: channel,
            model: model,
            selected:
                active != null &&
                active.defaultModelId == model.id &&
                isActiveChannel,
          ),
      ],
    );
  }

  Widget _modelTile({
    required ModelChannel channel,
    required DiscoveredUpstreamModel model,
    required bool selected,
  }) {
    final bool pending =
        _pendingModelId == model.id &&
        _pendingRoute ==
            (channel is _ManualCatalogChannel ? null : channel.route);
    final String region = model.regionPrefix ?? '未标地区';
    final String vision = switch (model.imageInput) {
      ImageInputSupport.declared => '能看图',
      ImageInputSupport.unsupported => '只能读文字',
      ImageInputSupport.unknown => '看图能力未知',
    };
    final String effort = model.supportedEfforts.isEmpty
        ? '由模型决定'
        : (model.effectiveEffort == null
              ? '强度由模型决定'
              : '强度 ${model.effectiveEffort}');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SettingsChoiceRow(
          rowKey: ValueKey<String>(
            channel is _ManualCatalogChannel
                ? 'settings.models.manual.${model.id}'
                : AutomationKeys.builtinChannelModelKey(
                    channel.route,
                    model.id,
                  ),
          ),
          title: model.displayName,
          subtitle: '$region · $vision · $effort',
          detail: model.regionPrefix != null || model.displayName != model.id
              ? model.id
              : null,
          selected: selected,
          onTap: _saving ? null : () => _tapModel(channel, model),
        ),
        if (pending)
          Padding(
            padding: const EdgeInsets.only(
              left: AppSpacing.sm,
              bottom: AppSpacing.sm,
            ),
            child: Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              children: <Widget>[
                AppPill(
                  label: '由模型决定',
                  tone: AppPillTone.filterIdle,
                  onTap: _saving
                      ? null
                      : () => _commit(channel: channel, modelId: model.id),
                ),
                for (final String level in model.supportedEfforts)
                  AppPill(
                    label: level,
                    tone: level == model.effectiveEffort
                        ? AppPillTone.filterActive
                        : AppPillTone.filterIdle,
                    onTap: _saving
                        ? null
                        : () => _commit(
                            channel: channel,
                            modelId: model.id,
                            effort: level,
                          ),
                  ),
              ],
            ),
          ),
        const SettingsRule(indent: AppSpacing.sm),
      ],
    );
  }
}
