part of 'desktop_works_page.dart';

/// A work with verified results opens at its contents. Versions are local to
/// this selection. No old requirement ever gets a handle to the latest file.
class _WorkReader extends StatefulWidget {
  const _WorkReader({
    super.key,
    required this.owner,
    required this.detail,
    required this.links,
    required this.compact,
  });
  final DesktopWorksPageState owner;
  final RpcValues detail;
  final DesktopWorkLinks links;
  final bool compact;

  @override
  State<_WorkReader> createState() => _WorkReaderState();
}

class _WorkReaderState extends State<_WorkReader> {
  int? get _past => page._historicalRevision;
  String? _choice;
  bool _phone = false;
  DesktopWorksPageState get page => widget.owner;
  DesktopWorkLinks get links => widget.links;
  String get work => widget.detail['workId'] as String;
  String get title => _workLabel(widget.detail);
  DesktopWorkVersion get latest => links.versions.first;
  DesktopWorkVersion? get selected => _past == null
      ? latest
      : links.versions.where((v) => v.number == _past).firstOrNull;
  String? get fileName => _choice ?? links.resultNames.singleOrNull;

  void select(DesktopWorkVersion version) {
    setState(() {
      page._historicalRevision = version.number == latest.number
          ? null
          : version.number;
      _phone = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final version = selected;
    final name = fileName;
    if (version == null || _past != null) {
      return frame(
        actions: [
          AppButton(
            label: '返回第 ${latest.number} 版',
            size: AppButtonSize.small,
            onPressed: () => select(latest),
          ),
        ],
        content: ListView(
          primary: false,
          children: [
            Text(
              '历史版本',
              style: context.textTheme.labelLarge?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            Text('当时的要求', style: context.textTheme.headlineSmall),
            const SizedBox(height: AppSpacing.lg),
            SelectableText(
              version?.request ?? '此版本的要求已不可用。',
              style: context.textTheme.bodyLarge,
              contextMenuBuilder: AppTextSelectionMenu.editable,
            ),
            const Divider(height: AppSpacing.section),
            Text(
              (version?.request.runes.length ?? 0) >= 320
                  ? '历史要求最多显示前 320 个字，文件已随交办更新。'
                  : '此处保留当时的要求，文件已随交办更新。',
              style: context.textTheme.bodyMedium?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
          ],
        ),
      );
    }
    if (name == null) {
      return frame(
        fluid: true,
        content: ListView(
          primary: false,
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            for (final name in links.resultNames)
              PartnerActionRow(
                title: name,
                icon: AppIcons.fileDoc,
                onTap: () => setState(() => _choice = name),
              ),
          ],
        ),
        actions: [
          AppButton(
            label: '查看全部成果',
            size: AppButtonSize.small,
            onPressed: links.onOpenResults,
          ),
        ],
      );
    }
    return desktopResultPane(
      key: ValueKey((work, widget.detail['version'], name)),
      workId: work,
      request: links.readResult!,
      previewName: name,
      layout:
          ({
            required content,
            required actions,
            required file,
            required feedback,
          }) => frame(
            content: content,
            actions: actions,
            fluid: file?.sheet == true,
            feedback: feedback,
          ),
    );
  }

  Widget frame({
    required Widget content,
    List<Widget> actions = const [],
    bool fluid = false,
    String? feedback,
  }) {
    final compact = widget.compact;
    final historical = _past != null;
    final multiple = links.resultNames.length > 1;
    final name = fileName;
    final colors = context.tokenColors;
    final showList = !historical && multiple && name != null;
    final status = historical ? '历史要求' : '已交付';
    return DesktopDetailFrame(
      key: ValueKey((work, _past, _choice)),
      inspectorLabel: links.versions.length > 1 ? '版本与详情' : '交办详情',
      header: DesktopDetailHeader(
        title: title,
        leading: showList || compact
            ? IconButton(
                key: ValueKey(
                  showList ? 'desktop.work.backFiles' : 'desktop.work.listBack',
                ),
                tooltip: showList ? '返回文件列表' : '返回列表',
                icon: const Icon(AppIcons.chevronLeft),
                onPressed: showList
                    ? () => setState(() => _choice = null)
                    : page._backToList,
              )
            : null,
        caption: Wrap(
          spacing: AppSpacing.md,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              status,
              style: TextStyle(
                color: historical ? colors.textSecondary : colors.statusSuccess,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (!historical) Text(name ?? '共 ${links.resultNames.length} 个文件'),
            if (feedback != null) Text(feedback),
          ],
        ),
        actions: actions,
      ),
      trailing: compact
          ? null
          : IconButton(
              key: const ValueKey('desktop.work.close'),
              tooltip: '关闭交办',
              icon: const Icon(AppIcons.close, size: AppIconSize.lg),
              onPressed: page._busy ? null : page._closeDetail,
            ),
      inspector: inspector(context),
      child: DesktopDocumentSurface(fluid: fluid, child: content),
    );
  }

  Widget inspector(BuildContext context) {
    final lead = links.leadName ?? page._lead;
    final leadId = links.leadId ?? page._detail?['owner'] as String?;
    final current = selected;
    final window = page.widget;
    final type = Theme.of(context).textTheme;
    final colors = context.tokenColors;
    final issues = (widget.detail['requirementItems'] as List? ?? const [])
        .whereType<RpcValues>()
        .toList();
    return ListView(
      primary: false,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xl,
        vertical: AppSpacing.sm,
      ),
      children: [
        if (page._offline || page._error != null || links.runError != null)
          page._message(
            context,
            page._error ?? links.runError ?? '连接中断，当前内容可能已过时。',
            error: true,
          ),
        if (links.versions.length > 1)
          PartnerSection(
            title: '版本记录',
            child: Column(
              children: [
                for (final version in links.versions)
                  PartnerActionRow(
                    key: ValueKey('desktop.work.revision.${version.number}'),
                    title: '第 ${version.number} 版',
                    subtitle: _workDate(version.created),
                    selected: version.number == current?.number,
                    directoryEntry: true,
                    icon: version.number == latest.number
                        ? AppIcons.fileDoc
                        : AppIcons.history,
                    trailing: version.number == latest.number
                        ? Text(
                            '当前版',
                            style: type.bodySmall?.copyWith(
                              color: colors.textSecondary,
                            ),
                          )
                        : const SizedBox.shrink(),
                    onTap: () => select(version),
                  ),
              ],
            ),
          ),
        if (_past == null) ...[
          PartnerSection(
            title: '本次要求',
            trailing: links.versions.length == 1
                ? Text(
                    '第 ${latest.number} 版',
                    style: type.bodySmall?.copyWith(
                      color: colors.textSecondary,
                    ),
                  )
                : null,
            child: SelectableText(
              latest.request,
              style: type.bodyMedium?.copyWith(
                height: AppSpacing.textLineHeightRelaxed,
              ),
              contextMenuBuilder: AppTextSelectionMenu.editable,
            ),
          ),
          if (issues.isNotEmpty &&
              (issues.length > 1 ||
                  issues.first['text'] != latest.request ||
                  issues.first['state'] != 'verified'))
            page._materials(context, widget.detail, links),
          if (page._drafts.containsKey(work)) ...[
            page._message(context, '有未保存的修改'),
            SelectableText(
              page._drafts[work]!,
              contextMenuBuilder: AppTextSelectionMenu.editable,
            ),
          ],
        ],
        if (_past == null) ...[
          if (lead != null ||
              links.workspace != null ||
              links.versions.length == 1)
            PartnerSection(
              title: '交办信息',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (lead != null) Text('主办　$lead'),
                  if (links.workspace != null) Text(links.workspace!),
                  if (_workDate(current?.created) case final time?)
                    Text('$time 更新', style: type.bodySmall),
                ],
              ),
            ),
          if (links.threads.isNotEmpty)
            PartnerSection(
              title: '执行会话',
              child: WorkThreadList(
                threads: links.threads,
                onOpen: page._showThread,
              ),
            ),
          const Divider(height: AppSpacing.section),
          if (window.onAskAboutWork != null || window.onAsk != null)
            PartnerActionRow(
              key: const ValueKey('desktop.work.ask'),
              title: '问伙伴',
              icon: AppIcons.navConversation,
              onTap: () {
                final about = '交办的事「$title」 · 第 ${current?.number} 版';
                if (window.onAskAboutWork != null) {
                  window.onAskAboutWork!(work, about);
                } else {
                  window.onAsk!(about);
                }
              },
            ),
          if (lead != null && leadId != null && window.onDiscuss != null)
            PartnerActionRow(
              title: '问$lead',
              icon: AppIcons.user,
              onTap: () => window.onDiscuss!(work, title, leadId),
            ),
          if (links.onDiscuss != null || window.onDiscuss != null)
            PartnerActionRow(
              title: '讨论',
              icon: AppIcons.messages,
              onTap:
                  links.onDiscuss ?? () => window.onDiscuss!(work, title, null),
            ),
          if (window.allowPhoneQuestions)
            PartnerActionRow(
              title: _phone ? '收起手机问答' : '手机问答',
              icon: AppIcons.smartphone,
              onTap: () => setState(() => _phone = !_phone),
            ),
          if (_phone && window.allowPhoneQuestions)
            DesktopReplyPanel(
              request: window.request,
              workId: work,
              version: widget.detail['version'] as int,
              revision: page._revision,
            ),
          if (links.onPractices != null)
            PartnerActionRow(
              title: '长期约定',
              icon: AppIcons.fileDoc,
              onTap: links.onPractices,
            ),
          const Divider(height: AppSpacing.xl),
          PartnerActionRow(
            key: const ValueKey('desktop.work.reopen'),
            title: '重新打开',
            icon: AppIcons.undo,
            onTap: page._busy ? null : () => page._workAction('reopen'),
          ),
        ],
      ],
    );
  }
}
