part of 'remote_composer.dart';

class _InlinePickerHold {
  _InlinePickerHold(this.source, this.resumeFocus, this.routes);

  final Object source;
  final bool resumeFocus;
  final List<ModalRoute<dynamic>> routes;
  int flights = 0;
}

extension _RemoteComposerInline on _RemoteComposerState {
  bool get _usesInline => widget.inlineSource != null;

  bool get _showInlineActions =>
      _usesInline &&
      !_isDisabled &&
      (_focusNode.hasFocus ||
          _inlineHasFocus ||
          !_local.isEmpty ||
          _inlineOwner != null);

  bool _isInlineSource(Object? source) => widget.inlineSource?.call() == source;

  void _onInlineFocusChanged() {
    if (mounted && _usesInline) {
      _inlineSetState(() {
        if (_focusNode.hasFocus) _inlineHasFocus = true;
      });
    }
  }

  Widget _inlineTraversal(Widget field) => Focus(
    focusNode: _inlineFocusRegion,
    skipTraversal: true,
    includeSemantics: false,
    onFocusChange: _onInlineRegionChanged,
    // Stacked input precedes attach/mode/model/send in the widget tree.
    // Geometry order sends Tab to another part of the page on narrow screens.
    child: FocusTraversalGroup(policy: _inlineOrder, child: field),
  );

  void _onInlineRegionChanged(bool focused) {
    if (mounted && !focused && _inlineHasFocus) {
      _inlineSetState(() => _inlineHasFocus = false);
    }
  }

  List<ModalRoute<dynamic>> _inlineRoutes() {
    final routes = <ModalRoute<dynamic>>[];
    BuildContext? sourceContext = context;
    while (sourceContext != null) {
      final route = ModalRoute.of(sourceContext);
      if (route == null || routes.contains(route)) break;
      routes.add(route);
      sourceContext = route.navigator?.context;
    }
    return routes;
  }

  Future<void> _withInlinePicker(
    Future<void> Function() open, {
    bool queue = false,
  }) async {
    final source = widget.inlineSource?.call();
    if (!mounted || source == null || _isDisabled) return;
    final existing = _inlineOwner;
    final _InlinePickerHold owner;
    if (existing == null || existing.source != source) {
      owner = _InlinePickerHold(
        source,
        _focusNode.hasFocus || _inlineHasFocus,
        _inlineRoutes(),
      );
      _inlineSetState(() => _inlineOwner = owner);
      if (owner.resumeFocus) _focusNode.unfocus();
    } else {
      if (!queue) return;
      owner = existing;
    }
    owner.flights++;
    try {
      // A1 itself deduplicates the open dialog. Later confirmed selections may
      // still queue while their previous reply is outstanding.
      await open();
    } finally {
      owner.flights--;
      if (mounted && identical(_inlineOwner, owner) && owner.flights == 0) {
        // After the exact picker route reports completed, let its final focus
        // transfer settle before deciding whether this editor still owns it.
        await WidgetsBinding.instance.endOfFrame;
      }
      if (mounted && identical(_inlineOwner, owner) && owner.flights == 0) {
        final current = _isInlineSource(owner.source);
        final primary = FocusManager.instance.primaryFocus;
        final localScope = FocusScope.of(context, createDependency: false);
        final focusStillHere =
            primary == null ||
            primary == _focusNode ||
            primary.ancestors.contains(_inlineFocusRegion) ||
            (primary is FocusScopeNode &&
                (primary == localScope ||
                    localScope.ancestors.contains(primary)));
        if (current &&
            owner.resumeFocus &&
            !_isDisabled &&
            owner.routes.isNotEmpty &&
            owner.routes.every((route) => route.isCurrent) &&
            focusStillHere) {
          _focusNode.requestFocus();
        }
        _inlineSetState(() {
          _inlineOwner = null;
          if (!current) _presetBusy = false;
        });
      }
    }
  }

  Widget _inlineActions() {
    final preset = _selectedPreset;
    final presetBlocked = _presetBlockedReason;
    final canSetPreset = presetBlocked == null;
    final presetLabel = preset == null
        ? null
        : !canSetPreset &&
              _activePresetId != null &&
              _activePresetId != preset.id
        ? _activePresetId
        : labelAgentPreset(preset);
    final modelOpen = widget.onOpenModelPicker;
    final model = _inlineModelText(widget.inlineModel, widget.inlineCatalog);
    final modeTitle = presetLabel?.replaceFirst(RegExp(r'\s*模式$'), '');
    final modeChoice = modeTitle == null
        ? null
        : _InlineComposerChoice(
            key: remotePresetStripKey,
            title: modeTitle,
            description:
                '执行模式：$presetLabel${canSetPreset ? '' : '，$presetBlocked'}',
            icon: canSetPreset ? AppIcons.chevronDown : AppIcons.lock,
            onTap: canSetPreset && !_presetBusy && _inlineOwner == null
                ? _togglePresetPicker
                : null,
          );
    if (modelOpen == null) return modeChoice ?? const SizedBox.shrink();

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        const touch = PartnerTheme.sizeTouchTarget;
        final split = modeChoice != null && modeTitle != null;
        final gap = !split
            ? 0.0
            : maxWidth >= 2 * touch + AppSpacing.sm
            ? AppSpacing.sm
            : (maxWidth - 2 * touch).clamp(0.0, AppSpacing.xs).toDouble();
        final available = maxWidth - gap;
        final minSlot = available >= touch * 2 ? touch : available / 2;
        double need(String title, [String? effort]) =>
            _inlineChoiceWidth(context, title, effort);
        final reserve = need(
          model.shortest ?? model.title,
          model.effort,
        ).clamp(minSlot, available - minSlot).toDouble();
        final modeWidth = modeTitle == null
            ? 0.0
            : need(modeTitle).clamp(minSlot, available - reserve).toDouble();
        final modelWidth = available - modeWidth;
        final compact = model.compact;
        final title = need(model.title, model.effort) <= modelWidth
            ? model.title
            : compact != null && need(compact, model.effort) <= modelWidth
            ? compact
            : model.shortest ?? model.title;
        return Row(
          children: [
            if (split) ...[
              SizedBox(width: modeWidth, child: modeChoice),
              SizedBox(width: gap),
            ],
            SizedBox(
              width: modelWidth,
              child: _InlineComposerChoice(
                key: const Key('remote.composer.model'),
                title: title,
                trailingLabel: model.effort,
                description: model.description,
                icon: AppIcons.chevronDown,
                onTap: () =>
                    unawaited(_withInlinePicker(modelOpen, queue: true)),
              ),
            ),
          ],
        );
      },
    );
  }
}

TextStyle _inlineChoiceStyle(PartnerTokenColors tokens) =>
    PartnerTypography.chatBody(tokens)
        .copyWith(fontSize: PartnerTypography.label);

double _inlineChoiceWidth(BuildContext context, String title, String? effort) {
  double measure(String text) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: _inlineChoiceStyle(context.tokenColors),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width.ceilToDouble();
    painter.dispose();
    return width;
  }

  return measure(title) +
      AppIconSize.sm +
      AppSpacing.xs +
      (effort == null ? 0 : AppSpacing.xs + measure(effort));
}

({
  String title,
  String? compact,
  String? shortest,
  String? effort,
  String description,
})
_inlineModelText(ModelSelection? selected, ModelCatalog? catalog) {
  if (selected == null) {
    return (
      title: '默认模型',
      compact: null,
      shortest: null,
      effort: null,
      description: '当前模型：默认模型，切换模型',
    );
  }
  final groups = catalog?.groups ?? const <ProviderGroup>[];
  final models = catalog?.models ?? const <ModelInfo>[];
  final info = models
      .where((m) => m.provider == selected.provider && m.id == selected.model)
      .firstOrNull;
  final channel = groups.where((g) => g.id == selected.provider).firstOrNull;
  final name = info?.name.trim().isNotEmpty == true
      ? info!.name
      : formatRemoteModelName(selected.model);
  final effortId = selected.reasoningEffort?.trim();
  final effort =
      info?.efforts.where((e) => e.id == effortId).firstOrNull?.name ??
      effortId;
  final provider = channel?.name.trim().isNotEmpty == true
      ? channel!.name
      : selected.provider;
  final others = models.where(
    (m) =>
        m.name == name &&
        (m.provider != selected.provider || m.id != selected.model),
  );
  final sameChannel = others.where((m) => m.provider == selected.provider);
  final code = _inlineChannel(provider);
  final codePeers = groups.where(
    (g) => g.id != selected.provider && _inlineChannel(g.name) == code,
  );
  final prefix = codePeers.isEmpty
      ? code
      : _inlineTail(selected.provider, codePeers.map((g) => g.id));
  final peers = sameChannel.isEmpty ? others : sameChannel;
  final model = others.isEmpty
      ? name
      : '$prefix ${_inlineTail(selected.model, peers.map((m) => m.id))}';
  final shown = model.isEmpty ? '默认模型' : model;
  String? compact;
  String? shortest;
  if (others.isEmpty &&
      channel != null &&
      name.toLowerCase().startsWith('${provider.toLowerCase()} ')) {
    // The directory calls out the provider separately. Only abbreviate that
    // repeated word; keep the version and model-family words intact if they fit.
    compact = '$prefix ${name.substring(provider.length).trimLeft()}';
    final sameProvider = models.where(
      (m) => m.provider == selected.provider && m.id != selected.model,
    );
    shortest =
        '$prefix ${_inlineTail(selected.model, sameProvider.map((m) => m.id))}';
  }
  return (
    title: shown,
    compact: compact,
    shortest: shortest,
    effort: effort == null || effort.isEmpty ? null : effort,
    description: [
      '当前模型：$provider $name',
      if (name != selected.model) selected.model,
      if (effort != null && effort.isNotEmpty) '强度 $effort',
      '切换模型',
    ].join('，'),
  );
}

String _inlineChannel(String name) {
  final parts = RegExp(r'[A-Z]+(?=[A-Z][a-z]|$)|[A-Z]?[a-z]+|[0-9]+')
      .allMatches(name)
      .map((m) => m.group(0)!);
  return parts.length > 1
      ? parts.take(3).map((s) => s[0].toUpperCase()).join()
      : name.characters.take(4).toString();
}

String _inlineTail(String id, Iterable<String> peers) {
  final pattern = RegExp(r'[A-Za-z0-9]+');
  List<String> words(String text) =>
      pattern.allMatches(text).map((m) => m.group(0)!).toList();
  final alternatives = peers.map((peer) => peer.toLowerCase()).toSet();
  final otherWords = alternatives.expand(words).toSet();
  // Some providers append the same release/channel tag to every ID. Prefer the
  // last whole token that really distinguishes the model, wherever it occurs.
  for (final word in words(id).reversed) {
    if (word.length >= 2 &&
        word.length <= 12 &&
        !otherWords.contains(word.toLowerCase())) {
      return word;
    }
  }
  // For unseparated IDs, keep a short genuinely distinctive grapheme span.
  final chars = id.characters.toList();
  for (var count = 3; count <= 12 && count <= chars.length; count++) {
    for (var i = chars.length - count; i >= 0; i--) {
      final candidate = chars.skip(i).take(count).join();
      if (alternatives.every(
        (peer) => !peer.contains(candidate.toLowerCase()),
      )) {
        return candidate;
      }
    }
  }
  // An ID can be a whole substring of its peer. The full ID remains in the
  // accessible name and in the chooser; this still shows the shorter ID itself.
  return id;
}

class _InlineComposerChoice extends StatelessWidget {
  const _InlineComposerChoice({
    super.key,
    required this.title,
    this.trailingLabel,
    required this.description,
    required this.icon,
    this.onTap,
  });

  final String title;
  final String? trailingLabel;
  final String description;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final color = onTap == null ? tokens.textSecondary : tokens.textPrimary;
    final style = _inlineChoiceStyle(tokens).copyWith(color: color);
    final aside = trailingLabel;
    return Semantics(
      container: true,
      label: description,
      button: onTap != null,
      onTap: onTap,
      excludeSemantics: true,
      // Ink belongs above the real input fill, not to the occluded page Material.
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: PartnerTheme.sizeTouchTarget,
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style,
                    ),
                  ),
                  if (aside != null) ...[
                    const SizedBox(width: AppSpacing.xs),
                    ConstrainedBox(
                      // Reserve the real effort and the arrow before the identity.
                      // Abnormally long localized effort names may wrap once.
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth * .40,
                      ),
                      child: Text(
                        aside,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                  ],
                  const SizedBox(width: AppSpacing.xs),
                  Icon(icon, size: AppIconSize.sm, color: tokens.textSecondary),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
