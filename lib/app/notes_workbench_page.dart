import 'package:flutter/material.dart';

import '../business/notes/notes_workbench_controller.dart';
import '../business/record_repository.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../data/db/databases.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../core/theme/folio_tokens.dart';
import '../widgets/common/app_skeleton.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/day_index.dart';
import '../widgets/common/page_illustration.dart';
import '../widgets/common/story_art.dart';
import '../widgets/common/story_art_scope.dart';
import '../widgets/common/primary_page_scaffold.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/rich_markdown/markdown_preview_strip.dart';
import 'note_cover_session.dart';
import 'notes_editor_route.dart';
import 'note_row_art.dart';
import 'notes_filter_bar.dart';
import 'partner_clock_page.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

typedef NotesEmbeddedHeader = ({
  bool searchOpen,
  FocusNode searchFocus,
  ValueNotifier<String?> folderScope,
});

/// 笔记工作台（契约 `12` §12.6.2）。
/// 记录域**唯一**常驻文档管理面：文件夹树、统一列表、kind/type 过滤、全文
/// 搜索、新建/移动/重命名/删除。新增 record_type 只进入这里的过滤与列表，
/// **不生成专属路由**。
class NotesWorkbenchPage extends StatefulWidget {
  const NotesWorkbenchPage({
    super.key,
    required this.repository,
    required this.recordRepository,
    this.showOwnTopBar = true,
    this.embeddedHeader,
    this.noteCoverSession,
  });

  /// 只读聚合（列表、文件夹树、类型、kind）。
  final NotesWorkbenchRepository repository;

  /// 写入口（新建/编辑走这里，经门禁与 folderPath 校验）。
  final RecordRepository recordRepository;

  /// 是否自建顶栏。挂在「记录」页时传 false（顶栏由外面上提）。
  final bool showOwnTopBar;
  final NotesEmbeddedHeader? embeddedHeader;
  final NoteCoverSession? noteCoverSession;

  @override
  State<NotesWorkbenchPage> createState() => NotesWorkbenchPageState();
}

class NotesWorkbenchPageState extends State<NotesWorkbenchPage> {
  late NotesWorkbenchController _controller;
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _controller = NotesWorkbenchController(repository: widget.repository)
      ..addListener(_onChanged);
    _controller.initialize();
  }

  void _onChanged() {
    if (!mounted) return;
    final filter = _controller.filter;
    widget.embeddedHeader?.folderScope.value = filter.unfiledOnly
        ? '未归档'
        : filter.folderPath;
    setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _controller.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.showOwnTopBar) return _buildBody(context);
    return PrimaryPageScaffold(
      title: '笔记',
      showBack: false,
      // 页边距不由骨架施加：同一个 body 也被记录页以 showOwnTopBar:false
      // 复用（那里没有骨架），左右 16 只能留在 body 自己身上，否则两条
      // 入口会长出两种边距。
      contentPadding: PageInset.none,
      directoryAction: AppTopBarButton(
        key: AutomationKeys.notesFolderTree,
        tooltip: '按文件夹筛选',
        icon: AppIcons.folderTree,
        onPressed: openFolderSheet,
        liftSurface: true,
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    // 记录页的「＋」在统一顶栏，独立工作台保留悬浮入口。
    return Stack(
      children: <Widget>[
        Column(
          children: <Widget>[
            NotesFilterBar(
              controller: _controller,
              searchController: _searchController,
              onOpenFolder:
                  widget.showOwnTopBar || widget.embeddedHeader != null
                  ? null
                  : openFolderSheet,
              isEmbedded: !widget.showOwnTopBar,
              showSearch: widget.embeddedHeader?.searchOpen ?? true,
              searchFocus: widget.embeddedHeader?.searchFocus,
            ),
            if (_controller.filter.kind == 'diary')
              const Padding(
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  0,
                  AppSpacing.lg,
                  AppSpacing.sm,
                ),
                child: _PartnerDiaryBridgeCard(),
              ),
            Expanded(
              child: _RecordList(
                controller: _controller,
                recordRepository: widget.recordRepository,
                onCreate: openNewEditor,
                hasFloatingButton: widget.showOwnTopBar,
                noteCoverSession: widget.noteCoverSession,
              ),
            ),
          ],
        ),
        if (widget.showOwnTopBar)
          Positioned(
            right: AppSpacing.lg,
            bottom: AppSpacing.lg,
            child: SafeArea(
              top: false,
              child: FloatingActionButton(
                key: AutomationKeys.notesCreate,
                tooltip: '写一条新笔记',
                onPressed: openNewEditor,
                child: const Icon(AppIcons.add),
              ),
            ),
          ),
      ],
    );
  }

  Future<void> refresh() => _controller.refresh();

  /// 新建笔记：与「点开一条已有笔记」走同一条 push + 刷新链路。
  Future<void> openNewEditor() => openNotesEditor(
    context,
    widget.recordRepository,
    onChanged: _controller.refresh,
    noteCoverSession: widget.noteCoverSession,
  );

  /// 文件夹树（`07` §7.17 第 3 条：原底部抽屉改中央弹窗）。
  Future<void> openFolderSheet() async {
    await AppCenterDialog.show<void>(
      context,
      child: _FolderSheet(controller: _controller),
    );
  }
}

Future<void> _openPartnerDiary(BuildContext context) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (_) => const PartnerClockPage()),
  );
}

/// 「记录 -> 日记」快捷桥接卡：一键跳转至伙伴日记时间轴（[PartnerClockPage]）。
class _PartnerDiaryBridgeCard extends StatelessWidget {
  const _PartnerDiaryBridgeCard();

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      key: const ValueKey<String>('notes_partner_diary_entry'),
      inset: AppCardInset.compact,
      selection: AppCardSelection.paper,
      semanticsLabel: '打开伙伴日记与每日整理视图',
      onTap: () => _openPartnerDiary(context),
      child: Row(
        children: <Widget>[
          Icon(
            AppIcons.partnerDiary,
            size: AppIconSize.md,
            color: tokens.primaryText,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '伙伴日记与每日整理',
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyMedium,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '查看伙伴按日整理的近况与日常记录',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: tokens.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Icon(
            AppIcons.chevronRight,
            size: AppIconSize.sm,
            color: tokens.textTertiary,
          ),
        ],
      ),
    );
  }
}

class _RecordList extends StatefulWidget {
  const _RecordList({
    required this.controller,
    required this.recordRepository,
    required this.onCreate,
    required this.hasFloatingButton,
    this.noteCoverSession,
  });
  final bool hasFloatingButton;

  final NotesWorkbenchController controller;
  final RecordRepository recordRepository;
  final NoteCoverSession? noteCoverSession;

  /// 空态里的「写一条」：入口在顶栏或独立页浮动按钮，但空态也要能新建。
  final VoidCallback onCreate;

  @override
  State<_RecordList> createState() => _RecordListState();
}

class _RecordListState extends State<_RecordList> {
  /// 列表自己的滚动句柄：靠它判断「快到低了」。
  ///
  /// 不能用 `NotificationListener` 收全局滚动通知——同一个页面上还有过滤条
  /// 的横向滚动，两个方向的通知混在一起会误触发翻页。
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final ScrollPosition position = _scroll.position;
    // 距底 <= 阈值就预取：等真的滑到底再查，用户会先看到一屏空白。
    if (position.pixels >= position.maxScrollExtent - _kLoadMoreThreshold) {
      // **不 await、不判错**：`loadMore` 自己带单飞闸，重复调用是空操作；
      // 这里 await 会让滚动回调挂起一个 Future，滚动卡顿。
      widget.controller.loadMore();
    }
  }

  @override
  Widget build(BuildContext context) {
    final NotesWorkbenchController controller = widget.controller;
    final RecordRepository recordRepository = widget.recordRepository;
    final VoidCallback onCreate = widget.onCreate;
    if (controller.loading) {
      return Padding(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: ListView(
          children: <Widget>[
            for (int i = 0; i < 6; i++)
              const Padding(
                padding: EdgeInsets.only(bottom: AppSpacing.sm),
                child: AppSkeleton(height: FolioTokens.noteSkeleton),
              ),
          ],
        ),
      );
    }

    if (controller.searchReadFailed) {
      return AppErrorState(
        title: '暂时无法搜索笔记',
        description: '读取失败，请重试。',
        onRetry: controller.refresh,
      );
    }

    final visible = controller.records;

    if (visible.isEmpty) {
      final bool searching = controller.filter.isSearching;
      return AppEmptyState(
        key: AutomationKeys.notesEmptyState,
        title: searching ? '没有匹配的笔记' : '还没有笔记',
        description: searching ? '换个关键词试试' : '点「＋」开始',
        showIcon: searching,
        icon: searching ? AppIcons.searchEmpty : null,
        actionLabel: searching ? null : '写一条',
        onAction: searching ? null : onCreate,
      );
    }

    bool startsDay(int index) =>
        index == 0 ||
        !DateUtils.isSameDay(
          visible[index - 1].updatedAt.toLocal(),
          visible[index].updatedAt.toLocal(),
        );

    final bool showFooter = controller.hasMore;
    final int itemCount = visible.length + (showFooter ? 1 : 0);

    return ListView.separated(
      key: AutomationKeys.notesList,
      controller: _scroll,
      // 底部留白不是装饰：右下角浮着新建按钮，最后一条若贴着底边，
      // 用户永远看不到它的下半行。留白必须**大于**按钮直径，
      // 所以走 [_kListBottomClearance] 这一个具名常量，不再随手写数字。
      padding: EdgeInsets.fromLTRB(
        AppSpacing.lg,
        0,
        AppSpacing.lg,
        widget.hasFloatingButton ? _kListBottomClearance : AppSpacing.lg,
      ),
      itemCount: itemCount,
      separatorBuilder: (ctx, index) {
        final next = index + 1;
        if (next >= visible.length) return const SizedBox.shrink();
        final dayBreak = startsDay(next);
        return Divider(
          indent: dayBreak ? 0 : FolioTokens.folioWidth + AppSpacing.sm,
          thickness: FolioTokens.rule,
          height: FolioTokens.rule,
          color: dayBreak
              ? ctx.tokenColors.dividerLine
              : ctx.tokenColors.dividerSubtle,
        );
      },
      itemBuilder: (BuildContext ctx, int index) {
        if (index >= visible.length) {
          return const _ListFooter(key: ValueKey('notes_list_footer'));
        }
        final RecordV2Row row = visible[index];
        final NoteCoverSession coverSession =
            widget.noteCoverSession ?? NoteCoverSession.shared;
        Widget note([StoryMotif? motif, PageScene? coverScene]) => _NoteRow(
          record: row,
          motif: motif,
          coverScene: coverScene,
          firstOfDay: startsDay(index),
          onTap: () => openNotesEditor(
            context,
            recordRepository,
            onChanged: controller.refresh,
            recordId: row.id,
            noteCoverSession: coverSession,
          ),
        );
        if (index != 0 ||
            !identical(controller.repository.db, recordRepository.database)) {
          return note();
        }
        return NoteRowArt(
          database: controller.repository.db,
          row: row,
          session: coverSession,
          builder: (StoryMotif? motif, PageScene? coverScene) {
            if (motif == null && coverScene == null) return note();
            return LayoutBuilder(
              builder: (context, box) {
                final room =
                    box.maxWidth -
                    FolioTokens.folioWidth -
                    StoryArt.noteSize.width -
                    2 * AppSpacing.sm;
                if (room < PartnerTypography.bodySmall * 10 ||
                    !StoryArtScope.fits(
                      context,
                      row.title,
                      _noteRowTitleStyle(context.tokenColors),
                      room,
                    )) {
                  return note();
                }
                return note(motif, coverScene);
              },
            );
          },
        );
      },
    );
  }
}

/// 列表末格的「正在加载下一页」。
///
/// 只画转圈、不画「没有更多了」：笔记列表是活数据，到底提示在用户
/// 刚翻到底那一刻就出现「到底了」会让人以为后面真没了，而新写一条之后
/// 又变成有——两句话来回跳。安静地停住比反复断言更稳。
class _ListFooter extends StatelessWidget {
  const _ListFooter({super.key});

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Center(
        child: SizedBox(
          width: AppIconSize.md,
          height: AppIconSize.md,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ),
    );
  }
}

/// 距底多少像素开始预取下一页。
///
/// 200 是「大约两行笔记」的高度：提前两行开始查，用户滑到底时下一页
/// 通常已经在了，看不到空白。走具名常量是因为设计令牌门禁
/// （`scripts/check_design_tokens.py`）不接受裸数字。
const double _kLoadMoreThreshold = 200;

/// 列表底部留白：给右下角的新建按钮腾出视觉空间。
///
/// 96 = 按钮（56）+ 上下各一档 16 的呼吸 + 余量；走具名常量是因为
/// 设计令牌门禁（`scripts/check_design_tokens.py`）不接受裸数字。
const double _kListBottomClearance = 96;

TextStyle _noteRowTitleStyle(PartnerTokenColors tokens) =>
    PartnerTypography.readingTitle.copyWith(
      fontSize: PartnerTypography.titleMedium,
      color: tokens.textPrimary,
    );

class _NoteRow extends StatelessWidget {
  const _NoteRow({
    required this.record,
    required this.firstOfDay,
    required this.onTap,
    this.motif,
    this.coverScene,
  });
  final StoryMotif? motif;
  final PageScene? coverScene;
  final bool firstOfDay;

  final RecordV2Row record;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String preview = stripMarkdownForPreview(record.content).trim();
    final int charCount = preview.characters.length;
    final date = record.updatedAt.toLocal();
    final stamp =
        '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
    final meta = [
      if (record.kind != null) notesKindLabel(record.kind!),
      if (record.folderPath?.trim().isNotEmpty ?? false) record.folderPath!,
    ].join(' · ');
    final title = record.title.trim().isEmpty ? '未命名笔记' : record.title;
    return AppCard(
      key: ValueKey('${AutomationKeys.notesRowPrefix}${record.id}'),
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      semanticsLabel: '笔记 $title',
      onTap: onTap,
      child: Padding(
        padding: EdgeInsets.only(
          top: firstOfDay ? AppSpacing.lg : FolioTokens.entrySpace,
          bottom: FolioTokens.entrySpace,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width:
                  MediaQuery.textScalerOf(context)
                      .scale(PartnerTypography.caption) *
                  (FolioTokens.folioWidth / PartnerTypography.caption),
              child: firstOfDay
                  ? DayIndex(
                      date: date,
                      layout: DayIndexLayout.note,
                      foreground: tokens.textPrimary,
                      caption: date.year == DateTime.now().year
                          ? '${date.month}月'
                          : '${date.year}.${date.month}',
                      captionStyle: FolioTokens.caption(tokens),
                    )
                  : Text(stamp, style: FolioTokens.caption(tokens)),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: _noteRowTitleStyle(tokens),
                  ),
                  if (preview.isNotEmpty) ...[
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      preview,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                        height: AppSpacing.textLineHeightCompact,
                      ),
                    ),
                  ],
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    [
                      if (firstOfDay) stamp,
                      if (charCount > 0) '$charCount 字',
                      if (meta.isNotEmpty) meta,
                    ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: FolioTokens.caption(tokens),
                  ),
                ],
              ),
            ),
            if (motif != null || coverScene != null) ...[
              const SizedBox(width: AppSpacing.sm),
              SizedBox.fromSize(
                size: StoryArt.noteSize,
                child: coverScene == null
                    ? StoryArt(motif!)
                    : Center(
                        child: PageIllustration(
                          coverScene!,
                          width: StoryArt.noteSize.width,
                        ),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 文件夹树面板（可展开、不常驻占宽）。
class _FolderSheet extends StatelessWidget {
  const _FolderSheet({required this.controller});

  final NotesWorkbenchController controller;

  @override
  Widget build(BuildContext context) {
    final NotesWorkbenchFilter filter = controller.filter;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '按文件夹筛选',
              style: PartnerTypography.sectionTitleOf(
                context.tokenColors,
                size: PartnerTypography.titleMedium,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            _FolderRow(
              key: const ValueKey('${AutomationKeys.notesFolderNodePrefix}all'),
              title: '全部',
              selected: filter.folderPath == null && !filter.unfiledOnly,
              trailing: const Icon(AppIcons.layers, size: AppIconSize.sm),
              onTap: () {
                controller.clearFolder();
                Navigator.of(context).pop();
              },
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: controller.folderTree.length,
                itemBuilder: (BuildContext ctx, int index) {
                  final NotesFolderNode node = controller.folderTree[index];
                  return _FolderRow(
                    key: ValueKey(
                      '${AutomationKeys.notesFolderNodePrefix}${node.path}',
                    ),
                    indent: AppSpacing.md + node.depth * AppSpacing.md,
                    title: node.name,
                    selected: filter.folderPath == node.path,
                    trailing: Text(
                      '${node.count}',
                      style: PartnerTypography.monoNum(
                        context.tokenColors.textTertiary,
                        size: PartnerTypography.caption,
                        weight: FontWeight.w400,
                      ),
                    ),
                    onTap: () {
                      controller.setFolder(node.path);
                      Navigator.of(context).pop();
                    },
                  );
                },
              ),
            ),
            _FolderRow(
              key: const ValueKey(
                '${AutomationKeys.notesFolderNodePrefix}unfiled',
              ),
              title: '未归档',
              selected: filter.unfiledOnly,
              trailing: Text(
                '${controller.unfiledCount}',
                style: PartnerTypography.monoNum(
                  context.tokenColors.textTertiary,
                  size: PartnerTypography.caption,
                  weight: FontWeight.w400,
                ),
              ),
              onTap: () {
                controller.setFolder(null, unfiledOnly: true);
                Navigator.of(context).pop();
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({
    super.key,
    required this.title,
    required this.selected,
    required this.trailing,
    required this.onTap,
    this.indent = AppSpacing.md,
  });

  final String title;
  final bool selected;
  final Widget trailing;
  final VoidCallback onTap;
  final double indent;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return AppTapTarget(
      onTap: onTap,
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      child: DecoratedBox(
        decoration: smoothDecoration(
          color: selected ? tokens.primaryTint1 : Colors.transparent,
          radius: context.shape.listItemRadius,
        ),
        child: Padding(
          padding: EdgeInsets.only(
            left: indent,
            right: AppSpacing.md,
            top: AppSpacing.sm,
            bottom: AppSpacing.sm,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? tokens.primaryText : tokens.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              trailing,
            ],
          ),
        ),
      ),
    );
  }
}
