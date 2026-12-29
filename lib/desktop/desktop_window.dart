import 'dart:async';
import 'dart:ui' show AppExitResponse, FlutterView, PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../app/note_cover_picker.dart';
import '../app/runtime/app_runtime_container.dart';
import '../business/notes/note_cover_preferences.dart';
import '../business/notes/note_kind_labels.dart';
import '../core/config/appearance_settings.dart';
import '../core/platform/app_icon_channel.dart';
import '../core/extensions/context_extension.dart';
import '../core/config/app_edition.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_typography.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import 'companion/desktop_live_session.dart';
import 'companion/desktop_history.dart';
import 'companion/desktop_results.dart';
import 'companion/desktop_discussion_client.dart';
import '../widgets/common/app_button.dart';
import 'companion/desktop_phone_inbox.dart';
import 'companion/desktop_day.dart';
import 'companion/desktop_memory_panel.dart';
import 'companion/desktop_dsh_host.dart';
import 'desktop_app_icon_dialog.dart';
import 'desktop_frontend.dart';
import 'discussion/desktop_discussion.dart';
import 'desktop_appearance.dart';
import 'desktop_partner_link_sheet.dart';
import 'desktop_leads_window.dart';
import '../ui/partner/partner_collection.dart' show CollectionOpenResult;
import '../ui/partner/partner_context_anchor.dart';
import 'desktop_navigation.dart';
import 'desktop_shortcuts.dart';
import 'desktop_brand.dart';
import 'desktop_detail_frame.dart';
import 'desktop_note_editor_header.dart';
import 'desktop_note_reader.dart';
import 'desktop_note_file.dart';
import 'desktop_note_file_view.dart';
import 'desktop_note_portable.dart';
import 'desktop_note_sidebar.dart';
import 'desktop_shell.dart';
import 'companion/desktop_local_resume.dart';
import 'desktop_window_setup.dart';
import 'desktop_window_top_bar.dart';
import 'desktop_panes.dart';
import 'desktop_workspace_surface.dart';
import 'desktop_window_frame.dart';
import '../core/theme/app_icons.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_settings.dart';
import 'desktop_phone_flows.dart';
import 'desktop_data_startup.dart';
import 'desktop_library.dart';
import 'desktop_library_import.dart';
import 'desktop_workspace_changes.dart';
import 'desktop_directory.dart';
import 'partner/desktop_partner_page.dart';
import 'personal/desktop_personal_page.dart';
import 'desktop_workspaces_window.dart';
import 'desktop_works_page.dart';
import 'executors/codex_execution_port.dart';
import 'executors/desktop_execution_runtime.dart';
import 'local_rpc.dart';
import 'storage_root.dart';
import 'desktop_file_browser.dart';
import 'windows_launch.dart';
import 'windows_remote_session_bootstrap.dart';

part 'companion/desktop_setup.dart';
part 'desktop_window_notes.dart';
part 'desktop_window_parts.dart';
part 'desktop_window_association.dart';
part 'desktop_data_location.dart';
part 'desktop_window_companion.dart';
part 'desktop_quick_chat.dart';

class DesktopWindow extends StatefulWidget {
  const DesktopWindow({
    super.key,
    this.connect,
    this.dataStartup,
    this.pickWorkspaceFolder,
    this.appIconPlatform = const MethodChannelAppIconPlatform(),
    this.executionRuntime,
    this.shell,
    this.frontend = const DesktopFrontend(),
    this.live,
  });
  final Future<DesktopNotesConnection> Function()? connect;
  final DesktopDataStartup? dataStartup;
  final Future<String?> Function()? pickWorkspaceFolder;
  final AppIconPlatform appIconPlatform;
  final DesktopExecutionRuntime? executionRuntime;
  final DesktopShellController? shell;
  final DesktopFrontend frontend;
  final DesktopLiveSession? live;

  @override
  State<DesktopWindow> createState() => _DesktopWindowState();
}

class _DesktopWindowState extends State<DesktopWindow> {
  late final DesktopKeys _keys;

  @override
  void initState() {
    super.initState();
    _keys = DesktopKeys(widget.shell?.channel ?? 'preview');
    if (widget.shell != null) unawaited(_keys.load());
  }

  @override
  void dispose() {
    _keys.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DesktopKeyScope(
    keys: _keys,
    child: ValueListenableBuilder<AppearanceSettings>(
      valueListenable: appearanceNotifier,
      builder: (BuildContext context, AppearanceSettings appearance, _) =>
          buildDesktopMaterialApp(
            appearance: appearance,
            home: _PartnerWindow(
              widget.connect,
              widget.dataStartup,
              widget.pickWorkspaceFolder,
              widget.appIconPlatform,
              widget.executionRuntime,
              widget.shell,
              widget.frontend,
              widget.live,
            ),
          ),
    ),
  );
}

class _PartnerWindow extends StatefulWidget {
  const _PartnerWindow(
    this.connect,
    this.dataStartup,
    this.pickWorkspaceFolder,
    this.appIconPlatform,
    this.executionRuntime,
    this.shell,
    this.frontend,
    this.live,
  );
  final Future<DesktopNotesConnection> Function()? connect;
  final DesktopDataStartup? dataStartup;
  final Future<String?> Function()? pickWorkspaceFolder;
  final AppIconPlatform appIconPlatform;
  final DesktopExecutionRuntime? executionRuntime;
  final DesktopShellController? shell;
  final DesktopFrontend frontend;
  final DesktopLiveSession? live;
  @override
  State<_PartnerWindow> createState() => _PartnerWindowState();
}

class _PartnerWindowState extends State<_PartnerWindow> {
  static const _uuid = Uuid();
  final _directory = TextEditingController();
  DesktopKeys get _keys => DesktopKeyScope.of(context)!;
  final _quickPage = GlobalKey<DesktopPartnerPageState>();
  FlutterView? _quickView;
  bool _editingIdentity = false;
  bool _quickVisible = false, _quickPinned = false, _quickOpening = false;
  final _title = TextEditingController();
  final _body = TextEditingController();
  final _draftFiles = <DesktopPickedNoteFile>[];
  bool _hasNoteAttachments = false;
  final _focus = FocusNode();
  final _shortcutsFocus = FocusNode(debugLabel: 'desktop-window-shortcuts');
  final _items = <RpcValues>[];
  DesktopNotesConnection? _window;
  Future<void>? _opening;
  DirectoryPreview? _preview;
  UpgradePreview? _upgradePreview;
  bool _upgrade = false;
  String? _error, _id;
  int? _cursor;
  int _version = 0;
  bool _confirming = false;
  bool _relocating = false, _repairing = false, _hadStorage = false;
  bool _choosing = false, _busy = false, _dirty = false;
  DesktopSection _section = DesktopSection.partner;
  final _localTasks = PersonalSessionStore();
  final _personalPage = GlobalKey<DesktopPersonalPageState>();
  final _settingsPage = GlobalKey<DesktopSettingsState>();
  int _seenPersonalRevision = 0;
  final _discussionStore = DesktopDiscussionStateStore();
  final _partnerPage = GlobalKey<DesktopPartnerPageState>();
  final _collapsed = <DesktopPaneKind>{};
  bool _directoryOverlay = false;
  late final DesktopAlertAction _alertHandler = _prepareAlert;
  VoidCallback? _pendingAlert;

  bool _assigned = false;
  bool _library = false;
  bool _visitedLibrary = false;
  bool _visitedPersonal = false;
  bool _pairRequested = false, _returnAfterSetup = false, _wasPending = false;
  String? _leadId, _nextWork, _nextDraft;
  DesktopSection _returnTo = DesktopSection.work;
  bool _fromWorkspace = false;
  DesktopSection get _subpageParent =>
      _fromWorkspace ? DesktopSection.workspaces : _returnTo;
  final _workPage = GlobalKey<DesktopWorksPageState>();
  bool _visitedWork = false;
  bool _openingWorkConversation = false;
  Future<void>? _toolsReady;
  bool _loadedNotes = false;
  bool _reading = false;
  bool _directReader = false;
  bool _fromPartnerResult = false;
  bool _diagnosing = false;
  RpcValues? _pending;
  NoteCoverArt? _cover;
  String _kind = 'memo';
  DateTime? _noteDate;
  late final AppLifecycleListener _lifecycle;
  late final DesktopExecutionRuntime _executionRuntime;
  late final _localSessions = DesktopLocalSessions(_executionRuntime);

  @override
  void initState() {
    super.initState();
    widget.shell?.onQuickChat = _openQuickChat;
    widget.shell?.onQuickChatHidden = _quickHidden;
    widget.shell?.onQuickChatFiles = (paths) async {
      final page = _quickPage.currentState;
      if (_quickVisible &&
          page != null &&
          ModalRoute.isCurrentOf(page.context) == true) {
        await page.attachFiles(paths);
      }
    };
    _executionRuntime =
        widget.executionRuntime ??
        DesktopExecutionRuntime.fromRemotePort(
          () => AppRuntimeContainer.instance.remoteSessionPort,
        );
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async => !_busy && await _canLeave()
          ? AppExitResponse.exit
          : AppExitResponse.cancel,
    );
    widget.live?.shell = widget.shell;
    widget.live?.remoteReady = _remoteForWork;
    widget.live?.addListener(_onLiveChange);
    widget.shell?.prepareAlert = _alertHandler;
    _bindShell();
    if (widget.live != null && widget.shell == null) unawaited(_connect());
  }

  @override
  void dispose() {
    widget.shell?.onQuickChat = null;
    widget.shell?.onQuickChatHidden = null;
    widget.shell?.onQuickChatFiles = null;
    _unbindAlert();
    _unbindShell();
    widget.live?.removeListener(_onLiveChange);
    widget.live?.dispose();
    _lifecycle.dispose();
    unawaited(_localSessions.close());
    unawaited(_executionRuntime.close());
    if (widget.live != null) unawaited(disconnectDesktopDshHost());
    _window?.disconnect();
    _directory.dispose();
    _title.dispose();
    _draftFiles.clear();
    _body.dispose();
    _focus.dispose();
    _shortcutsFocus.dispose();
    super.dispose();
  }

  Future<bool> _canLeave({bool stoppingService = false}) async {
    final work = _workPage.currentState;
    final personal = _personalPage.currentState;
    if (work?.saving == true || personal?.saving == true || _confirming) {
      return false;
    }
    if (!await _canCloseTools() || !mounted) return false;
    final tasks = widget.frontend.personal ?? _localTasks;
    final temporaryTasks =
        !stoppingService && tasks is PersonalSessionStore && tasks.hasChanges;
    final drafts = <String>[
      if (_partnerPage.currentState?.hasDraft == true) '伙伴对话',
      if (_quickPage.currentState?.hasDraft == true) '快聊',
      if (_discussionStore.hasDrafts) '讨论',
      if (!stoppingService && personal?.hasDraft == true) '我的待办',
      if (work?.hasDrafts == true || _nextDraft?.isNotEmpty == true) '交办',
    ];
    if (drafts.isEmpty && !temporaryTasks) return _discard();
    if (_dirty) drafts.add('笔记');
    setState(() => _confirming = true);
    try {
      return await AppConfirmDialog.show(
            context,
            title: drafts.isEmpty && temporaryTasks
                ? '退出并清除临时待办？'
                : '放弃未保存的草稿？',
            content: [
              if (drafts.isNotEmpty) '${drafts.join('、')}中有未保存的内容。',
              if (temporaryTasks) '临时待办只保留到退出应用。',
            ].join(),
            confirmLabel: stoppingService
                ? '放弃并停止服务'
                : temporaryTasks && drafts.isEmpty
                ? '清除并退出'
                : '放弃并退出',
            cancelLabel: '留在这里',
            destructive: true,
            irreversible: true,
          ) ??
          false;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<bool> _checkTrayQuit() async {
    if (_busy || _confirming || _workPage.currentState?.saving == true) {
      return false;
    }
    return _canLeave();
  }

  Future<bool> _discard() async {
    if (!_dirty) return true;
    if (_confirming) return false;
    setState(() => _confirming = true);
    try {
      return await AppConfirmDialog.show(
            context,
            title: _pending == null ? '放弃未保存的修改？' : '保存结果尚未确认',
            content: _pending == null
                ? '离开会丢弃本次修改。'
                : '可先重试保存来核对结果。现在离开，尚未写入的修改可能丢失。',
            confirmLabel: '离开',
            cancelLabel: '留在这里',
            destructive: _pending == null,
            irreversible: _pending == null,
          ) ??
          false;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on StorageFailure catch (e) {
      _preview = null;
      _upgradePreview = null;
      if (e.code == 'database-upgrade-required') {
        _choosing = true;
        _upgrade = true;
      }
      _error = switch (e.code) {
        'connection-lost' => '未收到本机服务的确认，请重新连接并核对数据位置。',
        'default-unavailable' => '无法使用 Windows 默认位置。请为灵伙伴选择一个本机文件夹。',
        'invalid-path' => '请选择已有的本机文件夹，或输入完整路径。',
        'redirected' => '此位置包含链接，请直接选择磁盘上的实际文件夹。',
        'unavailable' when _choosing => '没有找到这个文件夹，请检查路径后重选。',
        'space' => '这个位置空间不足，请换一个目录。',
        'path-too-deep' =>
          '这个位置太深，LingPartner 在其中放不下本机数据。请改选更浅的文件夹，例如直接放在某个盘符根目录下的一个文件夹里。',
        'path-unusable' => '这个位置无法存放本机数据，请换一个可以正常读写的文件夹。',
        'busy' || 'writers-active' => '后台还有操作未完成，请稍后重试。',
        'database-upgrade-required' => null,
        'upgrade-requires-closed-records-only' ||
        'unsupported-records-upgrade' =>
          '此目录还包含其他资料或未关闭的数据库，暂时无法单独升级笔记。原目录未改动。',
        'source-changed' ||
        'copy-changed' ||
        'upgrade-data-changed' ||
        'upgrade-index-changed' => '资料发生变化或副本未通过核对，已停止升级。请检查原目录。',
        'missing-database' || 'invalid-database' => '已有数据库缺失或无法验证，请检查原盘或备份。',
        'wrong-volume' ||
        'wrong-root' ||
        'unavailable' => '找不到原来的数据目录，请重新连接原盘。',
        _ => '无法使用这个位置，请检查路径、权限及可用空间。',
      };
    } on LocalRpcError catch (e) {
      if (_upgrade && _window?.ready != true) {
        _resetSetup();
        _error = '未收到升级确认。请重新打开笔记，检查当前使用的目录。';
        return;
      }
      if (e == LocalRpcError.conflict ||
          e == LocalRpcError.denied ||
          e == LocalRpcError.tooLarge ||
          e == LocalRpcError.invalidParams) {
        _pending = null;
      }
      _error = switch (e) {
        LocalRpcError.conflict => '这条笔记已变更，请复制需要保留的内容后重新打开。',
        LocalRpcError.denied => '无法打开或修改这条笔记。',
        LocalRpcError.tooLarge => '此笔记超出当前窗口支持的长度。',
        _ => '后台没有确认结果，请重试。',
      };
    } on Object {
      _error = '无法打开本机资料，请检查灵伙伴后台后重试。';
      if (_window?.ready != true && !_choosing) {
        _resetSetup();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _update(VoidCallback change) => setState(change);

  void _resetSetup() {
    _pendingAlert = null;
    widget.live?.disconnect();
    _visitedPersonal = false;
    _window?.disconnect();
    _window = null;
    _section = DesktopSection.partner;
    _visitedWork = false;
    _loadedNotes = false;
    _library = _visitedLibrary = false;
    _fromPartnerResult = false;
    _assigned = false;
    _pairRequested = false;
    _leadId = _nextWork = _nextDraft = null;
    _reading = false;
    _choosing = false;
    _upgrade = false;
    _preview = null;
    _upgradePreview = null;
    _cover = null;
    _kind = 'memo';
    _noteDate = null;
    _directory.clear();
    if (!_dirty) _edit(null, '', '', 0);
  }

  Future<void> _list({bool more = false}) async {
    final result = await _window!.request('note.read', {
      'limit': 20,
      if (more) 'cursor': _cursor,
    });
    final firstVisit = !_loadedNotes;
    _loadedNotes = true;
    if (!more) _items.clear();
    _items.addAll((result['items'] as List).cast<RpcValues>());
    _cursor = result['cursor'] as int?;
    if (firstVisit &&
        mounted &&
        _id == null &&
        _items.isNotEmpty &&
        _canSplit(DesktopPaneKind.notes)) {
      await _loadNote(_items.first['noteId'] as String);
    }
  }

  bool get _ready => _window?.ready == true;
  bool get _showWork => _section == DesktopSection.work && _assigned;
  bool get _personal =>
      _section == DesktopSection.calendar ||
      (_section == DesktopSection.work && !_assigned);
  bool get _needsStorage =>
      (widget.live != null || !_personal) && _section != DesktopSection.partner;

  void _navigate(DesktopSection destination, {bool fromPartnerResult = false}) {
    if (_busy || _confirming || _relocating || _needsRecovery) return;
    _shortcutsFocus.requestFocus();
    if (destination == DesktopSection.execution &&
        _toolsReady == null &&
        widget.executionRuntime == null &&
        widget.shell != null) {
      _toolsReady = bootstrapWindowsRemoteSession();
    }
    setState(() {
      _error = null;
      _fromWorkspace =
          _section == DesktopSection.workspaces &&
          destination == DesktopSection.execution;
      if (!_section.nested && destination.nested) _returnTo = _section;
      if (destination == _section && !destination.nested) {
        _collapsed.remove(_paneKind);
      }
      _fromPartnerResult = fromPartnerResult;
      _section = destination;
      if (_showWork) _visitedWork = true;
      if (_personal) _visitedPersonal = true;
    });
    if (!_ready && _needsStorage && !_choosing && !_upgrade) {
      unawaited(_connect());
    } else if (_ready && destination == DesktopSection.notes && !_loadedNotes) {
      unawaited(_perform(_list));
    }
  }

  void _chooseBoard(bool assigned) {
    if (_busy || _confirming) return;
    _assigned = assigned;
    _navigate(DesktopSection.work);
  }

  void _openAssigned({String? workId, String? draft}) {
    if (_busy || _confirming) return;
    _nextWork = workId;
    _nextDraft = draft;
    _chooseBoard(true);
    _deliverWorkRoute();
  }

  void _deliverWorkRoute() {
    if (!_ready || !_showWork || (_nextWork == null && _nextDraft == null)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _workPage.currentState;
      if (!mounted || target == null || !_showWork) return;
      if (_nextWork case final id?) target.openWork(id);
      if (_nextDraft case final value?) target.startDraft(value);
      _nextWork = _nextDraft = null;
    });
  }

  void _askAbout(String title, {String? workId}) {
    _navigate(DesktopSection.partner);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _partnerPage.currentState?.askAbout(title, workId: workId);
    });
  }

  void _showLeads(String? id) {
    _leadId = id;
    _navigate(DesktopSection.leads);
  }

  void _pairFromHome() {
    if (_ready) {
      unawaited(_openPartnerLink());
    } else {
      _pairRequested = true;
      _navigate(DesktopSection.settings);
    }
  }

  Future<void> _openPartnerLink() async {
    final DesktopNotesConnection? connection = _window;
    if (_busy || connection?.ready != true) return;
    if (connection is! PartnerLinkControlConnection) {
      if (mounted) setState(() => _error = '当前连接不支持电脑配对。');
      return;
    }
    if (mounted) setState(() => _error = null);
    await DesktopPartnerLinkSheet.show(
      context,
      connection: connection as PartnerLinkControlConnection,
      allowAccountChanges: widget.frontend.allowAccountChanges,
    );
  }

  void _closeSubpage() => _navigate(_subpageParent);

  void _edit(
    String? id,
    String title,
    String body,
    int version, {
    NoteCoverArt? cover,
    String kind = 'memo',
    DateTime? date,
    bool hasAttachments = false,
  }) {
    _draftFiles.clear();
    _directReader = false;
    _hasNoteAttachments = hasAttachments;
    _title.text = title;
    _body.text = body;
    _id = id;
    _version = version;
    _cover = cover;
    _kind = kind;
    _noteDate = date;
    _dirty = false;
    _pending = null;
  }

  Future<void> _select(String? id, {bool create = false}) => _perform(() async {
    if (!await _discard() || !mounted) return;
    if (id == null) {
      _reading = false;
      _edit(create ? _uuid.v4() : null, '', '', 0);
      if (create) _focus.requestFocus();
      return;
    }
    await _loadNote(id);
  });

  Future<void> _loadNote(String id) async {
    final bool keepReading = _reading;
    final note = await _window!.request('note.read', {'noteId': id});
    if (mounted) {
      final Object? wire = note['cover'];
      final NoteCoverArt? cover = wire is String
          ? NoteCoverArt.fromWire(wire)
          : null;
      _edit(
        id,
        note['title'] as String,
        note['text'] as String,
        note['version'] as int,
        cover: cover,
        kind: _noteKind(note['kind']),
        date: _noteDateFrom(note, id),
        hasAttachments: note['hasAttachments'] == true,
      );
      // 带原件的已存笔记先给可点开的正文，保留编辑器里的原始 Markdown。
      _directReader =
          _hasNoteAttachments || _body.text.contains('attachment://');
      _reading = keepReading || _directReader;
    }
  }

  static String _noteKind(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : 'memo';

  void _openReading() {
    if (_busy ||
        _pending != null ||
        _id == null ||
        (_version == 0 && _draftFiles.isEmpty)) {
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _reading = true);
    _restoreShortcutFocus();
  }

  void _leaveReading() {
    if (!_reading) return;
    setState(() {
      _reading = false;
      _directReader = false;
    });
    _restoreShortcutFocus();
  }

  void _restoreShortcutFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _shortcutsFocus.requestFocus();
    });
  }

  void _handleEscape() {
    if (_fromPartnerResult) {
      _navigate(DesktopSection.partner);
      return;
    }
    if (_section != DesktopSection.notes) {
      _closeSubpage();
      return;
    }
    if (_library) {
      setState(() => _library = false);
      return;
    }
    if (_reading && !_directReader) {
      _leaveReading();
      return;
    }
    _select(null);
  }

  bool get _canShowDevelopmentDiagnostic =>
      CodexExecutionPort.developmentDiagnosticEnabled &&
      !_choosing &&
      !_upgrade;

  Future<void> _showDevelopmentDiagnostic() async {
    if (_diagnosing || !_canShowDevelopmentDiagnostic) return;
    setState(() => _diagnosing = true);
    String result;
    try {
      final connection = _window ??=
          await (widget.connect?.call() ?? WindowsLaunch.connect());
      await connection.codexSelfCheck();
      result = '本地协议自检通过，未连接 Codex。';
    } on Object {
      result = '本地协议自检未完成，请稍后重试。';
    }
    if (!mounted) return;
    setState(() => _diagnosing = false);
    if (!_canShowDevelopmentDiagnostic) return;
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '开发诊断',
      child: Text(result),
      actions: AppDialogActions.dismissOnly(
        label: '关闭',
        onDismiss: () => Navigator.of(context).pop(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide =
        MediaQuery.sizeOf(context).width >= PartnerLayout.compact &&
        MediaQuery.sizeOf(context).height >= 420;
    final kind = _paneKind;
    final expanded = _canSplit(kind) && !_collapsed.contains(kind);
    _deliverAlert();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reportDirectory();
    });
    return ViewAnchor(
      view: _quickSurface(),
      child: _withDataStatus(wide, _windowBody(context, wide, kind, expanded)),
    );
  }

  Widget _windowBody(
    BuildContext context,
    bool wide,
    DesktopPaneKind kind,
    bool expanded,
  ) {
    final root = _section.nested ? _returnTo : _section;
    final navigation = DesktopNavigation(
      wide: wide,
      section: root,
      onSelect: _navigate,
    );
    return CallbackShortcuts(
      bindings: {
        ...DesktopKeyScope.bindings(context, {
          DesktopAction.search: _searchDirectory,
          DesktopAction.directory: _openDirectory,
          for (final (index, section) in DesktopSection.roots.indexed)
            DesktopAction.values[index + 1]: () => _navigate(section),
          if (_ready && _section == DesktopSection.notes && !_library) ...{
            if (!_reading) DesktopAction.save: _save,
            DesktopAction.create: () => _select(null, create: true),
          },
        }),
        if (_fromPartnerResult ||
            _section.nested ||
            _section == DesktopSection.notes)
          const SingleActivator(LogicalKeyboardKey.escape): _handleEscape,
      },
      child: Focus(
        focusNode: _shortcutsFocus,
        autofocus: true,
        child: Scaffold(
          body: Flex(
            direction: wide ? Axis.horizontal : Axis.vertical,
            children: [
              if (wide) navigation else const DesktopBrand(),
              Expanded(
                key: const ValueKey('desktop.shell.pages'),
                child: DesktopPaneHost(
                  active: kind,
                  expanded: expanded,
                  wide: wide,
                  showDirectory: _showDirectory,
                  heading: _contextHeading(),
                  notice: _notice(),
                  child: _pages(),
                ),
              ),
              if (!wide) navigation,
            ],
          ),
        ),
      ),
    );
  }
}
