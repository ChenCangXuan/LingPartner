part of 'partner_office.dart';

extension _OfficeThreadView on _ThreadState {
  Widget _buildThread(BuildContext context) {
    final row = _row;
    final newThread = _id == null;
    final lead = widget.lead;
    final status = _cached
        ? (_error == null ? '上次内容 · 正在更新' : '上次内容 · 只读')
        : switch (row?['state']) {
            'starting' || 'sending' => '正在提交',
            'submitted' => '已提交，等待开始',
            'running' => '正在执行',
            'waiting' => '等你决定',
            'answered' => lead == null ? '工具已回复' : '可以继续对话',
            'stopped' => '已停止',
            'failed' => '执行失败',
            _ => '结果待核实',
          };
    final canSend =
        row?['accepted'] != true &&
        !_busy &&
        _operation == null &&
        (newThread && _readyToStart ||
            row?['live'] == true &&
                (const {'answered', 'failed'}.contains(row?['state']) ||
                    (lead != null &&
                        const {'stopped', 'unknown'}.contains(row?['state']))));
    final running =
        !_cached && row?['state'] == 'running' && _operation == null;
    void showFiles() => _pushOfficePage(
      Navigator.of(context),
      PartnerOfficeFolderPicker(
        request: widget.request,
        root: widget.root,
        preview: widget.preview,
      ),
    );
    final color = context.tokenColors;
    final type = Theme.of(context).textTheme;
    return PrimaryPageScaffold(
      title: lead == null
          ? (newThread ? '新建会话' : row?['title'] as String? ?? '工作会话')
          : null,
      titleWidget: lead == null
          ? null
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LeadAvatar(
                  paletteKey: lead.paletteKey,
                  size: LeadAvatar.listSize,
                ),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        lead.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: type.titleMedium,
                      ),
                      Text(
                        '${widget.root['name']}${row == null || row['state'] == 'answered' ? '' : ' · $status'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: type.bodySmall?.copyWith(
                          color: color.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
      showBack: true,
      contentPadding: PageInset.pageMargin,
      menuItems: [
        if (lead != null && widget.onProfile != null)
          AppOverflowMenuItem(
            icon: AppIcons.users,
            label: '负责人资料',
            onTap: () => widget.onProfile!(lead.id),
          ),
        if (!newThread)
          AppOverflowMenuItem(
            icon: AppIcons.refresh,
            label: '刷新会话',
            onTap: _read,
          ),
        AppOverflowMenuItem(
          icon: AppIcons.folder,
          label: '工作区文件',
          onTap: showFiles,
        ),
      ],
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.preview case final work?)
            ConnectedComputerLine(preview: work),
          if (_busy || _reading && row == null) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              controller: _scroll,
              children: [
                if (newThread) ...[
                  const SizedBox(height: AppSpacing.lg),
                  PartnerSection(
                    title: '工作区',
                    child: PartnerActionRow(
                      title: widget.root['name'] as String,
                      icon: AppIcons.folder,
                      subtitle: widget.root['path'] as String?,
                    ),
                  ),
                  PartnerSection(
                    title: '执行工具',
                    trailing: AppButton(
                      label: '管理工具',
                      variant: AppButtonVariant.neutralText,
                      size: AppButtonSize.small,
                      onPressed: _busy || _loadingTools || _operation != null
                          ? null
                          : _manageTools,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_loadingTools) const LinearProgressIndicator(),
                        if (_catalog == null && !_loadingTools)
                          PartnerActionRow(
                            title: '重新读取工具',
                            icon: AppIcons.refresh,
                            onTap: _loadTools,
                          )
                        else if (_catalog?.options.isEmpty == true)
                          PartnerActionRow(
                            title: '接入执行工具',
                            subtitle: '这个工作区暂无可用工具。请核对电脑上的安装、登录和启用状态。',
                            icon: AppIcons.terminal,
                            onTap: _manageTools,
                          )
                        else if (_catalog != null)
                          AppChoiceField<String>(
                            key: const ValueKey('office.toolPicker'),
                            label: '电脑上的工具',
                            hint: '选择执行工具',
                            value: _provider,
                            options: _catalog!.options,
                            onChanged: _busy || _operation != null
                                ? null
                                : (tool) =>
                                      _updateView(() => _selectTool(tool)),
                          ),
                        if (_toolNotice case final notice?)
                          Padding(
                            padding: const EdgeInsets.only(top: AppSpacing.sm),
                            child: Text(
                              notice,
                              style: type.bodySmall?.copyWith(
                                color: color.textSecondary,
                              ),
                            ),
                          ),
                        if (_tool?.usesLocal == true)
                          OfficeLocalDshStatus(
                            tool: _tool!,
                            refresh: _loadTools,
                            request: widget.request,
                          )
                        else if (_provider == 'dsh' && _tool?.usable == true)
                          PartnerActionRow(
                            title: '允许执行和写入',
                            subtitle:
                                '${_tool!.target}\n仅向此工作区派发。需要审批时在 DSH 处理。',
                            trailing: Switch.adaptive(
                              value: _write,
                              onChanged: _busy || _operation != null
                                  ? null
                                  : (v) => _updateView(() => _write = v),
                            ),
                          )
                        else if (_provider == 'agy' && _tool?.usable == true)
                          PartnerActionRow(
                            title: '使用电脑上的账号权限',
                            subtitle:
                                '使用 Antigravity 当前模型，权限范围可能超出本文件夹。需要批准的操作会在对话里询问。',
                            trailing: Switch.adaptive(
                              value: _write,
                              onChanged: _busy
                                  ? null
                                  : (v) => _updateView(() => _write = v),
                            ),
                          )
                        else if (_provider == 'codex' &&
                            _tool?.usable == true) ...[
                          PartnerActionRow(
                            title: '模型与思考强度',
                            icon: AppIcons.terminal,
                            subtitle: _model == null
                                ? '使用工具当前配置'
                                : '$_model · $_effort',
                            onTap: _busy || _write ? null : _choose,
                          ),
                          PartnerActionRow(
                            title: '允许修改工作区文件',
                            subtitle:
                                (_tool?.data['writable'] == false
                                    ? '工作区已限制为只读'
                                    : null) ??
                                widget.root['writeReason'] as String? ??
                                (_model != null
                                    ? '所选模型仅支持独立只读检查'
                                    : _write
                                    ? '仅限所选文件夹'
                                    : '本次只读'),
                            trailing: Switch.adaptive(
                              value: _write,
                              onChanged:
                                  _model != null ||
                                      widget.root['writable'] == false ||
                                      _tool?.data['writable'] == false ||
                                      _operation != null ||
                                      _busy
                                  ? null
                                  : (v) => _updateView(() => _write = v),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ] else if (row != null) ...[
                  if (lead == null)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.md,
                      ),
                      child: Text(
                        '${widget.root['name']}  ·  ${_toolLabel(row['provider']) ?? '工具待确认'}  ·  $status',
                        style: type.bodySmall?.copyWith(
                          color: color.textSecondary,
                        ),
                      ),
                    ),
                  if (row['notice'] case final String note) Text(note),
                  if (row['accepted'] == true)
                    PartnerActionRow(
                      title: '这次交付已验收',
                      subtitle: '保留原版记录。新工作可以另开会话。',
                      icon: AppIcons.check,
                    )
                  else if (row['live'] != true && row['external'] != null)
                    PartnerActionRow(
                      title:
                          row['model'] == null && row['resumeBlocked'] == null
                          ? '重新连接原会话'
                          : '请在原工具中继续',
                      icon: AppIcons.refresh,
                      subtitle:
                          row['resumeBlocked'] as String? ??
                          (row['model'] == null
                              ? '先核对历史消息。不会重新发送上次的内容。'
                              : '指定的模型和思考强度暂时无法在这里恢复。'),
                      onTap:
                          _busy ||
                              _operation != null ||
                              row['model'] != null ||
                              row['resumeBlocked'] != null
                          ? null
                          : () => _act('resume'),
                    ),
                  if ((_before ?? 0) > 0)
                    AppButton(
                      label: '查看早先消息',
                      variant: AppButtonVariant.text,
                      onPressed: () => _read(history: true),
                    ),
                  for (final line in [
                    ..._earlier,
                    ...(row['lines'] as List).cast<OfficeData>(),
                  ]) ...[
                    _OfficeLine(line),
                    if (_works[line['workId']] case final OfficeData work)
                      _card(work),
                    if (line['attachments'] case final List files)
                      PartnerFileCards(
                        files: [
                          for (final file in files.cast<OfficeData>())
                            PartnerFileRevision(
                              name: file['name'] as String,
                              digest: file['digest'] as String,
                              size: file['size'] as int?,
                              load: () async {
                                final data = await _call(
                                  widget.request,
                                  _command({
                                    'action': 'preview',
                                    'id': _id,
                                    'root': widget.root['rootId'],
                                    'identity': widget.root['identityDigest'],
                                    'name': file['name'],
                                    'digest': file['digest'],
                                  }),
                                );
                                if (data['digest'] != file['digest']) {
                                  throw const FormatException();
                                }
                                return base64Decode(data['data'] as String);
                              },
                            ),
                        ],
                      ),
                  ],
                  for (final q
                      in (row['questions'] as List? ?? const [])
                          .whereType<OfficeData>())
                    PartnerSection(
                      title: q['kind'] == 'permission' ? '执行审批' : '需要补充',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(q['title'] as String, style: type.titleMedium),
                          Text(q['description'] as String),
                          for (final o
                              in (q['options'] as List).cast<OfficeData>())
                            PartnerActionRow(
                              title: o['label'] as String,
                              onTap: _busy
                                  ? null
                                  : () => _act(
                                      'answer',
                                      answer: {
                                        'request': q['id'],
                                        'kind': q['kind'],
                                        'option': o['id'],
                                      },
                                    ),
                            ),
                          if (q['acceptsText'] == true)
                            AppInput(
                              hint: '回复这条问题',
                              onSubmitted: (value) => _act(
                                'answer',
                                answer: {
                                  'request': q['id'],
                                  'kind': q['kind'],
                                  'text': value,
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.sm),
              child: Text(
                _error!,
                style: type.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          if (_operation != null)
            AppButton(
              label: '查结果',
              onPressed: _busy ? null : () => _act('receipt'),
            ),
          if (row?['accepted'] == true)
            AppButton(
              label: '另开会话',
              icon: AppIcons.add,
              onPressed: () => _openExecution(),
            )
          else
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
              child: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _input,
                builder: (_, value, _) {
                  final ready = canSend && value.text.trim().isNotEmpty;
                  return AppChatComposerField(
                    controller: _input,
                    actionRowContent: lead == null
                        ? newThread
                              ? Text(
                                  _tool?.usable == true
                                      ? '${_tool!.choiceLabel} · $_scopeLabel'
                                      : _tool?.waitingLocal == true
                                      ? '本机 DSH · ${_tool!.localStatus}'
                                      : _loadingTools
                                      ? '正在读取工具'
                                      : '尚未选择执行工具',
                                  style: type.bodySmall?.copyWith(
                                    color: color.textSecondary,
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                )
                              : null
                        : Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              AppButton(
                                label: '交办',
                                variant: AppButtonVariant.neutralText,
                                size: AppButtonSize.small,
                                onPressed: canSend && !_cached && !_reading
                                    ? () => _decide('delegate')
                                    : null,
                              ),
                              AppButton(
                                label: _write ? '这次可改写工作区文件' : '这次仅查看文件',
                                icon: _write
                                    ? AppIcons.editSquare
                                    : AppIcons.lock,
                                variant: AppButtonVariant.neutralText,
                                size: AppButtonSize.small,
                                onPressed:
                                    _busy || _operation != null || running
                                    ? null
                                    : () => _updateView(() => _write = !_write),
                              ),
                            ],
                          ),
                    focusNode: _focus,
                    hintText: newThread ? '说明这次要做的事' : '说点什么',
                    hasInput: ready,
                    multiline: value.text.contains('\n'),
                    isProcessing: running || _busy,
                    enabled: !_busy && _operation == null,
                    onSend: () {
                      if (ready) {
                        unawaited(_act(newThread ? 'start' : 'send'));
                      }
                    },
                    onStop: !_busy && running && row?['canStop'] == true
                        ? () => _act('stop')
                        : null,
                    tooltipAttach: '工作区文件',
                    attachIcon: AppIcons.folder,
                    onAttach: showFiles,
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _OfficeLine extends StatelessWidget {
  const _OfficeLine(this.data);
  final OfficeData data;
  @override
  Widget build(BuildContext context) {
    final mine = data['role'] == 'user';
    final tool = data['role'] == 'tool' || data['role'] == 'notice';
    if (tool) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: SelectableText(
          data['text'] as String,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: LayoutBuilder(
        builder: (context, size) => PartnerMessageBubble(
          message: PartnerMessage(
            text: data['text'] as String,
            fromPartner: !mine,
          ),
          screenWidth: size.maxWidth,
          loadedPack: null,
          labels: null,
          onConfirmCard: (_) {},
          onCancelCard: (_) {},
        ),
      ),
    );
  }
}
