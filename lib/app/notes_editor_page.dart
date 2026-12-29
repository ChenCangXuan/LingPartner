import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:gpt_markdown/gpt_markdown.dart' show InlinePattern;
import 'package:path_provider/path_provider.dart';

import '../business/folder_path.dart';
import '../business/notes/note_cover_preferences.dart';
import '../business/record_repository.dart';
import '../core/extensions/context_extension.dart';
import '../core/platform/document_picker_channel.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_typography.dart';
import '../data/db/databases.dart';
import '../data/db/db_names.dart' show PartnerPaths;
import '../features/remote_workbench/preview/pdf_pages_client.dart'
    show PreviewFileActionsChannel;
import '../services/export/note_share_exporter.dart';
import '../features/task/presentation/task_sheet/file_library_picker.dart'
    show showFileLibraryPicker;
import '../services/file_library/file_open_channel.dart';
import '../services/file_library/material_intake.dart';
import '../services/file_library/file_storage_service.dart';
import '../devtest/automation_keys.dart';
import '../ui/partner/partner_context_anchor.dart';
import '../ui/partner/top_bar_dual_action_capsule.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/note_materials_section.dart';
import '../widgets/common/partner_surface.dart' show PartnerActionRow;
import '../widgets/common/note_cover.dart';
import '../widgets/common/primary_page_scaffold.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../widgets/common/story_art.dart';
import '../widgets/common/story_art_scope.dart';
import 'note_cover_identity_watch.dart';
import 'note_cover_picker.dart';
import 'note_cover_session.dart';
import 'notes_filter_bar.dart' show notesKindLabel;
import 'runtime/app_runtime_container.dart';

import '../core/theme/app_icons.dart';

part 'notes_editor_export.dart';
part 'notes_editor_page_ui.dart';
part 'notes_editor_materials.dart';
part 'notes_editor_cover.dart';

/// 阅读、编辑与预览共用同一份 Markdown 源。
/// 路由只在成功保存或删除后返回写入结果，普通返回不触发列表刷新。
class NotesEditorPage extends StatefulWidget {
  const NotesEditorPage({
    super.key,
    required this.repository,
    this.recordId,
    this.noteCoverSession,
  });

  final RecordRepository repository;

  /// 已有记录 id；null = 新建。
  final String? recordId;
  final NoteCoverSession? noteCoverSession;

  @override
  State<NotesEditorPage> createState() => _NotesEditorPageState();
}

/// Returned only when an explicit edit or delete successfully changed the note.
enum NotesEditorResult { saved, deleted }

enum _NoteExportChoice { recover, partial, textOnly }

enum _EditorMode { read, edit, preview }

class _NotesEditorPageState extends State<NotesEditorPage> {
  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _contentController = TextEditingController();
  final TextEditingController _folderController = TextEditingController();

  final ScrollController _editorScroll = ScrollController();
  final ScrollController _readerScroll = ScrollController();
  final FocusNode _titleFocus = FocusNode();
  final FocusNode _bodyFocus = FocusNode();
  _EditorMode _mode = _EditorMode.edit;
  _NoteEditPosition? _editorPosition;
  double _readerOffset = 0;
  bool _editorVisited = false;
  String _kind = 'memo';
  RecordV2Row? _loaded;
  bool _loading = false;
  bool _saving = false;
  bool _sharing = false;
  bool _confirmingExit = false;
  NoteCoverArt? _coverArt;
  int _coverRequest = 0;
  StreamSubscription<RecordV2Row?>? _coverWatch;
  String? _coverWatchNoteId;
  DateTime? _coverWatchCreatedAt;
  NoteCoverIdentityWatch? _coverIdentityWatch;

  /// 资料引用被本页改动过一次就加一，让底部资料区重读（它自己写的时候不管这个）。
  int _materialsRevision = 0;
  TextSelection? _lastBodySelection;
  String _lastBodyText = '';
  final _pickedForBody = <String, FileLibraryEntryV2Row>{};

  /// 三个字段的「已保存基线」。
  ///
  /// 保存按钮只在**确有未保存改动**时出现，所以必须记住「上次落库是什么
  /// 样子」。新笔记基线为空串；打开已有记录时由 [_loadExisting] 写入读到的值。
  /// 拿控制器自己的 `text` 当基线是不行的：它跟着用户敲键一起变，
  /// 比较永远相等，按钮就永远不出现。
  String _baselineTitle = '';
  String _baselineFolder = '';
  String _baselineContent = '';
  String _baselineKind = 'memo';

  bool get _isNew => widget.recordId == null;

  /// 是否有未保存改动。标题与文件夹按 trim 比（用户多敲一个空格不算改动，
  /// 落库时也是 trim 的）；正文按原样比（Markdown 里行尾空格有意义）。
  bool get _isDirty =>
      _titleController.text.trim() != _baselineTitle ||
      _folderController.text.trim() != _baselineFolder ||
      _contentController.text != _baselineContent ||
      _kind != _baselineKind;

  @override
  void initState() {
    super.initState();
    _mode = _isNew ? _EditorMode.edit : _EditorMode.read;
    _editorVisited = _isNew;
    _loading = !_isNew;
    _titleController.addListener(_onFieldChanged);
    _folderController.addListener(_onFieldChanged);
    _contentController.addListener(_onFieldChanged);
    _bindNoteCoverIdentity();
    if (!_isNew) unawaited(_loadExisting());
  }

  void _showNoteCover(NoteCoverArt? art) {
    if (!mounted) return;
    final row = _loaded;
    if (art == null || row == null) {
      _stopNoteCoverWatch();
    } else {
      _watchNoteCover(row);
    }
    if (_coverArt != art) setState(() => _coverArt = art);
  }

  /// 敲键就要重算 [_isDirty]：保存按钮的显隐挂在它上面。
  void _onFieldChanged() {
    // 菜单和选择器可能抢走焦点，只复用同一份稿子最后一次有效选区。
    final body = _contentController.value;
    if (body.text != _lastBodyText) {
      _lastBodyText = body.text;
      _lastBodySelection = null;
    }
    if (body.selection.isValid && body.selection.end <= body.text.length) {
      _lastBodySelection = body.selection;
    }
    if (mounted) setState(() {});
  }

  Future<void> _loadExisting() async {
    final String? id = widget.recordId;
    if (id == null) return;
    // **先读全文**（§12.15 W1）：`readRecord` 同时把 id 记进读守卫。
    final RecordV2Row? row = await widget.repository.readRecord(id);
    if (!mounted) return;
    if (row == null) {
      setState(() => _loading = false);
      return;
    }
    final String folder = row.folderPath ?? '';
    setState(() {
      _loading = false;
      _loaded = row;
      _coverArt = null;
      _titleController.text = row.title;
      _contentController.text = row.content;
      _folderController.text = folder;
      _kind = row.kind ?? 'memo';
      // 基线必须跟着一起写：否则刚打开就显示「未保存改动」，
      // 用户会被一个凭空出现的保存按钮吓到。
      _baselineTitle = row.title.trim();
      _baselineFolder = folder.trim();
      _baselineContent = row.content;
      _baselineKind = _kind;
    });
    _startNoteCover(row);
  }

  @override
  void dispose() {
    _titleController.removeListener(_onFieldChanged);
    _folderController.removeListener(_onFieldChanged);
    _contentController.removeListener(_onFieldChanged);
    _titleController.dispose();
    _contentController.dispose();
    _folderController.dispose();
    _editorScroll.dispose();
    _readerScroll.dispose();
    _titleFocus.dispose();
    _bodyFocus.dispose();
    _disposeNoteCover();
    super.dispose();
  }

  bool get _hasNote => _isNew || _loaded != null;
  bool get _hasKind => (_loaded?.typeKey ?? 'note') == 'note';
  bool get _canPop =>
      !_saving &&
      !_confirmingExit &&
      !_isDirty &&
      (_mode == _EditorMode.read || (_isNew && _mode == _EditorMode.edit));

  _NoteEditPosition _captureEditor() => _NoteEditPosition(
    offset: _editorScroll.hasClients ? _editorScroll.offset : 0,
    title: _titleController.selection,
    body: _contentController.selection,
    focus: _titleFocus.hasFocus
        ? _titleFocus
        : _bodyFocus.hasFocus
        ? _bodyFocus
        : null,
  );

  void _restoreEditor(_NoteEditPosition? position) {
    if (position == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _mode != _EditorMode.edit) return;
      if (position.title.isValid) _titleController.selection = position.title;
      if (position.body.isValid) _contentController.selection = position.body;
      position.focus?.requestFocus();
      if (_editorScroll.hasClients) {
        final range = _editorScroll.position;
        _editorScroll.jumpTo(
          position.offset
              .clamp(range.minScrollExtent, range.maxScrollExtent)
              .toDouble(),
        );
      }
    });
  }

  void _showMode(_EditorMode next) {
    if (next == _mode || _saving || !_hasNote) return;
    if (_mode == _EditorMode.edit) {
      _editorPosition = _captureEditor();
      FocusScope.of(context).unfocus();
    } else if (_mode == _EditorMode.read && _readerScroll.hasClients) {
      _readerOffset = _readerScroll.offset;
    }
    setState(() {
      _editorVisited = _editorVisited || next == _EditorMode.edit;
      _mode = next;
    });
    if (next == _EditorMode.edit) _restoreEditor(_editorPosition);
    if (next == _EditorMode.read && _readerOffset > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _mode != _EditorMode.read ||
            !_readerScroll.hasClients) {
          return;
        }
        final range = _readerScroll.position;
        _readerScroll.jumpTo(
          _readerOffset
              .clamp(range.minScrollExtent, range.maxScrollExtent)
              .toDouble(),
        );
      });
    }
  }

  Future<void> _back() async {
    if (_saving || _confirmingExit || !mounted) return;
    if (_mode == _EditorMode.preview) {
      _showMode(_EditorMode.edit);
      return;
    }
    if (!_isDirty) {
      if (_mode == _EditorMode.edit && !_isNew) {
        _showMode(_EditorMode.read);
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      return;
    }
    final position = _mode == _EditorMode.edit
        ? _captureEditor()
        : _editorPosition;
    FocusScope.of(context).unfocus();
    setState(() => _confirmingExit = true);
    final discard = await AppConfirmDialog.show(
      context,
      title: '离开笔记？',
      content: '还有未保存的改动。不保存会丢弃这次修改。',
      confirmLabel: '不保存',
      cancelLabel: '继续编辑',
      destructive: true,
      irreversible: true,
    );
    if (!mounted) return;
    setState(() => _confirmingExit = false);
    if (discard == true) {
      Navigator.of(context).pop();
    } else if (discard == false && _mode != _EditorMode.edit) {
      _editorPosition = position;
      _showMode(_EditorMode.edit);
    } else if (_mode == _EditorMode.edit) {
      _restoreEditor(position);
    }
  }

  Future<void> _changeKind() async {
    if (_saving) return;
    final position = _captureEditor();
    FocusScope.of(context).unfocus();
    final next = await _pickNoteKind(context, _kind);
    if (!mounted) return;
    if (next != null) setState(() => _kind = next);
    _restoreEditor(position);
  }

  Future<void> _changeFolder() async {
    if (_saving) return;
    final position = _captureEditor();
    FocusScope.of(context).unfocus();
    final next = await _editNoteFolder(
      context,
      initial: _folderController.text,
      canClear: _baselineFolder.isEmpty,
    );
    if (!mounted) return;
    if (next != null) _folderController.text = next;
    _restoreEditor(position);
  }

  void _returnToSave() {
    _showMode(_EditorMode.edit);
  }

  List<AppOverflowMenuItem> _menu() => [
    AppOverflowMenuItem(icon: AppIcons.copy, label: '复制正文', onTap: _copyBody),
    if (_hasKind && _hasNote && _mode != _EditorMode.preview)
      AppOverflowMenuItem(
        icon: AppIcons.image,
        label: '插入图片或文件',
        onTap: _insertMaterial,
      ),
    if (!_isNew && _loaded != null) ...[
      if (_hasKind)
        AppOverflowMenuItem(
          icon: AppIcons.image,
          label: '题画封面',
          onTap: _chooseNoteCover,
        ),
      AppOverflowMenuItem(
        icon: AppIcons.aiSpark,
        label: '就此事问伙伴',
        onTap: _askPartner,
      ),
      AppOverflowMenuItem(
        icon: AppIcons.paperclip,
        label: '挂资料',
        onTap: _attachMaterial,
      ),
      AppOverflowMenuItem(
        icon: AppIcons.download,
        label: '导出 Markdown',
        onTap: () => _share(portable: true),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.share,
        label: _isDirty ? '分享这一篇（已保存版本）' : '分享这一篇',
        onTap: _share,
      ),
      AppOverflowMenuItem(
        icon: AppIcons.delete,
        label: '删除',
        isDestructive: true,
        onTap: _confirmDelete,
      ),
    ] else if (_isNew)
      AppOverflowMenuItem(
        icon: AppIcons.check,
        label: _mode == _EditorMode.edit ? '保存' : '回编辑保存',
        onTap: _mode == _EditorMode.edit ? _save : _returnToSave,
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final showEdit = _mode == _EditorMode.read && _hasNote;
    final scale = MediaQuery.textScalerOf(context);
    final String title = switch (_mode) {
      _EditorMode.read => _isNew ? '新笔记' : '笔记',
      _EditorMode.edit => _isNew ? '新笔记' : '编辑笔记',
      _EditorMode.preview =>
        scale.scale(PartnerTypography.titleLarge) > PartnerTypography.h2
            ? '预览'
            : 'Markdown 预览',
    };
    return PopScope<NotesEditorResult>(
      canPop: _canPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_back());
      },
      child: PrimaryPageScaffold(
        title: title,
        topBar: AppTopBar(
          title: title,
          centerTitleWhenPossible: true,
          leading: AppTopBarButton.back(
            context,
            liftSurface: true,
            onPressed: () => unawaited(_back()),
          ),
          rightSlot: showEdit
              ? AppTopBarRightSlot.dual
              : AppTopBarRightSlot.single,
          trailing: showEdit
              ? TopBarDualActionCapsule(
                  capsuleKey: const ValueKey('notes.read.actions'),
                  leftButtonKey: const ValueKey('notes.read.edit'),
                  moreButtonKey: const ValueKey('notes.read.more'),
                  leftIcon: AppIcons.edit,
                  leftLabel: _editorVisited ? '继续编辑' : '编辑',
                  liftSurface: true,
                  onTapRemote: (_) => _showMode(_EditorMode.edit),
                  onLongPressRemote: (_) => _showMode(_EditorMode.edit),
                  moreMenuItems: _menu(),
                )
              : null,
          liftMenuSurface: true,
          menuItems: showEdit ? const [] : _menu(),
        ),
        contentPadding: PageInset.none,
        body: Column(
          children: [
            Expanded(
              child: ListenableBuilder(
                listenable: StoryArtScope.shared,
                builder: (BuildContext context, Widget? _) {
                  final StoryMotif? readingArt =
                      _mode == _EditorMode.read &&
                          !_isNew &&
                          _loaded != null &&
                          !_isDirty
                      ? StoryArtScope.shared.noteArt(
                          widget.repository.database,
                          _loaded!,
                        )
                      : null;
                  return IndexedStack(
                    index: _mode.index,
                    sizing: StackFit.expand,
                    children: [
                      // 不在敲键时重复解析隐藏的 Markdown 或重读资料。
                      if (_mode != _EditorMode.read)
                        const SizedBox.shrink()
                      else if (_loading)
                        const Center(child: CircularProgressIndicator())
                      else if (!_hasNote)
                        const AppEmptyState(
                          title: '找不到这条笔记',
                          icon: AppIcons.noteDoc,
                        )
                      else
                        _reading(preview: false, art: readingArt),
                      if (_editorVisited)
                        ExcludeFocus(
                          excluding: _mode != _EditorMode.edit,
                          child: _editor(),
                        )
                      else
                        const SizedBox.shrink(),
                      if (_mode == _EditorMode.preview)
                        _reading(preview: true, art: null)
                      else
                        const SizedBox.shrink(),
                    ],
                  );
                },
              ),
            ),
            if (_mode == _EditorMode.edit)
              _NoteActions(
                actions: [
                  AppButton(
                    key: const ValueKey('notes.editor.preview.open'),
                    label: '预览排版',
                    iconData: AppIcons.observation,
                    variant: AppButtonVariant.neutralText,
                    onPressed: _saving
                        ? null
                        : () => _showMode(_EditorMode.preview),
                  ),
                  _noteAction(
                    key: const ValueKey('notes.editor.read.open'),
                    label: '阅读',
                    onPressed: _saving
                        ? null
                        : () => _showMode(_EditorMode.read),
                  ),
                  if (_isDirty)
                    _noteAction(
                      key: AutomationKeys.notesEditorSave,
                      label: _saving ? '保存中' : '保存',
                      variant: AppButtonVariant.primary,
                      onPressed: _saving ? null : _save,
                    ),
                ],
              )
            else if (_mode == _EditorMode.preview)
              _NoteActions(
                actions: [_noteAction(label: '回到编辑', onPressed: _returnToSave)],
              ),
          ],
        ),
      ),
    );
  }

  Widget _reading({required bool preview, StoryMotif? art}) => _NoteReading(
    preview: preview,
    dirty: _isDirty,
    title: _titleController.text.trim(),
    kind: _hasKind ? notesKindLabel(_kind) : null,
    folder: _folderController.text.trim(),
    body: _contentController.text,
    inlineBody: _contentController.text.toLowerCase().contains('attachment://')
        ? _NoteInlineBody(
            key: ValueKey(_materialsRevision),
            body: _contentController.text,
            repository: widget.repository,
            recordId: widget.recordId,
            picked: Map.unmodifiable(_pickedForBody),
          )
        : null,
    scroll: preview ? null : _readerScroll,
    art: preview ? null : art,
    cover: _isNew ? null : _coverArt,
    noteDate: _loaded?.occurredAt ?? _loaded?.updatedAt,
    materials: !preview && !_isNew
        ? NoteMaterialsSection(
            database: widget.repository.database,
            recordId: widget.recordId!,
            revision: _materialsRevision,
            inlineIds: _inlineIds(_contentController.text),
            onChanged: () {
              if (mounted) setState(() => _materialsRevision++);
            },
          )
        : null,
  );

  Widget _editor() => _NoteEditing(
    scroll: _editorScroll,
    title: _titleController,
    titleFocus: _titleFocus,
    body: _contentController,
    bodyFocus: _bodyFocus,
    kind: _hasKind ? notesKindLabel(_kind) : null,
    folder: _folderController.text.trim(),
    dirty: _isDirty,
    enabled: !_saving,
    onKind: _changeKind,
    onFolder: _changeFolder,
  );

  Future<void> _save() async {
    if (_saving || _mode != _EditorMode.edit || !_isDirty) return;
    final String title = _titleController.text.trim();
    if (title.isEmpty) {
      _toast('标题不能为空', isError: true);
      return;
    }
    final folder = FolderPathRules.normalize(_folderController.text);
    if (folder.ok && folder.path == null && _baselineFolder.isNotEmpty) {
      _toast('暂不能移到未归档，请填写文件夹路径', isError: true);
      return;
    }
    // folderPath 的合法性由 RecordRepository 校验（它返回稳定错误码）。
    setState(() => _saving = true);
    try {
      final r = await _saveWithMaterials(
        repository: widget.repository,
        existing: _loaded,
        recordId: widget.recordId,
        title: title,
        folder: _folderController.text.trim(),
        content: _contentController.text,
        kind: _kind,
        picked: _pickedForBody,
      );
      if (!mounted) return;
      if (!r.ok) {
        _toast(r.message, isError: true);
        return;
      }
      _toast('已保存');
      Navigator.of(context).pop(NotesEditorResult.saved);
    } on _NoteMaterialChanged {
      if (mounted) _toast('资料已变动，请重新选择后再保存', isError: true);
    } on Exception {
      if (mounted) _toast('笔记未保存，草稿仍在，请稍后重试', isError: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _confirmDelete() async {
    if (_saving) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '删除这条笔记',
      content: '删除后这条笔记会从记录里移除。',
      confirmLabel: '删除',
      destructive: true,
      irreversible: true,
    );
    if (confirmed != true) return;

    final RecordV2Row? record = _loaded;
    if (record == null) return;
    final RecordWriteResult r = await widget.repository.deleteRecord(record.id);
    if (!mounted) return;
    if (!r.ok) {
      _toast(r.message, isError: true);
      return;
    }
    _toast('已删除');
    Navigator.of(context).pop(NotesEditorResult.deleted);
  }

  Future<void> _insertMaterial() async {
    if (_saving || !_hasKind || !_hasNote) return;
    final editing = _mode == _EditorMode.edit;
    final position = editing ? _captureEditor() : _editorPosition;
    final draft = _contentController.text;
    final db = widget.repository.database;
    var inserted = false;
    try {
      final id = await showFileLibraryPicker(
        context,
        db,
        subtitle: '选择后可插在光标处或指定段落后，保存笔记时生效',
      );
      if (!mounted || id == null) return;
      final row = await _liveMaterial(db, id);
      if (!mounted) return;
      if (row == null) {
        _toast('这份资料已经移除，请重新选择', isError: true);
        return;
      }
      final where = await _chooseInsertPosition(
        context,
        draft,
        position?.body.isValid == true ? position!.body : _lastBodySelection,
        row.title,
      );
      if (!mounted || where == null || _saving) return;
      if (draft != _contentController.text) {
        _toast('正文有变化，请重新选择插入位置', isError: true);
        return;
      }
      final link = PortableNoteAttachment.markdownLink(
        row.id,
        row.title,
        image: row.fileType == 'image',
      );
      final offset = where.offset;
      final gap = draft.contains('\r\n') ? '\r\n\r\n' : '\n\n';
      final prefix = where.paragraph ? gap : '';
      final suffix =
          where.paragraph &&
              offset < draft.length &&
              !draft
                  .substring(offset)
                  .startsWith(RegExp(r'^(?:\r?\n[ \t]*){2}'))
          ? gap
          : '';
      final updated = draft.replaceRange(offset, offset, '$prefix$link$suffix');
      final start = offset + prefix.length;
      if (!PortableNoteAttachment.inlineReferences(updated)
          .any((r) => r.start == start && r.id == id)) {
        _toast('这里是代码或链接，请在普通正文处插入', isError: true);
        return;
      }
      _pickedForBody[id] = row;
      final caret = TextSelection.collapsed(offset: start + link.length);
      _contentController.value = TextEditingValue(
        text: updated,
        selection: caret,
      );
      inserted = true;
      if (!editing) {
        _editorPosition = null;
        _showMode(_EditorMode.edit);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _mode != _EditorMode.edit) return;
        _bodyFocus.requestFocus();
        if (_contentController.text == updated) {
          _contentController.selection = caret;
        }
      });
    } on Exception {
      if (mounted) _toast('暂时读不到这份资料，请重新选择', isError: true);
    } finally {
      if (!inserted && editing && mounted && draft == _contentController.text) {
        _restoreEditor(position);
      }
    }
  }

  /// 挂一份资料到这篇：从资料库选，选完立刻写引用。
  ///
  /// **只写引用，不动正文**，所以不参与「有未保存改动才提示保存」那条路；
  /// 用户正在编辑的稿子一个字节都不会被碰。
  Future<void> _attachMaterial() async {
    final String? id = widget.recordId;
    if (id == null || id.trim().isEmpty) return;
    final RecordsDatabase db = widget.repository.database;
    final String? libraryId = await showFileLibraryPicker(
      context,
      db,
      subtitle: '立即挂到笔记篇末，正文保持原样',
    );
    if (libraryId == null || !mounted) return;
    final MaterialLinkResult linked = await NoteMaterialLinker(database: db)
        .attach(recordId: id, libraryId: libraryId);
    if (!mounted) return;
    if (!linked.ok) {
      _toast(switch (linked.code) {
        'record_not_found' => '这条笔记已经不在了，请返回刷新',
        'library_missing' || 'library_deleted' => '这份资料刚被删掉了，请重新选',
        'version_conflict' => '这条笔记刚被改过，请重新打开再挂',
        _ => '没挂上，请再试一次',
      }, isError: true);
      return;
    }
    setState(() => _materialsRevision += 1);
    // 明确说「现在就挂上了」：引用是关系，不跟正文一起等保存，用户要知道它已经生效。
    _toast('已挂到这篇笔记，正文没动');
  }

  /// 两个入口均只导出已保存版本。补选只在本次导出有效，不改资料库。
  void _askPartner() {
    final String? id = _loaded?.id ?? widget.recordId;
    if (id == null || id.trim().isEmpty) return;
    final String title = _titleController.text.trim().isEmpty
        ? '未命名笔记'
        : _titleController.text.trim();
    final String folder = _folderController.text.trim();
    final String body = _contentController.text.trim();
    AppRuntimeContainer.instance.openPartnerWithContext(
      PartnerContextAnchor(
        kind: PartnerContextAnchorKind.record,
        targetId: id,
        badgeLabel: '笔记',
        title: title,
        subtitle: folder.isEmpty ? null : folder,
        fallbackSnapshot: body.isEmpty
            ? null
            : (body.length > 240 ? '${body.substring(0, 240)}…' : body),
      ),
    );
  }

  void _toast(String message, {bool isError = false}) {
    AppToast.show(
      context,
      message: message,
      type: isError ? ToastType.error : ToastType.success,
    );
  }
}
