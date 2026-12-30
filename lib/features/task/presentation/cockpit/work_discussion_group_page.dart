part of 'work_discussion_groups.dart';

class _TopicDraft {
  _TopicDraft(this.mode);
  String mode;
  String? recipient, target;
  final messages = <String?, String>{};
  final materials = <String?, Set<String>>{};
  Set<String> get files => materials.putIfAbsent(recipient, () => <String>{});
}

class _GroupPage extends StatefulWidget {
  const _GroupPage({
    super.key,
    required this.api,
    required this.initial,
    this.onBack,
  });
  final WorkGroups api;
  final WorkGroup initial;
  final VoidCallback? onBack;
  @override
  State<_GroupPage> createState() => _GroupPageState();
}

class _GroupPageState extends State<_GroupPage> {
  late WorkGroup topic = widget.initial;
  WorkGroups get api => widget.api;
  _TopicDraft get draft =>
      api._drafts.putIfAbsent(topic.topicId, () => _TopicDraft(topic.reply));
  final input = TextEditingController();
  final focus = FocusNode();
  final scroll = ScrollController();
  Timer? timer;
  void latest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        scroll.animateTo(
          scroll.position.maxScrollExtent,
          duration: PartnerTheme.normal,
          curve: Curves.easeOut,
        );
      }
    });
  }

  int epoch = 0;
  RpcValues? data;
  bool busy = false, failed = false;
  List<RpcValues> get people => _rows(data!['people']);
  List<WorkGroup> get topics =>
      _rows(data!['topics']).map(WorkGroup._).toList();
  String name(Object? id) =>
      people.where((p) => p['id'] == id).firstOrNull?['name'] as String? ??
      '已离任成员';
  void restore() => input.text = draft.messages[draft.recipient] ?? '';
  @override
  void initState() {
    super.initState();
    api.accessChanges?.addListener(check);
    restore();
    input.addListener(_saveDraft);
    load();
  }

  @override
  void didUpdateWidget(_GroupPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.api, api)) {
      oldWidget.api.accessChanges?.removeListener(check);
      api.accessChanges?.addListener(check);
      data = null;
      topic = widget.initial;
      restore();
      load();
    }
  }

  void _saveDraft() {
    if (api._ok) draft.messages[draft.recipient] = input.text;
  }

  void check() {
    if (api._ok) return;
    timer?.cancel();
    epoch++;
    input.clear();
    api._drafts.clear();
    if (mounted) {
      setState(() {
        data = null;
        failed = true;
      });
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    focus.dispose();
    scroll.dispose();
    input.dispose();
    api.accessChanges?.removeListener(check);
    super.dispose();
  }

  Future<void> load({int? cursor}) async {
    timer?.cancel();
    final ticket = ++epoch;
    try {
      final page = await api._call('read', {
        'id': topic.topicId,
        'cursor': ?cursor,
      });
      if (!mounted || ticket != epoch) return;
      if (cursor != null) {
        page['items'] = [..._rows(page['items']), ..._rows(data!['items'])];
      }
      final follow =
          cursor == null &&
          data?['pending'] == true &&
          scroll.hasClients &&
          scroll.position.extentAfter < PartnerTheme.sizeTouchTarget * 2;
      setState(() {
        data = page;
        failed = false;
      });
      if (follow) latest();
      if (page['pending'] == true) {
        timer = Timer(const Duration(seconds: 1), load);
      }
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() {
          data = null;
          failed = true;
        });
      }
    }
  }

  void switchTopic(WorkGroup next) {
    if (!mounted) return;
    setState(() {
      topic = next;
      data = null;
      restore();
    });
    load();
  }

  Future<String?> choose(
    String title,
    Map<String, String> choices, {
    String? description,
    String? confirm,
    bool details = false,
    String? selected,
  }) {
    return AppCenterDialog.showBuilder<String>(
      context,
      builder: (ctx) => AppCenterDialog(
        formWidth: true,
        title: title,
        actions: confirm != null
            ? AppDialogActions(
                confirmLabel: confirm,
                onConfirm: () => Navigator.pop(ctx, 'yes'),
                onCancel: () => Navigator.pop(ctx),
              )
            : details
            ? AppDialogActions.dismissOnly(
                label: '知道了',
                onDismiss: () => Navigator.pop(ctx),
              )
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (description != null)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                child: Text(description, style: ctx.textTheme.bodyMedium),
              ),
            if (choices.isEmpty && confirm == null && !details)
              const Text('暂无可选成员'),
            for (final e in choices.entries)
              InkWell(
                borderRadius: BorderRadius.circular(ctx.shape.radiusMd),
                onTap: () => Navigator.pop(ctx, e.key),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: PartnerTheme.sizeTouchTarget,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.sm,
                    ),
                    child: Row(
                      children: [
                        if (e.key == '+') ...[
                          Icon(
                            AppIcons.add,
                            size: AppIconSize.md,
                            color: ctx.tokenColors.primaryText,
                          ),
                          const SizedBox(width: AppSpacing.sm),
                        ],
                        Expanded(
                          child: Text(e.value, style: ctx.textTheme.bodyMedium),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Icon(
                          e.key == selected
                              ? AppIcons.check
                              : AppIcons.chevronRight,
                          size: AppIconSize.md,
                          color: ctx.tokenColors.textTertiary,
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
  }

  Future<String?> pick({bool other = false}) => choose('请谁答复', {
    for (final p in people)
      if (p['active'] == true && (!other || p['id'] != data!['owner']))
        p['id'] as String: '${p['name']} · ${p['mandate']}',
  });
  Future<void> selectTopic() async {
    final options = topics;
    final selected = await choose('切换话题', {
      for (final t in options) t.topicId: t.title,
      '+': '新建话题',
    }, selected: topic.topicId);
    if (!mounted || selected == null || data == null) return;
    final next = selected == '+'
        ? await api.create(context, group: topic)
        : options.firstWhere((t) => t.topicId == selected);
    if (next != null && mounted && api._ok) switchTopic(next);
  }

  Future<void> files() async {
    try {
      final current = draft;
      final peer = current.recipient;
      final result = await api._call('files', {'id': topic.topicId});
      if (!mounted ||
          data == null ||
          current != draft ||
          peer != draft.recipient) {
        return;
      }
      final options = _rows(result['files']);
      if (options.isEmpty) {
        _notice(context, '暂无可分享的成果。');
        return;
      }
      final values = {...draft.files};
      final ok = await AppCenterDialog.showBuilder<bool>(
        context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AppCenterDialog(
            formWidth: true,
            title: '共享材料',
            subtitle: '仅本轮分享，最多选择 8 份',
            actions: AppDialogActions(
              confirmLabel: '确认选择',
              onConfirm: () => Navigator.pop(ctx, true),
              onCancel: () => Navigator.pop(ctx),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final f in options)
                  AppCheckRow(
                    title: Text('${f['name']}'),
                    value: values.contains(f['id']),
                    onChanged: values.length >= 8 && !values.contains(f['id'])
                        ? null
                        : (v) => update(() {
                            if (v) {
                              values.add(f['id'] as String);
                            } else {
                              values.remove(f['id']);
                            }
                          }),
                  ),
              ],
            ),
          ),
        ),
      );
      if (ok == true &&
          mounted &&
          data != null &&
          current == draft &&
          peer == draft.recipient) {
        setState(() {
          draft.files
            ..clear()
            ..addAll(values);
        });
      }
    } catch (_) {
      if (mounted) _notice(context, '读取材料失败，请稍后再试。');
    }
  }

  Future<void> send({
    String purpose = '请教',
    String? target,
    String? text,
    String? consent,
    String? controllerId,
    int? expectedVersion,
  }) async {
    if (busy || data == null) return;
    if (expectedVersion != null && data!['version'] != expectedVersion) {
      _notice(context, '事项已有变化，请刷新后重新确认。');
      return;
    }
    final ordinary = text == null;
    final directed = ordinary && draft.recipient != null;
    final mode = ordinary ? draft.mode : 'mention';
    final body = text ?? input.text.trim();
    if (body.isEmpty) return;
    target ??= directed
        ? draft.recipient
        : mode == 'all'
        ? null
        : draft.target;
    if (mode != 'all' && target == null) {
      target = await pick();
      if (!mounted || data == null || target == null) return;
      setState(() => draft.target = target);
    }
    final action = switch (purpose) {
      '另交' => 'assign',
      '移交' => 'transfer',
      _ => 'send',
    };
    setState(() => busy = true);
    final original = draft;
    final peer = original.recipient;
    try {
      final result = await api._call(action, {
        'id': topic.topicId,
        'operation': const Uuid().v4(),
        'version': data!['version'],
        'target': ?target,
        'text': body,
        'consent': ?consent,
        'controllerId': ?controllerId,
        if (action == 'send') ...{
          'directed': directed,
          if (!directed) 'reply': mode,
          'purpose': purpose,
          'files': ordinary ? original.files.toList() : <String>[],
        },
      });
      if (!mounted || !api._ok) return;
      if (action == 'assign') {
        switchTopic(WorkGroup._(result));
        return;
      }
      if (action == 'transfer') {
        _notice(
          context,
          result['leadId'] == target ? '主办已移交。' : '仍待核验，原主办继续负责。',
        );
      } else if (result['accepted'] != true) {
        throw LocalRpcError.failed;
      }
      if (ordinary) {
        original.messages.remove(peer);
        original.materials.remove(peer);
        input.clear();
      } else if (action == 'send' && draft.recipient != null) {
        // 协助在独立输入框明确公开，切回群内查看进展，保留定向草稿。
        draft.recipient = null;
        restore();
      }
      await load();
      if (mounted) latest();
    } catch (_) {
      if (mounted) _notice(context, '操作未确认，请刷新后核对成员、权限和事项进度。');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> cooperate() async {
    final version = data!['version'] as int;
    final linked = topic.workId != null && data!['stage'] == 'open';
    final done = topic.workId != null && data!['stage'] == 'done';
    final canTransfer =
        linked &&
        data!['pendingLead'] == null &&
        people.any((p) => p['id'] == data!['owner'] && p['active'] == true) &&
        people.any((p) => p['id'] != data!['owner'] && p['active'] == true);
    final action = await choose(
      '协作方式',
      {
        '请教': '请教一个问题',
        if (canTransfer) '协助': '请协助一部分',
        if ((linked || done) && data!['pendingLead'] == null) '另交': '另交一件事',
        if (canTransfer) '询问接手': '移交这件事',
      },
      description: done
          ? '原事项已验收，另交将创建独立事项。'
          : linked
          ? null
          : '关联在办事项后可协助、另交和移交。',
    );
    if (action == null || !mounted || data == null) return;
    final target = await pick(other: action == '协助' || action == '询问接手');
    if (target == null || !mounted || data == null) return;
    if (action == '询问接手') {
      await transfer(target);
      return;
    }
    RpcValues? controller;
    if (action == '协助') {
      final id = topic.topicId;
      try {
        final result = await api._call('controllers', {
          'id': id,
          'version': version,
        });
        if (!mounted || data == null || id != topic.topicId) return;
        final options = _rows(result['items']);
        if (options.isEmpty) {
          _notice(context, '请先在关联工作区内让这位负责人交办一件手动验收的工作，等主控答复后再选。');
          return;
        }
        final original = options.where((v) => v['original'] == true);
        if (original.length == 1) {
          controller = original.single;
        } else {
          final chosen = await choose('选择执行主控', {
            for (final v in options) v['id'] as String: v['label'] as String,
          }, description: '请选择这个工作区内当前负责人尚未验收的主控。确认后，只与当前版本的事项关联。');
          if (!mounted ||
              data == null ||
              chosen == null ||
              id != topic.topicId) {
            return;
          }
          controller = options.singleWhere((v) => v['id'] == chosen);
        }
      } on Object {
        if (mounted) _notice(context, '无法核实执行主控，请检查本事项的授权和关联。');
        return;
      }
    }
    String text = '';
    final approved = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AppCenterDialog(
          formWidth: true,
          title: '$action · ${name(target)}',
          actions: AppDialogActions(
            confirmLabel: action == '另交'
                ? '确认交办'
                : action == '协助'
                ? '确认协助'
                : '发送',
            onConfirm: text.isEmpty ? null : () => Navigator.pop(ctx, true),
            onCancel: () => Navigator.pop(ctx),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpacing.md,
            children: [
              Text(
                action == '另交'
                    ? '为对方创建独立交办，原事项归属不变。'
                    : action == '协助'
                    ? '全群可见。本轮要求和协助答复将交给执行主控「${controller!['label']}」整合。不会转发私聊或其他消息。'
                    : '全群可见，只请对方答复。',
                style: ctx.textTheme.bodyMedium,
              ),
              AppInput(
                autofocus: true,
                minLines: 2,
                maxLines: 6,
                maxLength: 4000,
                hint: '写下具体要求',
                onChanged: (v) => update(() => text = v.trim()),
              ),
            ],
          ),
        ),
      ),
    );
    if (approved == true && mounted && data != null) {
      await send(
        purpose: action,
        target: target,
        text: text,
        controllerId: controller?['id'] as String?,
        expectedVersion: version,
      );
    }
  }

  Future<void> transfer(String target, {String? consent}) async {
    final title = consent == null ? '询问接手' : '确认移交';
    final before = data!;
    final ok = await choose(
      '$title · ${name(target)}',
      const {},
      confirm: title,
      description:
          '当前主办 · ${name(before['owner'])}\n在途操作 ${before['operations']} · 未答问题 ${before['questions']}\n成果材料 ${before['materials']} 份，需逐项核验。不会授予工作区写权限或分享私聊。\n${consent == null ? '先向全群询问，接手人答应后由你确认。' : '仅移交本事项，在途操作或材料未核验时仍由原主办负责。'}',
    );
    if (ok == 'yes' && mounted && data?['version'] == before['version']) {
      await send(
        purpose: consent == null ? '询问接手' : '移交',
        text: title,
        target: target,
        consent: consent,
      );
    }
  }

  Future<void> chooseReply() async {
    final selected = await choose('请谁答复', _replyModes, selected: draft.mode);
    if (selected == null || !mounted || data == null) return;
    final next = selected == 'all' ? null : await pick();
    if (!mounted || data == null || selected != 'all' && next == null) return;
    setState(() {
      draft.mode = selected;
      draft.target = next;
    });
  }

  Widget composer() {
    final peer = draft.recipient;
    final target = draft.target;
    final mode = draft.mode;
    final summary = peer != null
        ? '仅与${name(peer)}可见'
        : mode == 'all'
        ? '全群可见 · 全员各答一次'
        : target == null
        ? '全群可见 · 请选择答复人'
        : '全群可见 · 请${name(target)}${mode == 'first' ? '先' : ''}答复';
    final ink = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSegmentedControl.single(
            placement: SegmentedPlacement.formField,
            selectedValue: peer ?? '',
            segments: [
              SegmentItem(
                value: '',
                label: '全群',
                icon: peer == null ? AppIcons.check : null,
              ),
              for (final p in people)
                if (p['active'] == true || p['id'] == peer)
                  SegmentItem(
                    value: p['id'] as String,
                    label: '${p['name']}',
                    icon: p['id'] == peer ? AppIcons.check : null,
                  ),
            ],
            onValueChanged: (v) => setState(() {
              draft.recipient = v.isEmpty ? null : v;
              restore();
            }),
          ),
          if (peer != null) const SizedBox(height: AppSpacing.sm),
          Row(
            children: [
              if (peer != null) ...[
                Icon(
                  AppIcons.security,
                  size: AppIconSize.sm,
                  color: ink.primaryText,
                ),
                const SizedBox(width: AppSpacing.xs),
              ],
              Expanded(
                child: Text(
                  summary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: peer == null ? ink.textSecondary : ink.primaryText,
                  ),
                ),
              ),
              if (peer == null)
                AppButton(
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.text,
                  label: _replyModes[mode]!,
                  icon: AppIcons.chevronDown,
                  onPressed: chooseReply,
                ),
            ],
          ),
          if (peer != null) const SizedBox(height: AppSpacing.sm),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: input,
            builder: (_, v, child) => AppChatComposerField(
              controller: input,
              focusNode: focus,
              hintText: peer == null ? '写群消息' : '只发给${name(peer)}',
              hasInput: v.text.trim().isNotEmpty,
              enabled: !busy,
              maxLines: 3,
              sendKey: const ValueKey('group.send'),
              onSend: () => send(),
              tooltipAttach: topic.workId == null ? '关联事项后可共享材料' : '选择共享材料',
              onAttach: topic.workId == null ? null : files,
              header: draft.files.isEmpty
                  ? null
                  : AppButton(
                      label: '已选 ${draft.files.length} 份材料',
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.text,
                      onPressed: files,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final page = data;
    return PrimaryPageScaffold(
      title: api._ok ? topic.name : '群聊',
      showBack: widget.onBack != null || Navigator.canPop(context),
      onBack: widget.onBack,
      contentPadding: PageInset.pageMargin,
      body: page == null
          ? Center(
              child: failed
                  ? AppButton(
                      variant: AppButtonVariant.text,
                      label: '暂时无法读取，点击重试',
                      onPressed: () => load(),
                    )
                  : const CircularProgressIndicator(),
            )
          : body(page),
    );
  }
}
