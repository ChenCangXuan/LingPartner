part of 'desktop_identity.dart';

class _IdentityEditor extends StatefulWidget {
  const _IdentityEditor(this.current, this.switching);
  final bool switching;
  final CompanionProfile current;

  @override
  State<_IdentityEditor> createState() => _IdentityEditorState();
}

class _IdentityEditorState extends State<_IdentityEditor> {
  late final _name = TextEditingController(text: widget.current.displayName);
  late final _notes = TextEditingController(text: widget.current.userNotes);
  late final _initialImage = DesktopIdentity._pack(widget.current);
  late String _image = _initialImage;
  String? _preview;
  CompanionProfile? _target;
  String? _error;
  bool _busy = false;

  bool get _dirty =>
      _name.text.trim() != widget.current.displayName ||
      _notes.text.trim() != widget.current.userNotes ||
      _image != _initialImage;

  @override
  void dispose() {
    _name.dispose();
    _notes.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (widget.switching) _changePartner();
  }

  void _back() {
    if (_busy) return;
    if (widget.switching || (_target == null && _preview == null)) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _preview = null;
      _target = null;
      _error = null;
    });
  }

  void _changePartner() {
    final other = CompanionProfileStore.builtInPersonas.firstWhere(
      (key) => key != widget.current.personaKey,
    );
    setState(() {
      _target = activeCompanionNotifier.value.profileFor(other);
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_busy || (_target == null && _name.text.trim().isEmpty)) return;
    final choice =
        _target ??
        widget.current.copyWith(
          displayName: _name.text.trim(),
          userNotes: _notes.text.trim(),
        );
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = await DesktopIdentity._save(
        widget.current,
        choice,
        image: _target == null && _image != _initialImage ? _image : null,
      );
      if (mounted) Navigator.of(context).pop(saved);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error is _SaveFailure ? error.message : '暂时无法确认保存结果，请重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final target = _target;
    final switching = target != null;
    final subpage = switching || preview != null;
    return PopScope<CompanionProfile>(
      canPop: !_busy,
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _back},
        child: Focus(
          autofocus: true,
          skipTraversal: true,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: PartnerTheme.formMaxWidth,
              ),
              child: AppCenterDialog(
                key: ValueKey((switching, preview != null)),
                title: switching
                    ? '切换伙伴'
                    : preview != null
                    ? '选择形象'
                    : null,
                showClose: false,
                maxHeightFraction: AppCenterDialog.heightTall,
                onBack: subpage && !widget.switching && !_busy ? _back : null,
                actions: preview == null ? _actions(switching) : null,
                child: preview != null
                    ? _picker(preview)
                    : target != null
                    ? _confirmation(target)
                    : _form(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _actions(bool switching) {
    final canSave = switching || (_dirty && _name.text.trim().isNotEmpty);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_error case final message?) ...[
          DesktopPreferenceNotice(message, error: true),
          const SizedBox(height: AppSpacing.md),
        ],
        AppDialogActions(
          cancelLabel: switching ? '先不换' : '取消',
          onCancel: _back,
          cancelEnabled: !_busy,
          confirmLabel: _error != null
              ? '重试'
              : switching
              ? '确认切换'
              : '保存',
          onConfirm: canSave && !_busy ? _submit : null,
          confirmLoading: _busy,
        ),
      ],
    );
  }

  Widget _form() {
    final name = _name.text.trim();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _heading(
          widget.current,
          name.isEmpty ? widget.current.displayName : name,
          _editableAvatar(),
        ),
        const SizedBox(height: AppSpacing.xl),
        AppInput(
          key: const ValueKey('desktop.identity.name'),
          controller: _name,
          label: '伙伴称呼',
          hint: '你想怎么称呼这位伙伴？',
          errorText: name.isEmpty ? '请填写伙伴称呼' : null,
          enabled: !_busy,
          textInputAction: TextInputAction.next,
          onChanged: (_) => setState(() => _error = null),
        ),
        const SizedBox(height: AppSpacing.lg),
        AppInput(
          key: const ValueKey('desktop.identity.notes'),
          controller: _notes,
          label: '相处偏好（选填）',
          hint: '比如，叫我小林。聊心事时，先听我说完。',
          enabled: !_busy,
          minLines: 2,
          maxLines: 4,
          keyboardType: TextInputType.multiline,
          onChanged: (_) => setState(() => _error = null),
        ),
        if (CompanionProfileStore.builtInPersonas.contains(
          widget.current.personaKey,
        )) ...[
          const SizedBox(height: AppSpacing.md),
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              label: '切换伙伴',
              icon: AppIcons.arrowLeftRight,
              size: AppButtonSize.small,
              variant: AppButtonVariant.neutralText,
              onPressed: _busy ? null : _changePartner,
            ),
          ),
        ],
      ],
    );
  }

  Widget _heading(CompanionProfile profile, String name, Widget portrait) {
    final colors = context.tokenColors;
    final line = switch (profile.personaKey) {
      PartnerPersonaKeys.dafeiyu => '嘴硬心软，惦记着你，也惦记着夜宵。',
      PartnerPersonaKeys.jiqimao => '眼尖心细，最会把零碎的线索串起来。',
      _ => null,
    };
    return Row(
      children: [
        portrait,
        const SizedBox(width: AppSpacing.lg),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                child: Text(
                  name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.readingTitle.copyWith(
                    fontSize: PartnerTypography.h2,
                    color: colors.textPrimary,
                  ),
                ),
              ),
              if (line != null) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  line,
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _editableAvatar() {
    final colors = context.tokenColors;
    return Tooltip(
      message: '更换伙伴形象',
      child: InkWell(
        key: const ValueKey('desktop.identity.avatar'),
        customBorder: const CircleBorder(),
        onTap: _busy ? null : () => setState(() => _preview = _image),
        child: Stack(
          alignment: Alignment.bottomRight,
          children: [
            DesktopIdentity.avatar(widget.current.copyWith(packId: _image)),
            DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colors.surfaceCard,
                border: Border.all(color: colors.dividerLine),
              ),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xs),
                child: Icon(
                  AppIcons.appearance,
                  size: AppIconSize.sm,
                  color: colors.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _picker(String preview) => _DressPicker(
    preview,
    (id) => setState(() => _preview = id),
    () => setState(() {
      _image = preview;
      _preview = null;
      _error = null;
    }),
    _back,
  );

  Widget _confirmation(CompanionProfile other) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _heading(other, other.displayName, DesktopIdentity.avatar(other)),
      const SizedBox(height: AppSpacing.lg),
      Text(
        '两位伙伴的对话和记忆分开保存。原来的聊天会保留，随时可以切回。',
        style: context.textTheme.bodyMedium?.copyWith(
          color: context.tokenColors.textPrimary,
        ),
      ),
      if (other.includeSharedUserBackground) ...[
        const SizedBox(height: AppSpacing.sm),
        Text(
          '你的基本资料仍按原设置共享。',
          style: context.textTheme.bodySmall?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
      ],
      if (_dirty) ...[
        const SizedBox(height: AppSpacing.md),
        const DesktopPreferenceNotice('切换会放弃这次还没保存的修改。'),
      ],
    ],
  );
}
