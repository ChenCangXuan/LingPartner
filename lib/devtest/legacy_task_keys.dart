/// 旧工程 task UI 层引用的自动化 key（2026-11-10 迁入）。
///
/// ## 为什么单独一个文件，而不是并进 `lib/devtest/automation_keys.dart`
///
/// 本工程的 key 契约（`13` §13.7.4，K1–K4）要求：
/// - K1：key 格式 `<页面>.<用途>`（点分）——**旧工程是 snake_case**；
/// - K3：已发布的 key 不重命名。
///
/// 两套命名体系不能混在同一个类里：混了之后「本工程 key 长什么样」就没有唯一答案，
/// 下一个会话会照着旧的写新的。所以旧键单独一个类 `LegacyTaskKeys`，
/// **只服务 `lib/features/task/**`**，新代码一律用 `AutomationKeys`。
///
/// ## 值必须逐字保留
///
/// 这些字符串是旧工程自动化脚本的定位依据，**迁入时一个字符都不能改**。
/// 改了不会报错，只会让按 key 定位的脚本静默失效（`AGENTS` §0.7 记着
/// 「做了工具没有入口」是同一类失败）。
///
/// ## 删除条件
///
/// `lib/features/task/**` 里对 `AutomationKeys`（旧类名）的引用清零时，本文件可删。
/// 届时那些 key 或改用本工程 `AutomationKeys`，或由新的测试重新定义。
///
/// 生成方式：从 `C:\Projects\SymNex\lib\core\constants\automation_keys.dart` 逐字提取，
/// 只取本工程缺失的 79 个（本工程已有的 11 个不重复定义，避免两处同名不同值）。
library;

/// 旧工程 task UI 层的自动化 key 集合（snake_case，值逐字保留）。
abstract final class LegacyTaskKeys {
  LegacyTaskKeys._();

  // ---- 清单抽屉 / 分组 ----
  static const String taskDrawerOpen = 'task_drawer_open';
  static const String taskDrawerPanel = 'task_drawer_panel';
  static const String taskDropIndicator = 'task_drop_indicator';
  static const String taskDragOverlay = 'task_drag_overlay';
  static const String taskDragGhost = 'task_drag_ghost';

  // ---- 分组段（动态条目用 prefix 拼 id）----
  static const String taskGroupActionPrefix = 'task_group_action_';
  static const String taskGroupCreate = 'task_group_create';
  static const String taskGroupCreateField = 'task_group_create_field';
  static const String taskGroupHeaderPrefix = 'task_group_header_';
  static const String taskGroupManage = 'task_group_manage';
  static const String taskGroupManageRowPrefix = 'task_group_manage_row_';
  static const String taskGroupTabAll = 'task_group_tab_all';
  static const String taskGroupTabPrefix = 'task_group_tab_';

  // ---- 清单 ----
  static const String taskListChipPrefix = 'task_list_chip_';
  static const String taskListCreate = 'task_list_create';
  static const String taskListCreateField = 'task_list_create_field';
  static const String taskListManage = 'task_list_manage';
  static const String taskListRowIconPrefix = 'task_list_row_icon_';
  static const String customListPrefix = 'custom_list_';
  static const String smartListPrefix = 'smart_list_';

  // ---- 任务表单：动态前缀（补记，2026-11-10 第二轮清错时发现漏采）----
  //
  // 这 5 个是从 SymNex 逐字补的：第一轮只收了「具名」key，漏了这组
  // 「前缀 + 拼 id」的常量，导致 `task_sheet.dart` 里 33 处引用报未定义。
  static const String taskSheetIconPrefix = 'task_sheet_icon_';
  static const String taskSheetMorePrefix = 'task_sheet_more_';
  static const String taskSheetPillPrefix = 'task_sheet_pill_';
  static const String taskSheetSectionPrefix = 'task_sheet_section_';
  static const String taskSheetOrgOptionPrefix = 'task_sheet_org_option_';

  // ---- 任务层级 ----
  static const String taskHierarchyTogglePrefix = 'task_hierarchy_toggle_';

  // ---- 任务表单（task sheet）----
  static const String taskSheetBackToHalf = 'task_sheet_back_to_half';
  static const String taskSheetConfirm = 'task_sheet_confirm';
  static const String taskSheetDoneToggle = 'task_sheet_done_toggle';
  static const String taskSheetFocusEntry = 'task_sheet_focus_entry';
  static const String taskSheetGrabBar = 'task_sheet_grab_bar';
  static const String taskSheetOrgAddChild = 'task_sheet_org_add_child';
  static const String taskSheetOrgGroup = 'task_sheet_org_group';
  static const String taskSheetOrgList = 'task_sheet_org_list';
  static const String taskSheetOrgParent = 'task_sheet_org_parent';
  static const String taskSheetPillSumFocus = 'task_sheet_pill_sum_focus';
  static const String taskSheetPillSumMeta = 'task_sheet_pill_sum_meta';
  static const String taskSheetPillSumOrg = 'task_sheet_pill_sum_org';
  static const String taskSheetPillSumRelated = 'task_sheet_pill_sum_related';
  static const String taskSheetPillSumSchedule = 'task_sheet_pill_sum_schedule';
  static const String taskSheetPillSumStatus = 'task_sheet_pill_sum_status';
  static const String taskSheetSectionOrganization =
      'task_sheet_section_organization';

  // ---- 专注 ----
  static const String focusCancel = 'focus_cancel';
  static const String focusDurationPrefix = 'focus_duration_';
  static const String focusFinishEarly = 'focus_finish_early';
  static const String focusPauseResume = 'focus_pause_resume';
  static const String focusReviewOpen = 'focus_review_open';
  static const String focusReviewSheet = 'focus_review_sheet';
  static const String focusRunningBar = 'focus_running_bar';

  // ---- 底栏 / FAB ----
  static const String navBottomPrefix = 'nav_bottom_';

  /// 任务页的「新建任务」悬浮按钮（2026-11-10 补）。
  ///
  /// 迁入版 `TaskBoardPage` 在 SymNex 里靠外层壳的 FAB 新建；本工程删掉
  /// 自研清单页后壳层没有 FAB，于是本页自带一个。这个 key 给自动化与
  /// 走查定位用。
  static const String taskFabCreate = 'task_fab_create';
  static const String fabSmartInput = 'fab_smart_input';
  static const String fabSmartInputButton = 'fab_smart_input_button';
  static const String fabQuickBarFileLib = 'fab_quick_bar_file_lib';
  static const String fabQuickBarMoli = 'fab_quick_bar_moli';
  static const String fabQuickBarSmartInput = 'fab_quick_bar_smart_input';

  // ---- 墨理对话 ----
  static const String moliInputField = 'moli_input_field';
  static const String moliSendButton = 'moli_send_button';
  static const String moliSessionActions = 'moli_session_actions';
  static const String moliSessionTitleRow = 'moli_session_title_row';

  // ---- 智能录入 ----
  static const String smartInputPauseResume = 'btn_pause_resume';
  static const String smartInputAutoConfirmSettings =
      'btn_auto_confirm_settings';
  static const String smartInputFieldRowPrefix = 'field_';
  static const String smartInputFieldInputPrefix = 'smart_input_field_input_';

  // ---- 原始输入卡 ----
  static const String rawInputCardPrefix = 'raw_input_card_';
  static const String rawInputFailureFilter = 'raw_input_failure_filter';
  static const String rawInputRestorePrefix = 'raw_input_restore_';

  // ---- 笔记 ----
  static const String notesCreate = 'notes_create';
  static const String notesEditorContent = 'notes_editor_content';
  static const String notesEditorDelete = 'notes_editor_delete';
  static const String notesEditorMove = 'notes_editor_move';
  static const String notesEditorPreview = 'notes_editor_preview';
  static const String notesEditorSave = 'notes_editor_save';
  static const String notesEditorTitle = 'notes_editor_title';
  static const String notesEmptyState = 'notes_empty_state';
  static const String notesFolderTree = 'notes_folder_tree';
  static const String notesList = 'notes_list';
  static const String notesSearch = 'notes_search';
  static const String notesTypeManager = 'notes_type_manager';

  // ---- 按需视图 ----
  static const String onDemandView = 'on_demand_view';
  static const String onDemandViewClose = 'on_demand_view_close';
  static const String onDemandViewExpand = 'on_demand_view_expand';
  static const String onDemandViewSave = 'on_demand_view_save';

  // ---- 主题 ----
  static const String themePaletteEntry = 'theme_palette_entry';
  static const String themePaletteResetAll = 'theme_palette_reset_all';
  static const String themePresetOptionPrefix = 'theme_preset_option_';
  static const String themeSlotChipPrefix = 'theme_slot_chip_';
}
