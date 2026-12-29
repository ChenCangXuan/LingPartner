part of 'partner_link_page.dart';

/// Everyday work enters here. Pairing and revocation remain in Settings.
Future<void> openComputerWork(
  BuildContext context, {
  bool create = false,
  PartnerPhoneWorkStatusReader? phoneWorkStatusReader,
  PartnerReceivedStore? receivedStore,
  ValueListenable<int>? receivedAccountRevision,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute<void>(
    builder: (_) => PartnerLinkPage(
      workOnly: true,
      compose: create,
      phoneWorkStatusReader: phoneWorkStatusReader,
      receivedStore: receivedStore,
      receivedAccountRevision: receivedAccountRevision,
    ),
  ),
);

extension _ComputerWork on _PartnerLinkPageState {
  Future<void> _readComputerWork(PartnerLinkCredential credential) async {
    final service = _resolveService();
    if (_busy || service == null || _readingBoard == _refreshGeneration) return;
    final work = PartnerWorkPreview(
      service,
      credential,
      accountProvider: _readVerifiedAccount,
    );
    final connector = widget.transportConnector;
    final generation = _refreshGeneration;
    bool current() =>
        mounted &&
        generation == _refreshGeneration &&
        _credential?.isSameCredential(credential) == true;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    _updateWork(() {
      _readingBoard = generation;
      _workStatus = _message = '正在读取电脑工作…';
      _phoneWorkRefresh++;
    });
    if (_usesRuntime && _preview == null) {
      unawaited(() async {
        try {
          final cache = await PartnerWorkCache.instance.readBoard(work);
          if (cache == null || !current() || _preview != null) {
            return;
          }
          _updateWork(() {
            _preview = cache.value;
            _previewSession = credential.sessionId;
            _boardSnapshot = true;
          });
        } on Object {
          // 缓存损坏不阻断正在进行的刷新。
        }
      }());
    }
    try {
      final preview = _usesRuntime
          ? await PartnerOfficeReads.board(work, connector)
          : await work.fetch(connector);
      if (!current()) return;
      _updateWork(() {
        _workStatus = service.workRoute?.lastConnection(credential) ?? '上次读取成功';
        _boardSnapshot = false;
        _preview = preview;
        _previewSession = credential.sessionId;
        _message = preview.items.isEmpty
            ? '电脑上暂无未完成的工作'
            : preview.more
            ? '当前授权仅支持工作摘要，重新完整配对可查看全部工作。'
            : '已读取电脑上的当前工作';
      });
      if (_usesRuntime) {
        unawaited(
          PartnerWorkCache.instance
              .writeBoard(work, preview, order: stamp)
              .catchError((Object _) {}),
        );
      }
    } on Object {
      if (!current()) return;
      final issue = await _addressIssue(work);
      if (!current()) return;
      _updateWork(() {
        _workStatus = issue ?? '本次未能读取工作。请确认电脑在线、连接设置有效，再刷新。';
        _message = widget.workOnly ? _workStatus : '未能读取工作，请检查上方的工作连接。';
      });
    } finally {
      if (mounted && _readingBoard == generation) {
        _updateWork(() => _readingBoard = null);
      }
    }
  }

  Future<void> _devices() async {
    await openPartnerLinkPage(context);
    if (mounted) await _refresh();
  }

  Future<void> _files(
    PartnerWorkEdits? edits, {
    PartnerReceivedTab initialTab = PartnerReceivedTab.available,
  }) => openPartnerReceived(
    context,
    inbox: edits?.actions == null
        ? null
        : PartnerResultInbox(
            edits!.actions!.preview,
            privateRoot: _workReceivedStore.privateRoot,
          ),
    connector: widget.transportConnector,
    workEdits: edits,
    store: _workReceivedStore,
    accountRevision: widget.receivedAccountRevision,
    initialTab: initialTab,
  );

  Widget _computerWork(PartnerWorkEdits? edits, PartnerLinkCredential? link) {
    final paired = link != null && edits?.actions != null;
    final reason = _status.endsWith('。') ? _status : '$_status。';
    if (widget.compose && edits != null) {
      return newPartnerWorkEditor(edits, initial: _idea);
    }
    final showing = _previewSession == link?.sessionId ? _preview : null;
    return PrimaryPageScaffold(
      showBack: true,
      title: widget.compose ? '新交办' : '电脑上的交办',
      menuItems: [
        if (paired)
          AppOverflowMenuItem(
            label: '刷新',
            icon: AppIcons.refresh,
            onTap: () => _readComputerWork(link),
          ),
        AppOverflowMenuItem(
          label: '设备与配对',
          icon: AppIcons.partnerComputer,
          onTap: _devices,
        ),
      ],
      contentPadding: PageInset.none,
      body: SettingsPageBody(
        children: [
          if (widget.compose)
            AppInput(
              key: const ValueKey('partner.work.deviceDraft'),
              label: '交办内容',
              hint: '要做什么，什么时候交付？',
              minLines: 5,
              maxLines: 9,
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              onChanged: (value) => _idea = value,
            ),
          if (!paired)
            SettingsCard(
              rows: [
                SettingsRow(
                  title: link == null ? '连接我的电脑' : '管理工作与交付权限',
                  subtitle: widget.compose
                      ? '连接后可以继续编辑这份草稿。'
                      : link == null
                      ? '$reason配对时选中「工作与交付」，就能在这里接着办。'
                      : '在配对时选择「工作与交付」，就能继续电脑上的交办。',
                  icon: AppIcons.partnerComputer,
                  onTap: _devices,
                ),
              ],
            ),
          if (!widget.compose) ...[
            if (paired && _usesRuntime)
              ConnectedComputerLine(
                preview: PartnerWorkPreview(
                  _resolveService()!,
                  link,
                  accountProvider: PartnerLinkRuntime.presenceProvider,
                ),
              ),
            if (paired && showing != null && showing.items.isNotEmpty) ...[
              if (_boardSnapshot)
                SettingsInfoRow(
                  label: '上次内容',
                  value: _readingBoard != null ? '正在更新' : '暂时离线',
                ),
              PartnerWorkCard(
                preview: showing,
                edits: edits,
                busy: _busy || _boardSnapshot,
                loadDetail: edits!.detail,
              ),
            ] else if (paired)
              SettingsCard(
                rows: [
                  if (_busy || _readingBoard != null)
                    const SettingsInfoRow(label: '正在读取电脑工作…', value: '')
                  else
                    SettingsRow(
                      title: showing == null ? '重新读取' : '暂无进行中的交办',
                      subtitle: showing == null ? _message : null,
                      icon: AppIcons.refresh,
                      onTap: () => _readComputerWork(link),
                    ),
                ],
              ),
            if (paired)
              PartnerRecentWorkCard(
                edits: edits!,
                readStatus:
                    widget.phoneWorkStatusReader ?? readPartnerPhoneWorkStatus,
                receivedStore: _workReceivedStore,
                active: !_busy,
                refreshToken: _phoneWorkRefresh,
                onOpenAvailable: () => _files(edits),
                onOpenReceived: () =>
                    _files(edits, initialTab: PartnerReceivedTab.received),
              ),
            if (paired && showing != null && showing.items.isNotEmpty)
              PartnerReplyCard(
                preview: edits!.actions!.preview,
                work: showing,
                connector: widget.transportConnector,
              ),
            SettingsCard(
              rows: [
                if (edits != null)
                  SettingsRow(
                    title: '新交办',
                    icon: AppIcons.editSquare,
                    onTap: () => openPartnerWorkEditor(context, edits),
                  ),
                SettingsRow(
                  title: '接收成品',
                  icon: AppIcons.download,
                  onTap: () => _files(edits),
                ),
                if (paired)
                  SettingsRow(
                    title: '请求与回执',
                    icon: AppIcons.receipt,
                    onTap: () => openPartnerWorkHistory(context, edits!),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
