import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/work/work_types.dart' show WorkKey;
import '../../../data/db/databases.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../application/lead_dialogue_service.dart';
import '../domain/lead_dialogue_models.dart';
import '../domain/lead_models.dart';
import 'lead_avatar.dart';

/// Opens the stable long-term direct dialogue with one lead.
class LeadDialoguePage extends StatefulWidget {
  const LeadDialoguePage({
    super.key,
    required this.lead,
    required this.account,
    required this.persona,
    this.workKey,
    this.openService,
  });

  final Lead lead;
  final String account;
  final String persona;
  final WorkKey? workKey;
  final Future<LeadDialogueService?> Function()? openService;

  @override
  State<LeadDialoguePage> createState() => _LeadDialoguePageState();
}

class _LeadDialoguePageState extends State<LeadDialoguePage> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  LeadDialogueService? _service;
  List<DialogueMessage> _messages = const <DialogueMessage>[];
  bool _loading = true;
  bool _sending = false;
  String? _error;
  String? _pendingClientMessageId;
  String? _pendingBody;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final LeadDialogueService? service = widget.openService != null
          ? await widget.openService!()
          : _defaultService();
      List<DialogueMessage> messages = const <DialogueMessage>[];
      if (service != null) {
        final thread = await service.readDirectThread(widget.lead.id);
        messages = thread?.messages ?? const <DialogueMessage>[];
      }
      if (!mounted) return;
      setState(() {
        _service = service;
        _messages = messages;
        _loading = false;
        _error = service == null ? '负责人对话暂时不可用，请稍后重试' : null;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '暂时没读到和这位负责人的往来，请重试';
      });
    }
  }

  LeadDialogueService? _defaultService() {
    final PartnerDatabase? db = _resolveDatabase();
    if (db == null) return null;
    return LeadDialogueService(
      db,
      LeadScope(account: widget.account, persona: widget.persona),
    );
  }

  Future<void> _send() async {
    final LeadDialogueService? service = _service;
    final String text = _input.text.trim();
    if (service == null || _sending) return;
    if (text.isEmpty && _pendingClientMessageId == null) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    final String body = _pendingBody ?? text;
    final String clientId = _pendingClientMessageId ??
        'ui-lead-msg-${DateTime.now().microsecondsSinceEpoch}';
    try {
      final DialoguePostResult result = await service.postMessage(
        leadId: widget.lead.id,
        clientMessageId: clientId,
        origin: 'user',
        bodyRef: body,
        workRef: widget.workKey?.workId,
      );
      if (!mounted) return;
      if (result.conflict) {
        setState(() {
          _sending = false;
          _pendingClientMessageId = null;
          _pendingBody = null;
          _error = '这条消息和刚才发送的内容对不上，请改后再发';
        });
        return;
      }
      _pendingClientMessageId = null;
      _pendingBody = null;
      _input.clear();
      final thread = await service.readDirectThread(widget.lead.id);
      if (!mounted) return;
      setState(() {
        _messages = thread?.messages ?? _messages;
        _sending = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _pendingClientMessageId = clientId;
        _pendingBody = body;
        _sending = false;
        _error = '消息还没确认送到，请点重试，不会重复发送';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: widget.lead.name,
            centerTitleWhenPossible: true,
            leading: AppTopBarButton.back(context),
            menuItems: const [],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.sm,
              AppSpacing.pageMargin,
              AppSpacing.md,
            ),
            child: Row(
              children: <Widget>[
                LeadAvatar(
                  paletteKey: widget.lead.avatarKey,
                  size: LeadAvatar.signatureSize,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    '和${widget.lead.name}的长期往来 · 只在这里显示你们的对话',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: tokens.textSecondary),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: Text('正在读取往来'))
                : ListView.builder(
                    key: const ValueKey('lead.dialogue.list'),
                    controller: _scroll,
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.pageMargin,
                    ),
                    itemCount: _messages.length,
                    itemBuilder: (context, index) {
                      final DialogueMessage message = _messages[index];
                      final bool mine = message.origin == 'user';
                      return Padding(
                        padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                        child: Column(
                          crossAxisAlignment: mine
                              ? CrossAxisAlignment.end
                              : CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              mine ? '你' : widget.lead.name,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: tokens.textSecondary),
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            Text(
                              message.bodyRef,
                              style: PartnerTypography.chatBody(tokens),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.sm,
                AppSpacing.pageMargin,
                AppSpacing.md,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (_error != null) ...<Widget>[
                    Text(
                      _error!,
                      key: const ValueKey('lead.dialogue.error'),
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: context.colorScheme.error),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                  ],
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: AppInput(
                          key: const ValueKey('lead.dialogue.input'),
                          controller: _input,
                          hint: '发给${widget.lead.name}…',
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AppButton(
                        key: const ValueKey('lead.dialogue.send'),
                        label: _pendingClientMessageId != null ? '重试' : '发送',
                        loading: _sending,
                        onPressed: _send,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  static PartnerDatabase? _resolveDatabase() {
    try {
      return AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
    } on Object {
      return null;
    }
  }
}
