part of 'notes_editor_page.dart';

const _notePageInsets = EdgeInsets.fromLTRB(
  AppSpacing.pageMargin,
  AppSpacing.sm,
  AppSpacing.pageMargin,
  AppSpacing.xl,
);
const double _noteStoryBannerHeight = 136;
const double _noteStoryArtWidth = 112;
const double _noteStoryArtHeight = 106;

class _NoteEditPosition {
  const _NoteEditPosition({
    required this.offset,
    required this.title,
    required this.body,
    required this.focus,
  });

  final double offset;
  final TextSelection title;
  final TextSelection body;
  final FocusNode? focus;
}

TextStyle _noteTitleStyle(BuildContext context) => PartnerTypography
    .readingTitle
    .copyWith(color: context.tokenColors.textPrimary);

Widget _noteAction({
  Key? key,
  required String label,
  required VoidCallback? onPressed,
  AppButtonVariant variant = AppButtonVariant.text,
}) => ConstrainedBox(
  constraints: const BoxConstraints(
    minWidth: PartnerTheme.sizeTouchTarget,
    minHeight: PartnerTheme.sizeTouchTarget,
  ),
  child: AppButton(
    key: key,
    label: label,
    onPressed: onPressed,
    variant: variant,
    size: AppButtonSize.large,
  ),
);

class _NoteActions extends StatelessWidget {
  const _NoteActions({required this.actions});

  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Divider(
        height: AppSpacing.dividerWidth,
        thickness: AppSpacing.dividerWidth,
        color: context.tokenColors.dividerSubtle,
      ),
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.pageMargin,
          vertical: AppSpacing.xs,
        ),
        child: SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: actions.length > 1
                ? WrapAlignment.spaceBetween
                : WrapAlignment.start,
            spacing: AppSpacing.buttonGap,
            runSpacing: AppSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: actions,
          ),
        ),
      ),
    ],
  );
}

class _NoteStoryBanner extends StatelessWidget {
  const _NoteStoryBanner({required this.motif});

  final StoryMotif motif;

  @override
  Widget build(BuildContext context) => SizedBox(
    key: const ValueKey('notes.read.storyBanner'),
    height: _noteStoryBannerHeight,
    width: double.infinity,
    child: Center(
      child: SizedBox(
        width: _noteStoryArtWidth,
        height: _noteStoryArtHeight,
        child: StoryArt(motif),
      ),
    ),
  );
}

class _NoteReading extends StatelessWidget {
  const _NoteReading({
    required this.preview,
    required this.dirty,
    required this.title,
    required this.kind,
    required this.folder,
    required this.body,
    required this.scroll,
    required this.art,
    required this.cover,
    required this.noteDate,
    required this.materials,
    required this.inlineBody,
  });

  final bool preview;
  final bool dirty;
  final String title;
  final String? kind;
  final String folder;
  final String body;
  final ScrollController? scroll;
  final StoryMotif? art;
  final NoteCoverArt? cover;
  final DateTime? noteDate;
  final Widget? materials;
  final Widget? inlineBody;

  @override
  Widget build(BuildContext context) {
    final motif = art;
    return SingleChildScrollView(
      key: ValueKey(preview ? 'notes.preview.scroll' : 'notes.read.scroll'),
      controller: scroll,
      padding: _notePageInsets.copyWith(top: AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (preview || dirty)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Text(
                preview ? (dirty ? '草稿预览 · 未保存' : '只读预览') : '草稿 · 未保存',
                style: context.textTheme.labelMedium?.copyWith(
                  color: context.colorScheme.primary,
                ),
              ),
            ),
          if (cover != null) ...[
            NoteCover(
              key: ValueKey<String>(
                preview ? 'notes.preview.cover' : 'notes.read.cover',
              ),
              title: title.isEmpty ? '未命名笔记' : title,
              kindLabel: kind ?? '笔记',
              date: noteDate ?? DateTime.now(),
              art: cover!,
            ),
            if (folder.trim().isNotEmpty) ...[
              const SizedBox(height: AppSpacing.sm),
              _NoteMeta(kind: null, folder: folder),
            ],
          ] else ...[
            Semantics(
              header: true,
              child: Text(
                title.isEmpty ? '未命名笔记' : title,
                style: _noteTitleStyle(context),
              ),
            ),
            _NoteMeta(kind: kind, folder: folder),
          ],
          const SizedBox(height: AppSpacing.lg),
          if (body.trim().isEmpty)
            Text(
              '（正文为空）',
              style: context.textTheme.bodyMedium?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            )
          else
            inlineBody ??
                partnerRichMarkdownText(
                  context,
                  body,
                  key: AutomationKeys.notesEditorPreview,
                  style: context.textTheme.bodyLarge?.copyWith(
                    height: AppSpacing.textLineHeightRelaxed,
                  ),
                ),
          if (cover == null && motif != null) ...[
            const SizedBox(height: AppSpacing.lg),
            _NoteStoryBanner(motif: motif),
          ],
          if (materials case final section?)
            Align(alignment: AlignmentDirectional.centerStart, child: section),
        ],
      ),
    );
  }
}

bool _noteHasColumns(BuildContext context, BoxConstraints constraints) =>
    constraints.maxWidth >= AppSpacing.space16 * 4 &&
    MediaQuery.textScalerOf(context).scale(PartnerTypography.titleMedium) <=
        PartnerTypography.h3;

class _NoteMeta extends StatelessWidget {
  const _NoteMeta({
    required this.kind,
    required this.folder,
    this.onKind,
    this.onFolder,
  });

  final String? kind;
  final String folder;
  final VoidCallback? onKind;
  final VoidCallback? onFolder;

  @override
  Widget build(BuildContext context) {
    final pieces = [
      if (kind case final String current)
        _meta(
          context,
          label: '分类',
          value: current,
          icon: AppIcons.list,
          onTap: onKind,
          key: const ValueKey('notes.editor.kind'),
        ),
      _meta(
        context,
        label: '文件夹',
        value: folder.isEmpty ? '未归档' : folder,
        icon: AppIcons.folderOpen,
        onTap: onFolder,
        key: AutomationKeys.notesEditorMove,
      ),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs, bottom: AppSpacing.sm),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (pieces.length == 1 || !_noteHasColumns(context, constraints)) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: pieces,
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: pieces[0]),
              const SizedBox(width: AppSpacing.buttonGap),
              Expanded(child: pieces[1]),
            ],
          );
        },
      ),
    );
  }

  Widget _meta(
    BuildContext context, {
    required String label,
    required String value,
    required IconData icon,
    required VoidCallback? onTap,
    required Key key,
  }) {
    final tokens = context.tokenColors;
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.s1_5),
      child: Row(
        children: [
          Icon(icon, size: AppIconSize.sm, color: tokens.iconSecondary),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text.rich(
              TextSpan(
                text: '$label ',
                children: [
                  TextSpan(
                    text: value,
                    style: TextStyle(
                      color: tokens.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ),
          if (onTap != null)
            Icon(
              AppIcons.chevronDown,
              size: AppIconSize.sm,
              color: tokens.iconSecondary,
            ),
        ],
      ),
    );
    if (onTap == null) return row;
    return AppTapTarget(
      key: key,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        child: Align(alignment: AlignmentDirectional.centerStart, child: row),
      ),
    );
  }
}

class _NoteEditing extends StatelessWidget {
  const _NoteEditing({
    required this.scroll,
    required this.title,
    required this.titleFocus,
    required this.body,
    required this.bodyFocus,
    required this.kind,
    required this.folder,
    required this.dirty,
    required this.enabled,
    required this.onKind,
    required this.onFolder,
  });

  final ScrollController scroll;
  final TextEditingController title;
  final FocusNode titleFocus;
  final TextEditingController body;
  final FocusNode bodyFocus;
  final String? kind;
  final String folder;
  final bool dirty;
  final bool enabled;
  final VoidCallback onKind;
  final VoidCallback onFolder;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    key: const ValueKey('notes.edit.scroll'),
    controller: scroll,
    padding: _notePageInsets,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 文档标题与正文同在纸面，文件夹/分类才属于元信息。
        Semantics(
          label: '标题',
          child: TextField(
            key: AutomationKeys.notesEditorTitle,
            contextMenuBuilder: AppTextSelectionMenu.editable,
            focusNode: titleFocus,
            controller: title,
            enabled: enabled,
            maxLines: null,
            maxLength: 200,
            textInputAction: TextInputAction.next,
            inputFormatters: [FilteringTextInputFormatter.singleLineFormatter],
            onSubmitted: (_) => bodyFocus.requestFocus(),
            style: _noteTitleStyle(context),
            buildCounter:
                (
                  context, {
                  required currentLength,
                  required isFocused,
                  required maxLength,
                }) => isFocused
                ? Text(
                    '$currentLength/$maxLength',
                    style: context.textTheme.labelSmall,
                  )
                : null,
            decoration: InputDecoration(
              hintText: '标题',
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              disabledBorder: InputBorder.none,
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                  color: context.colorScheme.primary,
                  width: AppSpacing.hairline,
                ),
              ),
              isCollapsed: true,
              contentPadding: const EdgeInsets.symmetric(
                vertical: AppSpacing.xs,
              ),
            ),
          ),
        ),
        _NoteMeta(
          kind: kind,
          folder: folder,
          onKind: enabled ? onKind : null,
          onFolder: enabled ? onFolder : null,
        ),
        Divider(
          height: AppSpacing.sm,
          thickness: AppSpacing.dividerWidth,
          color: context.tokenColors.dividerLine,
        ),
        const SizedBox(height: AppSpacing.md),
        SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              Text('正文', style: context.textTheme.labelLarge),
              Text(
                dirty ? 'Markdown 源文本 · 未保存' : 'Markdown 源文本',
                style: context.textTheme.bodySmall?.copyWith(
                  color: context.tokenColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        Semantics(
          label: '正文',
          child: AppInput(
            key: AutomationKeys.notesEditorContent,
            controller: body,
            focusNode: bodyFocus,
            enabled: enabled,
            maxLines: null,
            minLines: 8,
            keyboardType: TextInputType.multiline,
            hint: '写点什么…',
            textStyle: const TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              fontFamily: PartnerTypography.fontFamilySans,
              fontFamilyFallback: PartnerTypography.fontFamilySansFallback,
              height: AppSpacing.textLineHeightRelaxed,
            ),
          ),
        ),
      ],
    ),
  );
}

Future<String?> _pickNoteKind(BuildContext context, String current) =>
    AppCenterDialog.showWithTitle<String>(
      context,
      title: '笔记分类',
      subtitle: '分类用于筛选，不会改变文件夹。',
      child: Builder(
        builder: (context) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final kind in ['memo', 'diary', 'review', 'knowledge'])
              Semantics(
                selected: current == kind,
                child: AppTapTarget(
                  key: ValueKey('notes.editor.kind.$kind'),
                  onTap: () => Navigator.of(context).pop(kind),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: PartnerTheme.sizeTouchTarget,
                    ),
                    child: Row(
                      children: [
                        Expanded(child: Text(notesKindLabel(kind))),
                        if (current == kind)
                          Icon(
                            AppIcons.check,
                            color: context.colorScheme.primary,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );

Future<String?> _editNoteFolder(
  BuildContext context, {
  required String initial,
  required bool canClear,
}) => AppCenterDialog.showWithTitle<String>(
  context,
  title: '文件夹',
  subtitle: canClear ? '例如 工作/录音，留空为未归档。' : '例如 工作/录音。这里不会改变分类。',
  child: _NoteFolderInput(initial: initial, canClear: canClear),
);

class _NoteFolderInput extends StatefulWidget {
  const _NoteFolderInput({required this.initial, required this.canClear});
  final String initial;
  final bool canClear;

  @override
  State<_NoteFolderInput> createState() => _NoteFolderInputState();
}

class _NoteFolderInputState extends State<_NoteFolderInput> {
  late final TextEditingController _field = TextEditingController(
    text: widget.initial,
  );
  String? _message;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _finish() {
    final result = FolderPathRules.normalize(_field.text);
    if (!widget.canClear && result.ok && result.path == null) {
      setState(() => _message = '暂不能移到未归档，请填写文件夹路径');
      return;
    }
    // Keep exactly what the user entered. The repository validates on save.
    Navigator.of(context).pop(_field.text);
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      AppInput(
        key: const ValueKey('notes.editor.folder.path'),
        label: '文件夹路径',
        controller: _field,
        errorText: _message,
        onChanged: (_) {
          if (_message != null) setState(() => _message = null);
        },
        onSubmitted: (_) => _finish(),
      ),
      const SizedBox(height: AppSpacing.sm),
      Wrap(
        alignment: WrapAlignment.end,
        spacing: AppSpacing.buttonGap,
        runSpacing: AppSpacing.xs,
        children: [
          _noteAction(
            label: '取消',
            variant: AppButtonVariant.secondary,
            onPressed: () => Navigator.of(context).pop(),
          ),
          _noteAction(
            label: '确定',
            variant: AppButtonVariant.primary,
            onPressed: _finish,
          ),
        ],
      ),
    ],
  );
}
