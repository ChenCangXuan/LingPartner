part of 'persona_panel_page.dart';

final class _SectionSaveOutcome {
  const _SectionSaveOutcome.saved(this.revision)
    : message = null,
      needsFreshSource = false;
  const _SectionSaveOutcome.rejected(
    this.message, {
    this.needsFreshSource = false,
  }) : revision = null;

  final int? revision;
  final String? message;
  final bool needsFreshSource;
}

/// This root route is intentionally local to self-cognition. AppShell's tab
/// switching must not be able to pop a dirty editor from its inner navigator.
class _SectionRevisionPage extends StatefulWidget {
  const _SectionRevisionPage({
    required this.title,
    required this.section,
    required this.save,
    this.sourceEpoch,
  });

  final String title;
  final NarrativeSection section;
  final Future<_SectionSaveOutcome> Function(String body) save;

  /// 来源代际：数值变了说明用户换到了别人名下，草稿不再属于当前来源。
  final ValueListenable<int>? sourceEpoch;

  @override
  State<_SectionRevisionPage> createState() => _SectionRevisionPageState();
}

class _SectionRevisionPageState extends State<_SectionRevisionPage> {
  late final TextEditingController _draft = TextEditingController(
    text: widget.section.body,
  );
  final FocusNode _inputFocus = FocusNode();
  bool _saving = false;
  bool _checkingDiscard = false;
  bool _needsFreshSource = false;
  String? _problem;
  int? _savedRevision;

  /// 打开时的来源代际；与最新值不一致就说明用户已经换到别人名下。
  ///
  /// 必须在 initState 里立刻取值：写成 `late final ... = widget...value` 是
  /// 惰性求值，第一次读到它时可能已经换过人，那就永远比不出来了。
  late int _openedEpoch;
  bool _sourceLeft = false;

  /// 这一页自己的路由；在 [didChangeDependencies] 里记下，关闭时只认它。
  ModalRoute<Object?>? _route;

  /// 来源是否仍是打开这一页的那一位。
  bool get _sourceIsCurrent =>
      (widget.sourceEpoch?.value ?? 0) == _openedEpoch;

  @override
  void initState() {
    super.initState();
    _openedEpoch = widget.sourceEpoch?.value ?? 0;
    widget.sourceEpoch?.addListener(_onSourceEpochChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  /// 还没提交过就被换人的说法。
  static const String _leftIdleWord =
      '已经换到另一位伙伴。这份草稿属于刚才那位，没有保存，可以先复制草稿。';

  /// 提交在途时被换人的说法：这次写入发去了原来那位名下，但**不知道**落没落盘，
  /// 不能替用户宣称「一定没保存」。
  static const String _leftWhileSavingWord =
      '已经换到另一位伙伴。这份草稿属于刚才那位：这次提交可能已经写入、也可能没有，'
      '请回到那位名下确认。可以先复制草稿。';

  void _onSourceEpochChanged() {
    if (!mounted || _sourceLeft) return;
    if (_sourceIsCurrent) return;
    _markSourceLeft(whileSaving: _saving);
  }

  /// 把草稿标成「不属于眼前这个人」，但**不丢**：输入框内容原样留着让用户复制。
  ///
  /// 这一页挂在根路由上，下层档案页换人不会把它一起拆掉，所以这里只改说法，
  /// 不关页、不清空。
  void _markSourceLeft({required bool whileSaving}) {
    if (!mounted) return;
    setState(() {
      _saving = false;
      _sourceLeft = true;
      _needsFreshSource = true;
      _problem = whileSaving ? _leftWhileSavingWord : _leftIdleWord;
    });
  }

  @override
  void dispose() {
    widget.sourceEpoch?.removeListener(_onSourceEpochChanged);
    _draft.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  bool get _isCurrent =>
      mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  /// 关闭编辑器只关**自己这一层**。
  ///
  /// 用记下来的路由与导航器，而不是临场的 `Navigator.of(context).pop()`：
  /// 这一页可能已经不在栈顶（用户在上面开了别的页），也可能结果回来时下层
  /// 已经换过人；两种情况下 `pop` 都会关掉别人的页。路由已经不在栈里就什么都不做。
  void _closeEditor() {
    final ModalRoute<Object?>? route = _route;
    if (route == null) {
      // 还没挂上路由（理论上不会发生）：退回按 context 关，且只在自己是最上层时。
      if (_isCurrent) Navigator.of(context).pop<int>(_savedRevision);
      return;
    }
    final NavigatorState? navigator = route.navigator;
    if (navigator == null || !route.isActive) return;
    // 不在栈顶就不关：这时 pop 关掉的是压在这一页上面的那一层。
    if (!route.isCurrent) return;
    navigator.pop<int>(_savedRevision);
  }

  Future<void> _requestExit({bool fromSystemBack = false}) async {
    if (!_isCurrent || _saving || _checkingDiscard) return;
    if (fromSystemBack && MediaQuery.viewInsetsOf(context).bottom > 0) {
      _inputFocus.unfocus();
      return;
    }
    if (_savedRevision != null || _draft.text == widget.section.body) {
      _closeEditor();
      return;
    }
    _inputFocus.unfocus();
    _checkingDiscard = true;
    try {
      final bool? discard = await AppConfirmDialog.show(
        context,
        title: '放弃未保存的修改？',
        content: '留下可以继续编辑，放弃不会改动已保存的内容。',
        confirmLabel: '放弃修改',
        cancelLabel: '继续编辑',
        destructive: true,
        irreversible: true,
      );
      if (discard == true) _closeEditor();
    } finally {
      _checkingDiscard = false;
    }
  }

  Future<void> _submit() async {
    // 提交前再验一次来源：只靠监听器的话，通知可能还没送到（代际的失效是
    // 静默的，提示要等帧后），这一下按下就会把甲的话写进乙名下。
    if (!_isCurrent ||
        _saving ||
        _savedRevision != null ||
        _checkingDiscard ||
        _needsFreshSource ||
        _sourceLeft) {
      return;
    }
    if (!_sourceIsCurrent) {
      _markSourceLeft(whileSaving: false);
      return;
    }
    final String proposed = _draft.text;
    setState(() {
      _saving = true;
      _problem = null;
    });
    // Retain the attempted text in this route, independent of the source page.
    final _SectionSaveOutcome outcome = await widget.save(proposed);
    if (!mounted) return;
    // 保存途中换了人：这次结果不属于眼前这位。既不认「已保存」，也不自动关页，
    // 草稿留在输入框里让用户复制走，提示改成已换人。
    if (!_sourceIsCurrent) {
      _markSourceLeft(whileSaving: true);
      return;
    }
    setState(() {
      _saving = false;
      _savedRevision = outcome.revision;
      _problem = outcome.message;
      _needsFreshSource = outcome.needsFreshSource;
    });
    if (outcome.revision != null) _closeEditor();
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool writable = !_saving && _savedRevision == null;
    final String? problem = _problem;
    final Widget? feedback = problem == null
        ? null
        : Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: Semantics(
              liveRegion: true,
              child: Text(
                problem,
                key: const ValueKey<String>('persona.revision.problem'),
                style: PartnerTypography.sectionTitleOf(
                  tokens,
                  size: PartnerTypography.uiSmall,
                  color: tokens.textPrimary,
                ),
              ),
            ),
          );
    return PopScope<int>(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, int? _) {
        if (!didPop) unawaited(_requestExit(fromSystemBack: true));
      },
      child: Scaffold(
        key: const ValueKey<String>('persona.revision.editor'),
        backgroundColor: tokens.surfaceBase,
        body: LayoutBuilder(
          builder: (_, BoxConstraints viewport) {
            // A shallow viewport with IME needs room for the text and actions,
            // not an extra fixed title and two lines of fixed status text.
            final bool compact = viewport.maxHeight < 230;
            return Column(
              children: <Widget>[
                if (!compact)
                  AppTopBar(
                    title: '修订自我认知',
                    leading: AppTopBarButton.back(
                      context,
                      onPressed: () => unawaited(_requestExit()),
                    ),
                  ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.lg,
                      AppSpacing.pageMargin,
                      AppSpacing.md,
                    ),
                    children: <Widget>[
                      Text(
                        widget.title,
                        style: PartnerTypography.cardTitle(
                          tokens,
                          size: PartnerTypography.titleLarge,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        '基于第 ${widget.section.revision} 版 · 只有提交才会保存',
                        style: PartnerTypography.monoNum(
                          tokens.textSecondary,
                          size: PartnerTypography.uiSmall,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      if (compact && feedback != null) feedback,
                      AppInput(
                        key: const ValueKey<String>('persona.revision.draft'),
                        controller: _draft,
                        focusNode: _inputFocus,
                        label: '我的修订',
                        hint: '输入修订后的自我描述',
                        keyboardType: TextInputType.multiline,
                        minLines: 4,
                        maxLines: 9,
                        enabled: writable,
                      ),
                      if (_needsFreshSource) ...<Widget>[
                        const SizedBox(height: AppSpacing.md),
                        AppButton(
                          label: '复制草稿',
                          icon: AppIcons.copy,
                          variant: AppButtonVariant.secondary,
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: _draft.text),
                            );
                            if (context.mounted && _isCurrent) {
                              AppToast.show(context, message: '已复制草稿');
                            }
                          },
                        ),
                      ],
                    ],
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: tokens.dividerLine)),
                  ),
                  child: SafeArea(
                    top: false,
                    minimum: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (!compact && feedback != null) feedback,
                        if (_savedRevision != null)
                          AppButton(label: '已保存 · 返回', onPressed: _closeEditor)
                        else
                          AppDialogActions(
                            confirmLabel: '提交修订',
                            confirmKey: const ValueKey<String>(
                              'persona.revision.submit',
                            ),
                            confirmLoading: _saving,
                            confirmLoadingLabel: '正在保存',
                            onConfirm: writable && !_needsFreshSource
                                ? _submit
                                : null,
                            cancelEnabled: !_saving,
                            onCancel: () => unawaited(_requestExit()),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
