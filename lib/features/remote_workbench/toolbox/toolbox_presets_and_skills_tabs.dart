/// 电脑工具箱：智能体预设与技能两个标签及预览弹层。
part of '../remote_toolbox_page.dart';

extension _RemoteToolboxPresetsAndSkillsTabs on _RemoteToolboxPageState {
  _ToolboxPresetSource? _readPresetSource() {
    final _ToolboxSource? link = _currentSource;
    if (link == null ||
        link.hostId == null ||
        _otherTabsNeedReopen ||
        _presetPortRetired) {
      return null;
    }
    final RemoteWorkbenchGateway gw = link.gateway;
    if (gw is DshRemoteWorkbenchGateway) {
      final RemoteSessionPort port = gw.port;
      if (!identical(port, _activePresetPort)) {
        _presetPortRetired = true;
        return null;
      }
      final RemoteNetworkDetailsLink transport =
          RemoteNetworkDetailsLink.fromPort(port);
      final Object? client = transport.client;
      final Object? session = transport.session;
      if (!transport.live ||
          transport.hostId?.trim() != link.hostId ||
          transport.generation != link.generation ||
          client is! DshClient ||
          session is! RemoteHostSession ||
          session.isClosed) {
        return null;
      }
      final carrier = client.remoteCarrier;
      // 同一个 client 也可能迎来新连接，同时验当前 ready 代与已认证会话。
      final MuxGeneration? muxGeneration = client.mux.generation;
      if (carrier == null ||
          carrier.isClosed ||
          carrier.hostId.trim() != link.hostId ||
          !identical(carrier.session, session) ||
          muxGeneration == null) {
        return null;
      }
      return (
        link: link,
        client: client,
        muxGeneration: muxGeneration,
        session: session,
        scope: port.storageScope,
      );
    }
    return (
      link: link,
      client: null,
      muxGeneration: null,
      session: null,
      scope: null,
    );
  }

  Future<void> _loadPresets() async {
    final _ToolboxPresetSource? source = _readPresetSource();
    if (source == null) return;
    final int read = ++_presetCatalogRead;
    bool isCurrent() =>
        mounted &&
        _tab == RemoteToolboxTab.presets &&
        read == _presetCatalogRead &&
        _readPresetSource() == source;
    _updateState(() {
      if (_presetsSource != source) _presets = const <AgentPresetInfo>[];
      _presetsSource = source;
      _loadingPresets = true;
      _error = null;
    });
    try {
      final DshClient? client = source.client;
      final List<AgentPresetInfo> list = await (client == null
          ? source.link.gateway.listAgentPresets()
          : client.listAgentPresets());
      if (!isCurrent()) return;
      _updateState(() {
        _presets = list;
        _loadingPresets = false;
      });
    } on Object {
      if (!isCurrent()) return;
      _updateState(() {
        _loadingPresets = false;
        _error = '读取智能体预设失败';
      });
    }
  }

  Future<void> _previewPreset(
    _ToolboxPresetSource source,
    AgentPresetInfo preset,
  ) async {
    final ModalRoute<dynamic>? route = ModalRoute.of(context);
    bool ownsRow() =>
        mounted &&
        route?.isCurrent == true &&
        _tab == RemoteToolboxTab.presets &&
        _readPresetSource() == source &&
        _presetsSource == source &&
        _presets.any((AgentPresetInfo row) => identical(row, preset));
    if (!ownsRow()) return;

    final int read = ++_presetPreviewRead;
    bool isCurrent() => read == _presetPreviewRead && ownsRow();
    try {
      final DshClient? client = source.client;
      // 从同步取证到调用没有异步间隙；现有 carrier 在第一次等待前
      // 拿到已打开的 session，后续发送只走该 session，不重新选择。
      final AgentPresetDocument doc = await (client == null
          ? source.link.gateway.readAgentPreset(preset.id)
          : client.readAgentPreset(preset.id));
      if (!mounted || !isCurrent()) return;
      await AppBottomSheet.show<void>(
        context,
        title: labelAgentPreset(preset),
        subtitle: describeAgentPreset(preset),
        child: CodeBlock(
          code: doc.content,
          showLineNumbers: true,
          maxHeight: AppSpacing.space12 * 8,
        ),
      );
    } on Object {
      if (mounted && isCurrent()) {
        AppToast.show(context, message: '读取预设配置详情失败', type: ToastType.error);
      }
    }
  }

  Future<void> _setDefaultPreset(AgentPresetInfo preset) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    try {
      await gw.setDefaultAgentPreset(preset.id);
      if (!mounted) return;
      AppToast.show(
        context,
        message: '已将「${labelAgentPreset(preset)}」设为电脑新会话默认预设',
        type: ToastType.success,
      );
      unawaited(_loadPresets());
    } on Object {
      if (mounted) {
        AppToast.show(context, message: '设置默认预设失败', type: ToastType.error);
      }
    }
  }

  Future<void> _loadSkills() async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    String? sid = widget.sessionId;
    _updateState(() {
      _loadingSkills = true;
      _error = null;
    });
    try {
      if (sid == null || sid.isEmpty) {
        final RemoteDrawerSnapshot snap = await gw.loadDrawerSnapshot();
        if (snap.sessions.isNotEmpty) {
          sid = snap.sessions.first.sessionId;
        }
      }
      if (sid == null || sid.isEmpty) {
        if (mounted) {
          _updateState(() {
            _skills = const <SkillInfo>[];
            _loadingSkills = false;
          });
        }
        return;
      }
      final List<SkillInfo> list = await gw.listSkills(sid);
      if (!mounted) return;
      _updateState(() {
        _skills = list;
        _loadingSkills = false;
      });
    } on Object {
      if (!mounted) return;
      _updateState(() {
        _loadingSkills = false;
        _error = '读取电脑技能目录失败';
      });
    }
  }

  Future<void> _showSkillSheet(SkillInfo skill) async {
    final bool canInsert =
        widget.sessionId != null &&
        widget.sessionId!.isNotEmpty &&
        widget.onInsertSkill != null;
    await AppBottomSheet.show<void>(
      context,
      title: '/${skill.name}',
      subtitle: skill.modelInvocable ? '可自动或手动调用' : '仅手动调用',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (skill.description.isNotEmpty)
            Text(
              skill.description,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: context.tokenColors.textPrimary,
              ),
            ),
          if (skill.whenToUse != null &&
              skill.whenToUse!.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            Text(
              '适用场景：${skill.whenToUse!.trim()}',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: context.tokenColors.textSecondary,
              ),
            ),
          ],
          if (skill.path != null && skill.path!.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '路径：${skill.path!}',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: context.tokenColors.textTertiary,
              ),
            ),
          ],
          if (canInsert) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            AppButton(
              label: '插入到当前会话',
              icon: AppIcons.add,
              variant: AppButtonVariant.primary,
              width: AppButtonWidth.fill,
              corner: AppButtonCorner.dialog,
              onPressed: () {
                widget.onInsertSkill!('/${skill.name}');
                Navigator.of(context).pop();
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPresetsTab(PartnerTokenColors tokens) {
    final _ToolboxPresetSource? source = _readPresetSource();
    if (source == null || source != _presetsSource) {
      return AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.listChecks,
        title: source == null ? '请返回后重新打开电脑工具箱' : '请刷新当前页面以读取预设',
      );
    }
    if (_loadingPresets && _presets.isEmpty) {
      return const AppLoadingState(message: '正在读取预设');
    }
    if (_presets.isEmpty) {
      return AppEmptyState(
        size: EmptyStateSize.section,
        icon: _error == null ? AppIcons.listChecks : AppIcons.error,
        title: _error ?? '暂无可用的智能体预设',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      itemCount: _presets.length,
      separatorBuilder: (_, _) => const RemoteDivider(),
      itemBuilder: (BuildContext context, int index) {
        final AgentPresetInfo preset = _presets[index];
        return RemotePaperItem(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      labelAgentPreset(preset),
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        fontWeight: FontWeight.w600,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  if (preset.isDefault)
                    const AppPill(label: '当前默认', tone: AppPillTone.primary),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                describeAgentPreset(preset),
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Wrap(
                spacing: AppSpacing.sm,
                children: <Widget>[
                  AppButton(
                    label: '查看定义',
                    icon: AppIcons.fileCode,
                    variant: AppButtonVariant.text,
                    size: AppButtonSize.small,
                    onPressed: () => unawaited(_previewPreset(source, preset)),
                  ),
                  if (!preset.isDefault && preset.broken == null) ...<Widget>[
                    AppButton(
                      label: '设为默认',
                      icon: AppIcons.check,
                      variant: AppButtonVariant.secondary,
                      size: AppButtonSize.small,
                      onPressed: () => unawaited(_setDefaultPreset(preset)),
                    ),
                  ],
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSkillsTab(PartnerTokenColors tokens) {
    final String q = _skillSearchCtrl.text.trim().toLowerCase();
    final List<SkillInfo> filtered = q.isEmpty
        ? _skills
        : _skills
              .where(
                (SkillInfo s) =>
                    s.name.toLowerCase().contains(q) ||
                    s.description.toLowerCase().contains(q),
              )
              .toList(growable: false);

    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.xs,
          ),
          child: RemoteSearchField(
            controller: _skillSearchCtrl,
            hint: '按名称或说明筛选电脑端技能',
            onChanged: (_) => _updateState(() {}),
          ),
        ),
        Expanded(
          child: _loadingSkills && _skills.isEmpty
              ? const AppLoadingState(message: '正在读取技能')
              : filtered.isEmpty
              ? AppEmptyState(
                  size: EmptyStateSize.section,
                  icon: _error == null ? AppIcons.toolbox : AppIcons.error,
                  title: _error ?? '暂无匹配的技能条目',
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.pageMargin,
                    AppSpacing.xs,
                    AppSpacing.pageMargin,
                    AppSpacing.xl,
                  ),
                  itemCount: filtered.length,
                  separatorBuilder: (_, _) => const RemoteDivider(),
                  itemBuilder: (BuildContext context, int index) {
                    final SkillInfo skill = filtered[index];
                    return RemotePaperItem(
                      onTap: () => unawaited(_showSkillSheet(skill)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  '/${skill.name}',
                                  style: TextStyle(
                                    fontSize: PartnerTypography.bodyMedium,
                                    fontWeight: FontWeight.w600,
                                    color: tokens.textPrimary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: AppSpacing.sm),
                              Text(
                                skill.modelInvocable ? '自动/手动' : '仅手动调用',
                                style: context.textTheme.bodySmall?.copyWith(
                                  color: tokens.textSecondary,
                                ),
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              Icon(
                                AppIcons.chevronRight,
                                size: AppIconSize.sm,
                                color: tokens.textSecondary,
                              ),
                            ],
                          ),
                          if (skill.description.isNotEmpty) ...<Widget>[
                            const SizedBox(height: AppSpacing.xs),
                            Text(
                              skill.description,
                              style: TextStyle(
                                fontSize: PartnerTypography.bodySmall,
                                color: tokens.textSecondary,
                              ),
                            ),
                          ],
                          if (skill.whenToUse != null &&
                              skill.whenToUse!.trim().isNotEmpty) ...<Widget>[
                            const SizedBox(height: AppSpacing.xs),
                            Text(
                              '适用场景：${skill.whenToUse!.trim()}',
                              style: TextStyle(
                                fontSize: PartnerTypography.caption,
                                color: tokens.textTertiary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
