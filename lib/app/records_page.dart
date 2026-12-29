import 'package:flutter/material.dart';

import '../business/notes/notes_workbench_controller.dart';
import '../business/record_repository.dart';
import '../data/db/databases.dart';
import '../services/file_library/file_storage_service.dart';
import '../services/file_library/material_intake.dart';
import '../services/file_library/original_image_cache.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_typography.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/primary_page_scaffold.dart';
import '../core/shell/shell_chrome_signal.dart';
import '../devtest/automation_keys.dart';
import 'file_library_list_page.dart';
import 'back_dispatcher.dart';
import 'notes_folder_scope.dart';
import 'notes_workbench_page.dart';

import '../core/platform/document_picker_channel.dart';

import 'package:dshpartner/widgets/common/partner_directory.dart';
import 'package:dshpartner/core/theme/app_icons.dart';

/// 笔记与资料库共用一个页头。只在当前页显示相应工具，两个列表分别保留阅读位置。
class RecordsPage extends StatefulWidget {
  const RecordsPage({
    super.key,
    required this.notesRepository,
    required this.recordRepository,
    required this.recordsDatabase,
    this.fileStorage,
    this.imageCache,
    this.initialTab = RecordsTab.notes,
  });

  final NotesWorkbenchRepository notesRepository;
  final RecordRepository recordRepository;
  final RecordsDatabase recordsDatabase;
  final FileStorageService? fileStorage;
  final OriginalImageCache? imageCache;
  final RecordsTab initialTab;

  @override
  State<RecordsPage> createState() => _RecordsPageState();
}

/// 记录页的两个二级页。
enum RecordsTab {
  notes('笔记'),
  library('资料库');

  const RecordsTab(this.label);

  final String label;
}

class _RecordsPageState extends State<RecordsPage> with BackHandlerMixin {
  late RecordsTab _tab = widget.initialTab;
  bool _notesSearchOpen = false;
  final _notesSearchFocus = FocusNode();
  final _notesFolderScope = ValueNotifier<String?>(null);

  void _toggleNotesSearch() {
    if (_notesSearchOpen) _notesSearchFocus.unfocus();
    setState(() => _notesSearchOpen = !_notesSearchOpen);
    if (_notesSearchOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _notesSearchOpen && _tab == RecordsTab.notes) {
          _notesSearchFocus.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _notesSearchFocus.dispose();
    _notesFolderScope.dispose();
    super.dispose();
  }

  void _selectTab(RecordsTab tab) {
    if (tab == _tab) return;
    if (_tab == RecordsTab.library) {
      FocusScope.of(context).unfocus();
      requestShellSelectionExit();
    }
    if (_tab == RecordsTab.notes) _notesSearchFocus.unfocus();
    setState(() => _tab = tab);
  }

  /// 系统返回：**资料库 → 笔记**（用户 2026-11-09 反馈第 8 条）。
  ///
  /// 「笔记 / 资料库」是页内 `IndexedStack` 切换，不是路由（契约 §12.6.2 要求
  /// 两页保活、各自记住滚动位置）。系统返回不问页内状态，没有这条时
  /// 用户在资料库里按返回会直接把应用退掉。
  /// 只有停在「资料库」子页时本页才消费返回（回「笔记」）。
  ///
  /// 覆写默认值（true）的理由同 `SettingsHost`：五个一级页同时注册在
  /// `BackDispatcher` 里，不加这个条件的话，用户在别的 tab 按返回会被
  /// 看不见的记录页悄悄把子页切回「笔记」。
  @override
  bool get isBackReachable => super.isBackReachable && _tab != RecordsTab.notes;

  @override
  bool handleBack() {
    if (_tab == RecordsTab.notes) return false;
    _selectTab(RecordsTab.notes);
    return true;
  }

  /// 资料库列表的刷新信号（入库成功后 +1）。
  ///
  /// ## 为什么只把 tick 加一不够（2026-11-06 实测根因）
  ///
  /// 判读原文 §6：添加资料成功后列表仍是「资料库还是空的」，必须重启才看见。
  ///
  /// `FileLibraryListPage.didUpdateWidget` 收到新 tick 时只做 `_reloadCounter++`
  /// 并让 `_computeLoaderKey()` 变——它把 `_stableLoader` 赋成 `_loadFiles`
  /// 这个**实例方法 tear-off**。Dart 里同一对象同一方法的两次 tear-off 是
  /// **相等**的（`_loadFiles == _loadFiles`），而 `RecordGridScaffold`
  /// 重查的判据正是 `widget.futureLoader != oldWidget.futureLoader`——
  /// 于是「key 变了、闭包没变、future 不重发」，列表原地不动。
  ///
  /// 处置：**换 key 强制重建这条子树**。重建 = 新 `State` = `initState` 里
  /// 重新 `widget.futureLoader()`，绕开上面那条相等性。代价是资料库的
  /// 搜索词/类型筛选会复位——添加资料是一次模态操作，可接受；
  /// 比「加了文件但列表不动」好得多。
  int _libraryReloadTick = 0;
  final _notes = GlobalKey<NotesWorkbenchPageState>();

  /// 二级页各自保留滚动位置：切走再切回不回到顶部。
  ///
  /// `IndexedStack` 保活两棵子树，代价是两个页面同时活着（各自持着自己的
  /// 数据订阅）。对本页可接受：两页的查询都是百级行。
  @override
  Widget build(BuildContext context) {
    final directory = DirectoryScope.maybeOf(context);
    final hasDirectory = directory != null;
    return Column(
      children: <Widget>[
        ValueListenableBuilder<bool>(
          valueListenable: shellNavHidden,
          builder: (context, navHidden, _) => ValueListenableBuilder<int>(
            valueListenable: shellSelectionCount,
            builder: (context, count, _) => AppTopBar(
              title: navHidden ? '已选 $count 项' : null,
              titleWidget: navHidden
                  ? null
                  : AppSegmentedControl.singleValue<RecordsTab>(
                      key: const ValueKey<String>('recordsTabSwitcher'),
                      placement: SegmentedPlacement.topBarCenter,
                      segments: [
                        for (final tab in RecordsTab.values)
                          SegmentItem(value: tab, label: tab.label),
                      ],
                      selectedValue: _tab,
                      onValueChanged: _selectTab,
                    ),
              centerTitleWhenPossible: true,
              liftMenuSurface: true,
              leading: navHidden
                  ? AppTopBarButton(
                      icon: AppIcons.close,
                      tooltip: '退出多选',
                      liftSurface: true,
                      onPressed: requestShellSelectionExit,
                    )
                  : hasDirectory
                  ? AppTopBarButton(
                      icon: AppIcons.panelLeft,
                      tooltip: '打开目录',
                      liftSurface: true,
                      onPressed: directory.attach(
                        context,
                        (close) => PartnerDirectory(
                          title: '记录',
                          onClose: close,
                          items: [
                            DirectoryAction('新建笔记', AppIcons.add, () {
                              _selectTab(RecordsTab.notes);
                              _notes.currentState?.openNewEditor();
                            }, key: AutomationKeys.notesCreate),
                            DirectoryAction(
                              '全部笔记',
                              AppIcons.noteDoc,
                              () {
                                _selectTab(RecordsTab.notes);
                                _notesFolderScope.value = null;
                              },
                              group: '笔记',
                              selected:
                                  _tab == RecordsTab.notes &&
                                  _notesFolderScope.value == null,
                            ),
                            DirectoryAction('笔记分组', AppIcons.folder, () {
                              _selectTab(RecordsTab.notes);
                              _notes.currentState?.openFolderSheet();
                            }, group: '笔记'),
                            DirectoryAction(
                              '资料库',
                              AppIcons.layers,
                              () => _selectTab(RecordsTab.library),
                              group: '收藏',
                              selected: _tab == RecordsTab.library,
                            ),
                            DirectoryAction(
                              '添加资料',
                              AppIcons.upload,
                              () => _addMaterial(context),
                              group: '收藏',
                              key: const ValueKey('records.import'),
                            ),
                          ],
                        ),
                      ),
                    )
                  : AppTopBarButton(
                      key: _tab == RecordsTab.notes
                          ? AutomationKeys.notesCreate
                          : const ValueKey('records.import'),
                      tooltip: _tab == RecordsTab.notes ? '写一条新笔记' : '添加资料',
                      liftSurface: true,
                      icon: AppIcons.add,
                      onPressed: () {
                        if (_tab == RecordsTab.notes) {
                          _notes.currentState?.openNewEditor();
                        } else {
                          _addMaterial(context);
                        }
                      },
                    ),
              menuItems: <AppOverflowMenuItem>[
                if (_tab == RecordsTab.notes && !navHidden && hasDirectory)
                  AppOverflowMenuItem(
                    icon: AppIcons.add,
                    label: '新建笔记',
                    onTap: () => _notes.currentState?.openNewEditor(),
                  ),
                if (_tab == RecordsTab.library && !navHidden)
                  AppOverflowMenuItem(
                    icon: AppIcons.upload,
                    label: '添加资料',
                    onTap: () => _addMaterial(context),
                  ),
                AppOverflowMenuItem(
                  icon: AppIcons.refresh,
                  label: '刷新',
                  onTap: () {
                    if (_tab == RecordsTab.notes) {
                      _notes.currentState?.refresh();
                    } else {
                      requestShellSelectionExit();
                      setState(() => _libraryReloadTick++);
                    }
                  },
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: _tab.index,
            children: <Widget>[
              Column(
                children: [
                  _NotesTools(
                    open: _notesSearchOpen,
                    onToggle: _toggleNotesSearch,
                    folder: _notesFolderScope,
                    onFolder: () => _notes.currentState?.openFolderSheet(),
                  ),
                  Expanded(
                    child: PageListEdge(
                      child: NotesWorkbenchPage(
                        key: _notes,
                        repository: widget.notesRepository,
                        recordRepository: widget.recordRepository,
                        showOwnTopBar: false,
                        embeddedHeader: (
                          searchOpen: _notesSearchOpen,
                          searchFocus: _notesSearchFocus,
                          folderScope: _notesFolderScope,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              FileLibraryListPage(
                // **换 key 才会真的重查**（见 `_libraryReloadTick` 注释）。
                key: ValueKey<String>('file_library_$_libraryReloadTick'),
                database: widget.recordsDatabase,
                storage: widget.fileStorage,
                cache: widget.imageCache,
                showOwnTopBar: false,
                reloadTick: _libraryReloadTick,
                // 空态里的主动作按钮要真能加到东西：把本页的入库流程
                // 交给资料库页，避免它自己再拼一条选文件的路径。
                onAddMaterial: () => _addMaterial(context),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 「添加资料」：**真选文件 + 真入库**（`12` §12.6.3）。
  ///
  /// 选文件这一步在本页（要 `BuildContext` 弹系统选择器）；入库本身交给
  /// [MaterialIntake]——手机 Worker 的「存入资料库」工具调的是同一个对象，
  /// 两处不会长出两套查重口径。
  ///
  /// **去重按 contentSha256**：同一个文件再存一次不会多出一行，而是提示
  /// 「已在资料库里」——那比默默多一行重复更接近用户预期。
  Future<void> _addMaterial(BuildContext context) async {
    final PickedDocument picked = await const DocumentPickerChannel()
        .pickFile();
    if (!context.mounted) return;
    if (picked.isCancelled) return;
    if (!picked.ok || picked.bytes == null) {
      AppToast.show(context, message: picked.message, type: ToastType.error);
      return;
    }

    try {
      final FileStorageService storage =
          widget.fileStorage ?? await FileStorageService.create();
      final MaterialIntakeResult result =
          await MaterialIntake(
            database: widget.recordsDatabase,
            storage: storage,
          ).intakeBytes(
            bytes: picked.bytes!,
            fileName: picked.name,
            mime: picked.mime,
            origin: MaterialIntakeOrigin.manual,
          );
      if (!context.mounted) return;
      if (!result.ok) {
        AppToast.show(
          context,
          message: result.code == 'empty' ? '这个文件是空的，没有可存的内容' : '入库失败，再试一次',
          type: ToastType.error,
        );
        return;
      }
      if (result.reused) {
        AppToast.show(
          context,
          message: '「${result.entry!.title}」已在资料库里',
          type: ToastType.warning,
        );
        return;
      }
      // **刷新列表**：入库事务已提交，这里只负责让列表重查。tick +1 会换掉
      // `FileLibraryListPage` 的 key，强制重建那棵子树——只加 tick 不换 key 时，
      // `_loadFiles` 的两次 tear-off 相等，`RecordGridScaffold` 判定
      // 「闭包没变，不重查」（判读 §6 的根因）。
      setState(() => _libraryReloadTick++);
      AppToast.show(context, message: '已加入资料库：${picked.name}');
    } catch (_) {
      if (!context.mounted) return;
      AppToast.show(context, message: '入库失败，再试一次', type: ToastType.error);
    }
  }
}

/// 工具只属于笔记页。工具区跟随本页保活，切到资料库时不占用资料的阅读高度。
class _NotesTools extends StatelessWidget {
  const _NotesTools({
    required this.open,
    required this.onToggle,
    required this.folder,
    required this.onFolder,
  });

  final bool open;
  final VoidCallback onToggle;
  final ValueNotifier<String?> folder;
  final VoidCallback onFolder;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
      child: Row(
        children: [
          Expanded(
            child: AppTapTarget(
              key: const ValueKey('records.notes.searchToggle'),
              borderRadius: BorderRadius.circular(context.shape.button),
              onTap: onToggle,
              child: SizedBox(
                height: PartnerTheme.sizeTouchTarget,
                child: Row(
                  children: [
                    const SizedBox(width: AppSpacing.sm),
                    Icon(
                      open ? AppIcons.close : AppIcons.search,
                      size: AppIconSize.md,
                      color: colors.textSecondary,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Flexible(
                      child: Text(
                        open ? '收起搜索' : '搜索笔记',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PartnerTypography.cardTitle(
                          colors,
                          color: colors.textSecondary,
                          weight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          ValueListenableBuilder<String?>(
            valueListenable: folder,
            builder: (_, path, _) =>
                NotesFolderButton(path: path, onPressed: onFolder),
          ),
        ],
      ),
    );
  }
}
