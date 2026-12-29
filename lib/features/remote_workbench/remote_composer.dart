/// 远控电脑工作台输入栏（v1.7-W3 同源重建）：
/// - 一行到底：左回形针附件键 / 中部自适应多行输入 / 右 34dp 正圆发送键（复用 AppSendButton）
/// - 四形态：可发送 / 生成中 / 排队 / 断线禁用（闭集见 RemoteComposerShape）
/// - 草稿按会话隔离，正文与附件由页面持有，本组件只做镜像与回写
/// - 「@」在行首与全角标点后触发文件补全，「/」仅行首触发指令补全且保留右侧草稿
/// - 附件条在输入框上方，上传失败标红可原地重试，不静默失败
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/platform/document_picker_channel.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/tts/tts_input_surface.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_chat_composer_field.dart';
import '../../widgets/common/app_toast.dart';
import '../../services/file_library/attachment_pick_service.dart';
import '../../widgets/common/micro_chip.dart';
import '../../widgets/common/quote_aware_text_editing_controller.dart';
import 'composer/remote_composer_cas_helper.dart';
import 'remote_composer_chip_row.dart';
import 'remote_composer_parts.dart';
import 'remote_detail_widgets.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'remote_composer_attachments.dart';
part 'remote_composer_inline.dart';
part 'remote_composer_workspace_browser.dart';

/// 一次相册选图的产物（测试可注入替身，避免真实平台通道）。
typedef RemotePickedImage = ({Uint8List bytes, String name});

/// 桌面等价输入栏。
class RemoteComposer extends StatefulWidget {
  const RemoteComposer({
    super.key,
    this.onMeasureOpaqueSurface,
    required this.sessionId,
    required this.shape,
    required this.connected,
    required this.supportsWorkspaceUpload,
    this.supportsScopedUpload = false,
    required this.draft,
    required this.onDraftChanged,
    this.onUpdateSessionAttachment,
    required this.onSend,
    required this.onCancel,
    required this.onExecuteCommand,
    required this.onLoadFileReferences,
    required this.onLoadCommands,
    required this.onUploadWorkspaceFile,
    this.onRemoveWorkspaceAttachment,
    this.onDiscardAttachment,
    this.onListWorkspaceFiles,
    this.onPickImage,
    this.onPickLocalFile,
    this.onPreviewAttachment,
    this.queuedCount = 0,
    this.disabledReason,
    this.agentPresets,
    this.activeAgentPreset,
    this.onPresetSelected,
    this.presetLocked = false,
    this.focusRequestRevision,
    this.modelPillLabel,
    this.onOpenModelPicker,
    this.inlineSource,
    this.inlineModel,
    this.inlineCatalog,
    this.todoPillLabel,
    this.pickService = const AttachmentPickService(),
    this.previewCache,
    this.sourceKey = '',
  });

  /// 当前会话 id；草稿由调用方按此键隔离保存。
  final String sessionId;

  /// 当前来源身份（主机/账号等）；切换后旧发送的迟到接纳不得清新输入。
  final String sourceKey;

  /// 输入栏形态，唯一由 RemoteComposerShapeResolver 产出。
  final RemoteComposerShape shape;

  /// 是否已连上电脑（断线时输入栏留在原位但不可输入）。
  final bool connected;

  /// 电脑端是否支持工作区上传（workspace.upload.v1）。
  final bool supportsWorkspaceUpload;

  /// 电脑端是否支持按会话隔离的内容仓库上传（workspace.upload.scoped.v1）。
  final bool supportsScopedUpload;

  /// 当前会话草稿（正文 + 附件 + 发送档位）。
  final RemoteComposerDraft draft;

  /// 草稿变更回写；调用方负责按 sessionId 存。
  final ValueChanged<RemoteComposerDraft> onDraftChanged;

  /// 按原会话 id 回写附件上传终态（上传期间切会话时不污染新会话）。
  final void Function(String sessionId, RemoteAttachmentDraft attachment)?
  onUpdateSessionAttachment;

  final Future<void> Function(
    String text,
    List<PromptImage> images,
    PromptMode mode,
  )
  onSend;

  final Future<void> Function() onCancel;

  final Future<CommandResult> Function(String line) onExecuteCommand;

  final Future<List<FileReferenceCandidate>> Function(String query)
  onLoadFileReferences;

  final Future<List<RemoteSlashCommand>> Function() onLoadCommands;

  final Future<WorkspaceUploadedFile> Function(
    Uint8List bytes,
    String name, {
    String? ownerId,
  })
  onUploadWorkspaceFile;

  final Future<void> Function(String sessionId, String path)?
  onRemoveWorkspaceAttachment;

  /// 从草稿里点掉一项时上报，由上层决定是否让电脑回收以及如何重试。
  ///
  /// 只有真正归这次草稿、且还没发出去的材料才会走到这里；上层据此记待清理，
  /// 断网或重启后接着删。
  final void Function(RemoteAttachmentDraft removed)? onDiscardAttachment;

  final Future<DshWorkspaceListing> Function(String path)? onListWorkspaceFiles;
  final Future<RemotePickedImage?> Function()? onPickImage;
  final Future<PickedDocument> Function()? onPickLocalFile;
  final ValueChanged<RemoteAttachmentDraft>? onPreviewAttachment;
  final int queuedCount;
  final String? disabledReason;
  final List<AgentPresetInfo>? agentPresets;
  final String? activeAgentPreset;
  final Future<String> Function(String presetId)? onPresetSelected;
  final bool presetLocked;
  final ValueListenable<int>? focusRequestRevision;

  /// 当前模型的可读名（顶栏同一份真源），为空时不显示模型微胶囊。
  final String? modelPillLabel;

  /// 点模型微胶囊：复用顶栏的模型选择器，不另造一套。
  final Future<void> Function()? onOpenModelPicker;

  /// 真工作台可选底行；默认空，原独立/调试输入栏保留既有布局。
  final Object Function()? inlineSource;
  final ModelSelection? inlineModel;
  final ModelCatalog? inlineCatalog;

  /// Marks the actual solid input surface, not the tool strip above it.
  final ValueChanged<BuildContext>? onMeasureOpaqueSurface;

  /// 待办摘要（形如「待办 2/5」）；没有待办时为空，第三枚胶囊不出现。
  final String? todoPillLabel;

  /// 相册选图入口；测试注入替身，产品走共用默认实现。
  final AttachmentPickService pickService;

  /// 缩略图解码缓存；测试注入以观察解码次数，产品留空自建一份。
  final RemoteAttachmentPreviewCache? previewCache;

  @override
  State<RemoteComposer> createState() => _RemoteComposerState();
}

class _RemoteComposerState extends State<RemoteComposer> {
  late final QuoteAwareTextEditingController _controller;
  final FocusNode _focusNode = FocusNode();
  final FocusNode _inlineFocusRegion = FocusNode();
  final _inlineOrder = WidgetOrderTraversalPolicy();
  bool _inlineHasFocus = false;

  late RemoteComposerDraft _local;
  bool _syncing = false;

  /// 输入面与朗读闸门的绑定。
  late final TtsInputSurface _input = TtsInputSurface(
    surfaceId: kRemoteInputSurfaceId,
    controller: _controller,
    focusNode: _focusNode,
  );

  List<FileReferenceCandidate> _fileSuggestions =
      const <FileReferenceCandidate>[];
  bool _loadingFiles = false;
  List<RemoteSlashCommand> _commandSuggestions = const <RemoteSlashCommand>[];
  bool _loadingCommands = false;
  bool _showingCommands = false;
  int? _mentionStart;
  Timer? _debounce;
  bool _sending = false;
  int _attachmentSeq = 0;
  final Set<String> _removedAttachmentIds = <String>{};
  late final RemoteAttachmentPreviewCache _previewCache =
      widget.previewCache ?? RemoteAttachmentPreviewCache();

  /// 正在等电脑端回执：这期间微胶囊不响应点击，防连点重复请求。
  bool _presetBusy = false;

  /// 预设切换的一次性说明（不可切换 / 不支持 / 失败）；成功后清空。
  String? _presetNotice;

  /// 最近一次从电脑端回执拿到的生效预设 id；回显优先用它。
  String? _echoPresetId;
  _InlinePickerHold? _inlineOwner;
  Object? _lastInlineSource;

  bool get _isProcessing =>
      widget.shape == RemoteComposerShape.generating ||
      widget.shape == RemoteComposerShape.queued;

  bool get _isDisabled => widget.shape == RemoteComposerShape.disabled;

  List<RemoteAttachmentDraft> get _attachments => _local.attachments;

  List<PromptImage> get _imageAttachments => <PromptImage>[
    for (final RemoteAttachmentDraft att in _attachments)
      if (att.kind == RemoteComposerAttachmentKind.image &&
          att.state == RemoteAttachmentUploadState.ready &&
          att.image != null)
        att.image!,
  ];

  @override
  void initState() {
    super.initState();
    _local = widget.draft;
    _controller = QuoteAwareTextEditingController(text: _local.text);
    _controller.addListener(_onTextChanged);
    _focusNode.addListener(_onInlineFocusChanged);
    _lastInlineSource = widget.inlineSource?.call();
    _input.attach(sessionId: widget.sessionId);
    widget.focusRequestRevision?.addListener(_onFocusRequested);
  }

  void _onFocusRequested() {
    if (mounted && !_isDisabled) _focusNode.requestFocus();
  }

  @override
  void didUpdateWidget(RemoteComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.focusRequestRevision,
      widget.focusRequestRevision,
    )) {
      oldWidget.focusRequestRevision?.removeListener(_onFocusRequested);
      widget.focusRequestRevision?.addListener(_onFocusRequested);
    }
    final bool sessionChanged = oldWidget.sessionId != widget.sessionId;
    if (sessionChanged && _usesInline) _focusNode.unfocus();
    final inlineSource = widget.inlineSource?.call();
    if (sessionChanged || inlineSource != _lastInlineSource) {
      _lastInlineSource = inlineSource;
      _inlineOwner = null;
      _presetBusy = false;
      _presetNotice = null;
      _echoPresetId = null;
    }
    if (sessionChanged || !identical(widget.draft, _local)) {
      final bool textChanged = widget.draft.text != _local.text;
      _local = widget.draft;
      if (sessionChanged || textChanged) _resetSuggestionState();
      if (_controller.text != _local.text) {
        _syncing = true;
        _controller.value = TextEditingValue(
          text: _local.text,
          selection: TextSelection.collapsed(offset: _local.text.length),
        );
        _syncing = false;
      }
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    widget.focusRequestRevision?.removeListener(_onFocusRequested);
    _input.detach();
    _controller.removeListener(_onTextChanged);
    _controller.dispose();
    _inlineFocusRegion.dispose();
    _focusNode.removeListener(_onInlineFocusChanged);
    _focusNode.dispose();
    super.dispose();
  }

  void _emitDraft(RemoteComposerDraft next) {
    _local = next;
    widget.onDraftChanged(next);
  }

  void _patchDraft({
    String? text,
    List<RemoteAttachmentDraft>? attachments,
    PromptMode? mode,
  }) {
    _emitDraft(
      _local.copyWith(
        text: text ?? _local.text,
        attachments: attachments ?? _local.attachments,
        mode: mode ?? _local.mode,
      ),
    );
  }

  void _resetSuggestionState() {
    _debounce?.cancel();
    _fileSuggestions = const <FileReferenceCandidate>[];
    _commandSuggestions = const <RemoteSlashCommand>[];
    _showingCommands = false;
    _mentionStart = null;
    _loadingFiles = false;
    _loadingCommands = false;
  }

  // ---------------------------------------------------------------- 文本监听

  static final RegExp _mentionPattern = RegExp(
    r'(?:^|[\s，。！？；：、,])@([^\s@，。！？；：、]*)$',
  );
  static final RegExp _slashPattern = RegExp(r'^/([^\s]*)$');

  int get _cursor {
    final int raw = _controller.selection.baseOffset;
    final int length = _controller.text.length;
    if (raw < 0) {
      return length;
    }
    return raw > length ? length : raw;
  }

  void _onTextChanged() {
    // 程序写入（补全、草稿回填、发送清空）不算输入活动：用户在选择候选，
    // 不在说话。真在打字的部分已经由下面的分支采到。
    if (_syncing) {
      return;
    }
    final String text = _controller.text;
    _input.noteEdit();
    if (text != _local.text) {
      setState(() => _local = _local.copyWith(text: text));
      widget.onDraftChanged(_local);
    }
    if (_isDisabled) {
      return;
    }

    final int cursor = _cursor;
    final String prefix = text.substring(0, cursor);

    // 「/」只在行首触发。
    final int lineStart = prefix.lastIndexOf('\n') + 1;
    final RegExpMatch? slash = _slashPattern.firstMatch(
      prefix.substring(lineStart),
    );
    if (slash != null) {
      setState(() {
        _mentionStart = null;
        _fileSuggestions = const <FileReferenceCandidate>[];
        _loadingFiles = false;
        _showingCommands = true;
      });
      unawaited(_filterCommands(slash.group(1) ?? ''));
      return;
    }
    if (_showingCommands) {
      setState(() {
        _showingCommands = false;
        _commandSuggestions = const <RemoteSlashCommand>[];
        _loadingCommands = false;
      });
    }

    // 「@」在行首、空白后或全角标点后触发。
    final RegExpMatch? mention = _mentionPattern.firstMatch(prefix);
    if (mention == null) {
      if (_mentionStart != null || _fileSuggestions.isNotEmpty) {
        _debounce?.cancel();
        setState(() {
          _mentionStart = null;
          _fileSuggestions = const <FileReferenceCandidate>[];
          _loadingFiles = false;
        });
      }
      return;
    }
    _mentionStart = prefix.lastIndexOf('@');
    final String query = mention.group(1) ?? '';
    setState(() => _loadingFiles = true);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 180), () {
      unawaited(_fetchFiles(query));
    });
  }

  Future<void> _fetchFiles(String query) async {
    List<FileReferenceCandidate> found;
    try {
      found = await widget.onLoadFileReferences(query);
    } on Object {
      found = const <FileReferenceCandidate>[];
    }
    if (!mounted || _mentionStart == null) {
      return;
    }
    setState(() {
      _fileSuggestions = found.take(6).toList(growable: false);
      _loadingFiles = false;
    });
  }

  Future<void> _filterCommands(String query) async {
    List<RemoteSlashCommand> all;
    try {
      all = await widget.onLoadCommands();
    } on Object {
      all = const <RemoteSlashCommand>[];
    }
    if (!mounted || !_showingCommands) {
      return;
    }
    final String q = query.toLowerCase();
    setState(() {
      _commandSuggestions = all
          .where(
            (RemoteSlashCommand c) =>
                q.isEmpty ||
                c.name.toLowerCase().contains(q) ||
                (c.description?.toLowerCase().contains(q) ?? false),
          )
          .take(6)
          .toList(growable: false);
      _loadingCommands = false;
    });
  }

  void _insertFileMention(FileReferenceCandidate candidate) {
    final String mention =
        formatFileMention(candidate.path, directory: candidate.isDirectory) ??
        '@${candidate.path}';
    final String text = _controller.text;
    final int start = (_mentionStart ?? text.length).clamp(0, text.length);
    final int cursor = _cursor.clamp(start, text.length);
    final String head = text.substring(0, start);
    final String tail = text.substring(cursor);
    final String inserted = '$mention ';
    final String next = head + inserted + tail;
    final int caret = head.length + inserted.length;
    _syncing = true;
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
    _syncing = false;
    setState(() {
      _local = _local.copyWith(text: next);
      _mentionStart = null;
      _fileSuggestions = const <FileReferenceCandidate>[];
      _loadingFiles = false;
    });
    widget.onDraftChanged(_local);
    _focusNode.requestFocus();
  }

  void _insertSlashCommand(RemoteSlashCommand command) {
    final String text = _controller.text;
    final int cursor = _cursor;
    final int lineStart = text.lastIndexOf('\n', cursor - 1) + 1;
    final String head = text.substring(0, lineStart);
    final String tail = text.substring(cursor);
    final String token = '/${command.name} ';
    final String next = head + token + tail;
    final int caret = head.length + token.length;
    _syncing = true;
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
    _syncing = false;
    setState(() {
      _local = _local.copyWith(text: next);
      _showingCommands = false;
      _commandSuggestions = const <RemoteSlashCommand>[];
      _loadingCommands = false;
    });
    widget.onDraftChanged(_local);
    _focusNode.requestFocus();
  }

  // ------------------------------------------------------------------ 附件

  String _nextAttachmentId() {
    _attachmentSeq += 1;
    return 'att_${DateTime.now().microsecondsSinceEpoch}_$_attachmentSeq';
  }

  String _mediaTypeOf(String name) {
    final String lower = name.toLowerCase();
    if (lower.endsWith('.png')) {
      return 'image/png';
    }
    if (lower.endsWith('.webp')) {
      return 'image/webp';
    }
    return 'image/jpeg';
  }

  Future<void> _openAttachmentSheet() async {
    if (_isDisabled) {
      return;
    }
    await AppBottomSheet.show<void>(
      context,
      title: '添加附件',
      subtitle: '图片随消息直接发出；文件才走电脑工作区引用',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          RemoteSheetAction(
            icon: AppIcons.image,
            title: '相册图片',
            subtitle: '从相册选图，一次最多 ${AttachmentPickLimits.maxImages} 张',
            onTap: () {
              Navigator.of(context).pop();
              unawaited(_pickFromGallery());
            },
          ),
          RemoteSheetAction(
            icon: widget.supportsWorkspaceUpload
                ? AppIcons.fileText
                : AppIcons.lock,
            title: '本地文件',
            subtitle: widget.supportsWorkspaceUpload
                ? '从手机选取任意文件上传到当前会话'
                : kWorkspaceUploadUnsupportedMessage,
            onTap: !widget.supportsWorkspaceUpload
                ? null
                : () {
                    Navigator.of(context).pop();
                    unawaited(_pickLocalFile());
                  },
          ),
          RemoteSheetAction(
            icon: widget.onListWorkspaceFiles == null
                ? AppIcons.lock
                : AppIcons.folderOpen,
            title: '工作区文件',
            subtitle: widget.onListWorkspaceFiles == null
                ? '当前无法浏览电脑工作区文件'
                : '引用电脑工作区里的文件（以 @ 路径插入正文）',
            onTap: widget.onListWorkspaceFiles == null
                ? null
                : () {
                    Navigator.of(context).pop();
                    unawaited(_browseWorkspaceFiles());
                  },
          ),
          const RemoteSheetAction(
            icon: AppIcons.lock,
            title: '粘贴图片',
            subtitle: '暂不支持粘贴，请先存入相册，再从「相册图片」选择',
            onTap: null,
          ),
        ],
      ),
    );
  }

  /// 相册选图：一次可以选多张，上限与截断口径由共用选图入口统一裁定。
  ///
  /// **相册图永远是图片，不是文件**：图片走 PromptImage 内联进 session/prompt
  /// 的 content，与伙伴对话页发图同一形态；文件上传是给文件用的通道。
  Future<void> _pickFromGallery() async {
    if (widget.onPickImage != null) {
      // 测试注入的替身仍走单张通道，不碰真实平台相册。
      RemotePickedImage? picked;
      try {
        picked = await widget.onPickImage!();
      } on Object {
        picked = null;
      }
      if (!mounted || picked == null) {
        return;
      }
      _appendImages(<PickedImage>[
        PickedImage(bytes: picked.bytes, name: picked.name),
      ]);
      return;
    }

    final int staged = _attachments
        .where(
          (RemoteAttachmentDraft a) =>
              a.kind == RemoteComposerAttachmentKind.image,
        )
        .length;
    // 远控要的是能取回清晰原件的那一张：保留原尺寸与原画质，不做选图即压缩。
    final PickedImageBatch batch = await widget.pickService.pickImages(
      alreadyStaged: staged,
      fidelity: AttachmentPickFidelity.original,
    );
    if (!mounted) {
      return;
    }
    _appendImages(batch.accepted);
    final String? notice = batch.notice;
    if (notice != null) {
      AppToast.show(context, message: notice, type: ToastType.hint);
    }
  }

  Future<void> _pickLocalFile() async {
    // 附件面板打开后，电脑端的上传能力可能已变化。
    if (!widget.supportsWorkspaceUpload) {
      AppToast.show(
        context,
        message: kWorkspaceUploadUnsupportedMessage,
        type: ToastType.hint,
      );
      return;
    }
    final PickedDocument picked =
        await (widget.onPickLocalFile?.call() ?? pickRemoteLocalFile());
    if (!mounted) return;
    final String? fail = describePickedDocumentFailure(picked);
    if (fail != null) {
      AppToast.show(context, message: fail, type: ToastType.warning);
      return;
    }
    if (!picked.ok || picked.bytes == null) return;
    final String id = _nextAttachmentId();
    final RemoteAttachmentDraft draft = RemoteAttachmentDraft(
      id: id,
      kind: RemoteComposerAttachmentKind.workspaceFile,
      name: picked.name,
      bytes: picked.bytes,
      state: RemoteAttachmentUploadState.uploading,
    );
    final String originSessionId = widget.sessionId;
    setState(
      () => _patchDraft(
        attachments: <RemoteAttachmentDraft>[..._attachments, draft],
      ),
    );
    unawaited(
      _uploadAttachment(
        id,
        originSessionId: originSessionId,
        initialAttachment: draft,
      ),
    );
  }

  /// 把选到的相册图逐张挂进草稿：统一以原图走原生 `PromptImage` 随消息直传，
  /// 电脑端宿主自建图片对象库持久化、对话记录不膨胀；本地仅用字节按需解码预览，
  /// 不压糊缩略图发给电脑，也不往工作区目录写入文件或拼接 `@路径`。
  void _appendImages(List<PickedImage> picked) {
    if (picked.isEmpty) return;
    final List<RemoteAttachmentDraft> added = <RemoteAttachmentDraft>[
      for (final PickedImage one in picked)
        RemoteAttachmentDraft(
          id: _nextAttachmentId(),
          kind: RemoteComposerAttachmentKind.image,
          name: one.name,
          image: PromptImage.fromBytes(
            one.bytes,
            mediaType: _mediaTypeOf(one.name),
            name: one.name,
          ),
          previewBytes: one.bytes,
        ),
    ];
    setState(
      () => _patchDraft(
        attachments: <RemoteAttachmentDraft>[..._attachments, ...added],
      ),
    );
  }

  /// 供附件流程回写界面用：扩展里不能直接调 State 的受保护成员。
  void _attachmentSetState(VoidCallback fn) => setState(fn);
  void _inlineSetState(VoidCallback fn) => setState(fn);

  /// 缩略图字节：挂载时已解好的直接用，老草稿才让缓存解一次并记住。
  Uint8List? _previewBytesOf(RemoteAttachmentDraft att) =>
      _previewCache.resolve(att);

  Future<void> _retryAttachment(String id) async {
    final int index = _attachments.indexWhere(
      (RemoteAttachmentDraft a) => a.id == id,
    );
    if (index < 0) {
      return;
    }
    if (_attachments[index].bytes == null) {
      if (mounted) {
        AppToast.show(
          context,
          message: '这个附件需要重新选一次才能上传',
          type: ToastType.hint,
        );
      }
      return;
    }
    await _uploadAttachment(id);
  }

  Future<void> _browseWorkspaceFiles() async {
    final Future<DshWorkspaceListing> Function(String path)? loader =
        widget.onListWorkspaceFiles;
    if (loader == null) {
      return;
    }
    await AppBottomSheet.show<void>(
      context,
      title: '选择工作区文件',
      subtitle: '选中后以 @ 路径插入正文',
      child: _WorkspaceFileBrowser(
        loader: loader,
        onPick: (String fullPath) {
          final String mention =
              formatFileMention(fullPath, directory: false) ?? '@$fullPath';
          final String text = _controller.text;
          final String separator =
              text.isEmpty || text.endsWith(' ') || text.endsWith('\n')
              ? ''
              : ' ';
          final String next = '$text$separator$mention ';
          _syncing = true;
          _controller.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: next.length),
          );
          _syncing = false;
          setState(() => _local = _local.copyWith(text: next));
          widget.onDraftChanged(_local);
          Navigator.of(context).pop();
        },
      ),
    );
  }

  // ------------------------------------------------------------------ 发送

  Future<void> _showSendModeMenu() async {
    if (!_isProcessing) {
      return;
    }
    await AppBottomSheet.show<void>(
      context,
      title: '这一句怎么发',
      subtitle: '生成中默认立刻插进这轮',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          RemoteSheetAction(
            icon: AppIcons.zap,
            title: '引导本轮',
            subtitle: '立刻插进正在跑的这轮（默认）',
            onTap: () {
              Navigator.of(context).pop();
              unawaited(_submit(PromptMode.steer));
            },
          ),
          RemoteSheetAction(
            icon: AppIcons.listPlus,
            title: '排队下一句',
            subtitle: '显式：等这轮说完',
            onTap: () {
              Navigator.of(context).pop();
              unawaited(_submit(PromptMode.queue));
            },
          ),
          // 停止也放进来：生成中只要输入框里有字，发送键就是「发送」而不是
          // 「停止」（三态规则），停止不能因此变成找不到的入口。
          RemoteSheetAction(
            icon: AppIcons.uncheckedSquare,
            title: '停止当前会话',
            subtitle: '取消这条会话里正在跑的工作，已发出的消息不撤回',
            onTap: () {
              Navigator.of(context).pop();
              unawaited(_handleStop());
            },
          ),
        ],
      ),
    );
  }

  Future<void> _handleStop() async {
    try {
      await widget.onCancel();
    } on Object {
      if (mounted) {
        AppToast.show(
          context,
          message: '停止请求没送到电脑，稍后再试',
          type: ToastType.error,
        );
      }
    }
  }

  Future<void> _submit(PromptMode mode) async {
    if (_sending || _isDisabled) {
      return;
    }
    if (_attachments.any(
      (RemoteAttachmentDraft a) =>
          a.state == RemoteAttachmentUploadState.uploading,
    )) {
      AppToast.show(context, message: '还有附件正在上传，请稍候再发送');
      return;
    }
    if (_attachments.any(
      (RemoteAttachmentDraft a) =>
          a.state == RemoteAttachmentUploadState.failed,
    )) {
      AppToast.show(
        context,
        message: '有附件上传失败，请重试或移除后再发送',
        type: ToastType.error,
      );
      return;
    }
    final List<PromptImage> images = _imageAttachments;
    final List<String> mentions = <String>[
      for (final RemoteAttachmentDraft att in _attachments)
        if (att.state == RemoteAttachmentUploadState.ready &&
            att.workspacePath != null &&
            att.workspacePath!.isNotEmpty)
          formatFileMention(att.workspacePath!, directory: false) ??
              '@${att.workspacePath!}',
    ];
    String text = serializeInlineQuotesForSend(_local.text);
    for (final String mention in mentions) {
      if (!text.contains(mention)) {
        text = text.isEmpty ? mention : '$text $mention';
      }
    }
    if (text.isEmpty && images.isEmpty) {
      return;
    }
    final String submittedSession = widget.sessionId;
    final String submittedSource = widget.sourceKey;
    final RemoteComposerDraft submittedDraft = _local;
    setState(() => _sending = true);
    bool sent = false;
    try {
      if (text.startsWith('/') && images.isEmpty) {
        final CommandResult result = await widget.onExecuteCommand(text);
        if (!result.success) {
          if (mounted) {
            final String detail = result.text?.trim() ?? '';
            AppToast.show(
              context,
              message: detail.isEmpty
                  ? '指令没执行成功，草稿还在，可以改完再发'
                  : '指令没执行成功：$detail',
              type: ToastType.error,
            );
          }
          return;
        }
      } else {
        await widget.onSend(text, images, mode);
      }
      sent = true;
    } on Object {
      // 发送失败的回执由页面统一出（带「重试」的失败条），这里不重复弹，
      // 免得同一件事出现两条说法；草稿在失败时保持原样，用户直接改完再发。
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
    if (!sent || !mounted) {
      return;
    }
    // 发送途中切了会话、换了来源或改了草稿：旧回执不能清掉用户新的输入。
    if (widget.sessionId != submittedSession ||
        widget.sourceKey != submittedSource ||
        !identical(_local, submittedDraft)) {
      return;
    }
    _syncing = true;
    _controller.clear();
    _syncing = false;
    // 发送是强结束信号：与清空正文同一同步帧通知闸门。
    _input.noteSubmitted();
    setState(() {
      _resetSuggestionState();
      // 发完一句只清正文与附件：预设仍是这条会话的，不能被顺手清掉。
      _local = RemoteComposerDraft(mode: mode, agentPreset: _local.agentPreset);
    });
    widget.onDraftChanged(_local);
  }

  // ------------------------------------------------------------------ 预设

  /// 宿主给的可切换预设清单（没开预设能力时为空）。
  List<AgentPresetInfo> get _presets =>
      widget.agentPresets ?? const <AgentPresetInfo>[];

  /// 回显用的预设 id：本地回执 > 页面声明 > 草稿。
  ///
  /// 这个顺序的道理：宿主回执是当下唯一可信的事实，页面声明是它自己记的账，
  /// 草稿只是输入栏的本地副本、最先可能过期。
  String? get _activePresetId =>
      _echoPresetId ?? widget.activeAgentPreset ?? _local.agentPreset;

  /// 当前回显的预设：先按 id 匹配，匹配不上退回清单里标了默认的那条。
  ///
  /// 匹配不上时按默认项回显，是因为宿主确实会以默认预设跑这条会话；
  /// 但这时不发请求、不改草稿，用户点了才算选过。
  AgentPresetInfo? get _selectedPreset {
    final List<AgentPresetInfo> presets = _presets;
    final String? id = _activePresetId;
    if (id != null) {
      for (final AgentPresetInfo preset in presets) {
        if (preset.id == id) {
          return preset;
        }
      }
    }
    for (final AgentPresetInfo preset in presets) {
      if (preset.isDefault) {
        return preset;
      }
    }
    return presets.isEmpty ? null : presets.first;
  }

  /// 点胶囊前就能判定的不可切换原因；可以切时返回 null。
  String? get _presetBlockedReason {
    if (_isDisabled) {
      return '连接恢复后才能切换预设';
    }
    if (widget.presetLocked) {
      return '该会话已开始，预设不可切换';
    }
    if (widget.onPresetSelected == null) {
      return '当前电脑端不支持切换预设';
    }
    return null;
  }

  void _togglePresetPicker() {
    if (_presetBusy) {
      return;
    }
    final String? blocked = _presetBlockedReason;
    if (blocked != null) {
      setState(() {
        _presetNotice = blocked;
      });
      return;
    }
    setState(() {
      _presetNotice = null;
    });
    unawaited(
      _usesInline
          ? _withInlinePicker(() => _openPresetPickerSheet(waitForExit: true))
          : _openPresetPickerSheet(),
    );
  }

  Future<void> _openPresetPickerSheet({bool waitForExit = false}) async {
    ModalRoute<dynamic>? dialog;
    final source = widget.inlineSource?.call();
    final List<AgentPresetInfo> presets = _presets;
    final String? activeId = _selectedPreset?.id;
    final AgentPresetInfo? picked = await AppBottomSheet.show<AgentPresetInfo>(
      context,
      title: '切换智能体预设',
      subtitle: '选择本会话使用的执行模式',
      child: Builder(
        builder: (BuildContext sheetContext) {
          if (waitForExit) dialog ??= ModalRoute.of(sheetContext);
          return KeyedSubtree(
            key: remotePresetPickerKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (final AgentPresetInfo preset in presets)
                  RemotePickerOption(
                    icon: AppIcons.aiSpark,
                    selected: preset.id == activeId,
                    label: labelAgentPreset(preset),
                    subtitle: preset.broken != null
                        ? '这个预设在这台电脑上暂时用不了'
                        : describeAgentPreset(preset),
                    tooltip: '切到这个预设',
                    semanticsLabel: '预设 ${labelAgentPreset(preset)}',
                    onTap: () => Navigator.of(sheetContext).pop(preset),
                  ),
              ],
            ),
          );
        },
      ),
    );
    try {
      if (mounted && picked != null && _isInlineSource(source)) {
        await _selectPreset(picked);
      }
    } finally {
      if (dialog case final route?) await route.completed;
    }
  }

  Future<void> _selectPreset(AgentPresetInfo preset) async {
    final source = widget.inlineSource?.call();
    final String? blocked = _presetBlockedReason;
    if (blocked != null) {
      setState(() {
        _presetNotice = blocked;
      });
      return;
    }
    setState(() {
      _presetBusy = true;
      _presetNotice = null;
    });
    try {
      final String raw = await widget.onPresetSelected!(preset.id);
      final String effectiveId = raw.trim();
      if (!mounted || !_isInlineSource(source)) {
        return;
      }
      if (effectiveId.isEmpty) {
        // 空回执按失败处理：不猜、不假设换成功。
        setState(() {
          _presetBusy = false;
          _presetNotice = '没能确认新的预设，仍是原来的';
        });
        return;
      }
      setState(() {
        _presetBusy = false;
        // 回显以电脑端回执为准：电脑端可能原样接受，也可能落成别的预设。
        _echoPresetId = effectiveId;
      });
      // 草稿里也留一份，页面按会话保存草稿时一并带上。
      _emitDraft(_local.copyWith(agentPreset: effectiveId));
    } catch (_) {
      if (!mounted || !_isInlineSource(source)) {
        return;
      }
      setState(() {
        _presetBusy = false;
        _presetNotice = '切换没成功，仍是原来的预设';
      });
    }
  }

  // ------------------------------------------------------------------ 构建

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool showMention =
        _mentionStart != null && !_showingCommands && !_isDisabled;
    final bool showSlash = _showingCommands && !_isDisabled;
    final List<AgentPresetInfo> presets = _presets;
    final bool showPresetStrip = !_usesInline && presets.isNotEmpty;
    // 状态轻签只在排队时出现：生成中的发送语义由占位与长按菜单承担。
    final bool showModeHint = widget.shape == RemoteComposerShape.queued;
    final String? modelLabel = widget.modelPillLabel?.trim();
    final bool showModelPill =
        !_usesInline && modelLabel != null && modelLabel.isNotEmpty;
    final String? todoLabel = widget.todoPillLabel?.trim();
    final bool showTodoPill = todoLabel != null && todoLabel.isNotEmpty;
    final bool showAuxStrip =
        showPresetStrip || showModeHint || showModelPill || showTodoPill;

    // 与伙伴完整对话页共用同一颗输入胶囊（几何与样式的唯一真源）。
    //
    // 高度形态不再由本文件判：单行/多行只由 [AppChatComposerField] 按实测文本宽
    // 走 0.86/0.72 双阈值滞回决定，这里不再传 multiline，也不自算行数。
    Widget composer(String hint) => AppChatComposerField(
      controller: _controller,
      focusNode: _focusNode,
      hintText: hint,
      actionRowContent: _showInlineActions ? _inlineActions() : null,
      inputAccessibilityLabel: _usesInline && !_isDisabled ? _shortHint : null,
      hasInput: !_local.isEmpty && !_isDisabled,
      onSend: () => unawaited(_submit(_local.mode)),
      fieldKey: const ValueKey<String>('remote.composer.input'),
      attachKey: const ValueKey<String>('remote.composer.attach'),
      sendKey: const ValueKey<String>('remote.composer.send'),
      onAttach: _openAttachmentSheet,
      maxLines: 5,
      enabled: !_isDisabled,
      isProcessing: _isProcessing,
      onStop: _isProcessing ? () => unawaited(_handleStop()) : null,
      onSendLongPress: _isProcessing ? _showSendModeMenu : null,
      // 暂存附件条放进胶囊顶部插槽：缩略图与文件名不再浮在胶囊外面，
      // 整块高度仍由这一枚胶囊声明，页面侧底部净空只量一处。
      header: _attachments.isEmpty
          ? null
          : RemoteStagedAttachmentsBar(
              attachments: _attachments,
              previewBytesOf: _previewBytesOf,
              onRemove: _removeAttachment,
              onRetry: (String id) => unawaited(_retryAttachment(id)),
              onPreview: widget.onPreviewAttachment,
            ),
      // 回车不直接发送：远控里发错一句就是让电脑真去干活，代价比换行高。
      // 发送只走发送键（生成中它照样能发，见 AppSendButton 的三态）。
      submitOnEnter: false,
    );

    Widget gatedComposer(double width) {
      final hint = _usesInline && widget.shape == RemoteComposerShape.canSend
          ? ''
          : _hintText(width);
      final field = composer(hint);
      if (_isDisabled) {
        return ExcludeSemantics(
          child: IgnorePointer(child: Opacity(opacity: 0.55, child: field)),
        );
      }
      return Semantics(
        hint: hint == _shortHint && _local.isEmpty
            ? '输入 @ 引用文件，输入 / 使用斜杠命令'
            : null,
        child: _usesInline ? _inlineTraversal(field) : field,
      );
    }

    return SafeArea(
      top: false,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          // 用父约束高度而不是屏幕高：工作台 body 已被键盘压过一遍，
          // 这里再减一次键盘占位是刻意留的余量——宁可浮层矮，不可顶掉输入胶囊。
          final double parentHeight = constraints.hasBoundedHeight
              ? constraints.maxHeight
              : MediaQuery.sizeOf(context).height;
          final double panelMaxHeight =
              RemoteComposerOverlayMetrics.panelMaxHeight(
                parentHeight: parentHeight,
                keyboardInset: MediaQuery.viewInsetsOf(context).bottom,
              );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (showMention)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.pageMargin,
                  ),
                  child: RemoteMentionPanel(
                    candidates: _fileSuggestions,
                    loading: _loadingFiles,
                    onPick: _insertFileMention,
                    maxHeight: panelMaxHeight,
                  ),
                ),
              if (showSlash)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.pageMargin,
                  ),
                  child: RemoteSlashPanel(
                    commands: _commandSuggestions,
                    loading: _loadingCommands,
                    onPick: _insertSlashCommand,
                    maxHeight: panelMaxHeight,
                  ),
                ),
              if (showAuxStrip)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.pageMargin,
                    AppSpacing.xs,
                    AppSpacing.pageMargin,
                    AppSpacing.sm,
                  ),
                  child: SizedBox(
                    height: RemoteComposerOverlayMetrics.presetStripHeight,
                    child: RemoteComposerChipRow(
                      presetStrip: showPresetStrip
                          ? RemotePresetStrip(
                              key: remotePresetStripKey,
                              presets: presets,
                              selected: _selectedPreset,
                              open: false,
                              locked: widget.presetLocked,
                              busy: _presetBusy,
                              onToggle: _togglePresetPicker,
                              onPick: (AgentPresetInfo preset) =>
                                  unawaited(_selectPreset(preset)),
                            )
                          : null,
                      modelPill: showModelPill ? _modelPill() : null,
                      todoPill: showTodoPill ? _todoPill() : null,
                      queuedLabel: showModeHint
                          ? '已排 ${widget.queuedCount} 条'
                          : null,
                    ),
                  ),
                ),
              if (_presetNotice != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.pageMargin,
                    AppSpacing.none,
                    AppSpacing.pageMargin,
                    AppSpacing.xs,
                  ),
                  child: Text(
                    _presetNotice!,
                    style: PartnerTypography.chatBody(tokens).copyWith(
                      fontSize: PartnerTypography.label,
                      color: tokens.textTertiary,
                    ),
                  ),
                ),
              Builder(
                builder: (surfaceContext) {
                  if (widget.onMeasureOpaqueSurface != null) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && surfaceContext.mounted) {
                        widget.onMeasureOpaqueSurface?.call(surfaceContext);
                      }
                    });
                  }
                  return Container(
                    color: tokens.surfaceBase,
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.xs,
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                    ),
                    child: gatedComposer(constraints.maxWidth),
                  );
                },
              ),
            ],
          );
        },
      ),
    );
  }

  static const String _shortHint = '给电脑发指令';
  static const String _fullHint = '给电脑发指令 · @文件 /命令';

  String _hintText(double width) {
    switch (widget.shape) {
      case RemoteComposerShape.canSend:
        // 仅为空白提示预留字宽，不影响通用输入区换行、焦点或候选面板。
        // 按全角上界估算，避免每次输入都重新测量字符串。
        const sides =
            AppSpacing.pageMargin +
            PartnerChatMetrics.composerPadRight +
            PartnerChatMetrics.sendButtonSize +
            AppSpacing.sm;
        final fieldWidth = width - sides * 2;
        final em = PartnerTypography.chatInput(context.tokenColors).fontSize!;
        return fieldWidth >=
                MediaQuery.textScalerOf(context).scale(em) * _fullHint.length
            ? _fullHint
            : _shortHint;
      case RemoteComposerShape.generating:
        // 默认档位是插队：占位只留动作语义，「电脑正在生成」由停止键表达。
        return '发送会插进这轮';
      case RemoteComposerShape.queued:
        // 已排队只说明「上一句还在排队」，不影响这一句：新消息照样插队。
        return '已排 ${widget.queuedCount} 条，发送仍会插进这轮';
      case RemoteComposerShape.disabled:
        // 占位文案说清「为什么不能输入」：归档态就写归档，断线态写断线，
        // 不再一律回落到通用的「连接恢复后可继续输入」。
        return widget.disabledReason ?? '连接恢复后可继续输入';
    }
  }

  /// 模型微胶囊：读的是顶栏同一份模型名，点它复用顶栏的模型选择器。
  Widget _modelPill() {
    final String label = widget.modelPillLabel!.trim();
    final bool canOpen = widget.onOpenModelPicker != null;
    return MicroChip(
      key: const Key('remote.composer.model'),
      label: label,
      icon: AppIcons.aiSpark,
      showChevron: canOpen,
      tooltip: canOpen ? '切换模型：$label' : '当前模型：$label',
      semanticLabel: '当前模型 $label',
      onTap: canOpen ? () => unawaited(widget.onOpenModelPicker!()) : null,
    );
  }

  /// 待办微胶囊：只在会话确实有待办时出现，点它不跳转（只报进度）。
  Widget _todoPill() {
    final String label = widget.todoPillLabel!.trim();
    return MicroChip(
      label: label,
      icon: AppIcons.listPlus,
      readOnly: true,
      semanticLabel: label,
    );
  }
}
