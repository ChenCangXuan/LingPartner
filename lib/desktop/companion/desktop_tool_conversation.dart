import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_typography.dart';
import '../../ui/partner/partner_message_list.dart'
    show PartnerScrollKernel, PartnerScrollToBottomButton;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_send_button.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../executors/work_tool_port.dart';

part 'desktop_tool_conversation_reading.dart';
part 'desktop_tool_conversation_request.dart';

/// 嵌在 WorkThreadPane 里的已打开会话。打开、首发和关闭都由宿主负责。
class DesktopToolConversation extends StatelessWidget {
  const DesktopToolConversation({
    super.key,
    required this.port,
    required this.name,
    this.beforeSubmit,
    this.readOnlyReason,
    this.initialDraft = '',
    this.onDraft,
  });

  final String initialDraft;
  final ValueChanged<String>? onDraft;
  final Future<void> Function()? beforeSubmit;
  final String? readOnlyReason;
  final WorkToolPort port;
  final String name;

  @override
  Widget build(BuildContext context) => _Session(
    // 标签切换由 WorkThreadPane 保活。新连接隔离旧草稿、请求和迟到回执。
    key: ObjectKey(port),
    port: port,
    beforeSubmit: beforeSubmit,
    initialDraft: initialDraft,
    onDraft: onDraft,
    readOnlyReason: readOnlyReason,
    name: name.trim().isEmpty ? '执行工具' : name.trim(),
  );
}

String _message(Object error, String fallback) =>
    error is WorkToolFailure && error.message.trim().isNotEmpty
    ? error.message
    : fallback;

class _Session extends StatefulWidget {
  const _Session({
    super.key,
    required this.port,
    required this.name,
    this.beforeSubmit,
    this.readOnlyReason,
    required this.initialDraft,
    required this.onDraft,
  });
  final String initialDraft;
  final ValueChanged<String>? onDraft;
  final Future<void> Function()? beforeSubmit;
  final String? readOnlyReason;
  final WorkToolPort port;
  final String name;

  @override
  State<_Session> createState() => _SessionState();
}

class _SessionState extends State<_Session> {
  WorkToolPort get _port => widget.port;
  late final _draft = TextEditingController(text: widget.initialDraft)
    ..addListener(_draftChanged);

  void _draftChanged() => widget.onDraft?.call(_draft.text);
  final _focus = FocusNode();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _away = ValueNotifier(false);
  late final _reading = PartnerScrollKernel(
    _scroll,
    readHistoryLayout: () => _revision,
    onAwayChanged: (value) => _away.value = value,
  );
  late final StreamSubscription<void> _subscription;
  var _revision = 0;
  var _asks = <String, WorkToolAsk>{};
  bool _ambiguous = false;
  String? _streamError, _sendError, _stopError;
  bool _sending = false;
  Object? _interrupt;
  bool _stopRequested = false;
  ({String text, String id})? _attempt;

  bool get _connected => _streamError == null && _port.connected;
  bool get _canSend =>
      _connected &&
      widget.readOnlyReason == null &&
      !_sending &&
      _interrupt == null &&
      _port.requests.isEmpty;
  bool get _canStop =>
      _connected && _port.running && _port.canInterrupt && _interrupt == null;

  @override
  void initState() {
    super.initState();
    _snapshot();
    _reading.attach();
    _reading.scrollToBottom();
    _subscription = _port.changes.listen(
      (_) => _refresh(),
      onError: (Object error) => _lost(_message(error, '会话更新中断，请重新连接工具。')),
      onDone: () => _lost('会话已断开，请重新连接工具。'),
    );
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    _reading.detach();
    _scroll.dispose();
    _away.dispose();
    _draft.removeListener(_draftChanged);
    _draft.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _lost(String message) {
    if (mounted) setState(() => _streamError = message);
  }

  void _snapshot() {
    _revision++;
    final next = <String, WorkToolAsk>{};
    final seen = <String>{};
    _ambiguous = false;
    for (final ask in _port.requests) {
      if (ask.id.trim().isEmpty || !seen.add(ask.id)) {
        next.remove(ask.id);
        _ambiguous = true;
        continue;
      }
      final old = _asks[ask.id];
      next[ask.id] = old != null && _sameRequest(ask, old)
          ? old
          : _copyRequest(ask);
    }
    _decisions[_port]?.retainAll(seen);
    _asks = next;
    if (!_port.running) {
      _interrupt = null;
      _stopRequested = false;
      _stopError = null;
    }
  }

  void _refresh() {
    if (!mounted) return;
    setState(() {
      _streamError = null;
      _snapshot();
    });
    _reading.scrollToBottomIfPinned();
  }

  bool _current(WorkToolAsk ask) {
    if (!mounted || !_connected || !identical(_asks[ask.id], ask)) return false;
    final live = _port.requests.where((q) => q.id == ask.id);
    return live.length == 1 && _sameRequest(live.single, ask);
  }

  Future<void> _send() async {
    final value = _draft.value;
    final text = value.text.trim();
    if (!_canSend || text.isEmpty || !value.composing.isCollapsed) return;
    // 同一草稿的人工重试沿用操作标识，新的追问单独编号。
    final previous = _attempt;
    final id = previous != null && previous.text == text
        ? previous.id
        : const Uuid().v4();
    setState(() {
      _attempt = (text: text, id: id);
      _sendError = null;
      _sending = true;
    });
    try {
      final check = widget.beforeSubmit;
      if (check != null) {
        await check();
        if (!mounted) return;
        if (!_connected ||
            widget.readOnlyReason != null ||
            _port.requests.isNotEmpty ||
            _interrupt != null) {
          throw const WorkToolFailure('会话状态已变化，消息未发出，草稿已保留。');
        }
      }
      await _port.send(text, operationId: id);
      if (!mounted) return;
      _attempt = null;
      if (_draft.text == value.text) _draft.clear();
      // 历史与执行状态只读端口，不插入本地回声。
      _reading.scrollToBottomIfPinned();
    } catch (error) {
      if (mounted) _sendError = _message(error, '尚未确认送达，草稿已保留。');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _stop() async {
    if (!_canStop) return;
    final ticket = Object();
    setState(() {
      _interrupt = ticket;
      _stopError = null;
    });
    try {
      await _port.interrupt();
      if (!mounted || _interrupt != ticket) return;
      setState(() => _stopRequested = true);
    } catch (error) {
      if (!mounted || _interrupt != ticket) return;
      setState(() {
        _interrupt = null;
        _stopError = _message(error, '未能确认中断，请查看工具当前状态。');
      });
    }
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final keys = HardwareKeyboard.instance;
    if (!_focus.hasFocus ||
        !_draft.value.composing.isCollapsed ||
        keys.isShiftPressed ||
        keys.isMetaPressed ||
        keys.isAltPressed ||
        (key != LogicalKeyboardKey.enter &&
            key != LogicalKeyboardKey.numpadEnter)) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) _send();
    return KeyEventResult.handled;
  }

  String get _status {
    if (!_connected) return '连接已断开，只能查看记录和编辑草稿';
    if (_interrupt != null) {
      return _stopRequested ? '已请求中断，等待工具确认' : '正在请求中断';
    }
    if (widget.readOnlyReason case final reason?) {
      if (!_port.running) return reason;
      return _port.canInterrupt
          ? '交办已变化，原会话还在执行。可先停止本次执行。'
          : '原会话还在执行，请到工具中核对进度。';
    }
    if (_ambiguous) return '有请求无法区分，请到工具中处理';
    if (_asks.isNotEmpty) return '请在上方处理请求，工具确认前消息会保留为草稿';
    if (_sending) return '正在发送给${widget.name}';
    if (_port.running) {
      return _port.canInterrupt ? '正在执行' : '正在执行，工具暂不支持中断';
    }
    return '';
  }

  Widget _feedback(String message, {VoidCallback? retry}) => Row(
    children: [
      Expanded(
        child: Text(
          message,
          style: context.textTheme.bodySmall?.copyWith(
            color: context.tokenColors.statusError,
          ),
        ),
      ),
      if (retry != null)
        AppButton(
          label: '重试',
          size: AppButtonSize.small,
          variant: AppButtonVariant.neutralText,
          onPressed: retry,
        ),
    ],
  );

  Widget _composer(bool short) {
    final colors = context.tokenColors;
    return ValueListenableBuilder(
      valueListenable: _draft,
      builder: (context, value, _) {
        final writable =
            _canSend &&
            value.text.trim().isNotEmpty &&
            value.composing.isCollapsed;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_streamError case final message?) _feedback(message),
            if (_sendError case final message?)
              _feedback(
                message,
                retry: writable && _attempt?.text == value.text.trim()
                    ? _send
                    : null,
              ),
            if (_stopError case final message?) _feedback(message),
            if (_status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                child: Row(
                  children: [
                    Icon(
                      !_connected
                          ? AppIcons.warning
                          : _asks.isNotEmpty
                          ? AppIcons.help
                          : _port.running
                          ? AppIcons.clock
                          : AppIcons.terminal,
                      size: AppIconSize.sm,
                      color: !_connected
                          ? colors.statusWarning
                          : colors.textSecondary,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          _status,
                          style: context.textTheme.bodySmall?.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                      ),
                    ),
                    if (_connected && _port.running && _port.canInterrupt)
                      AppButton(
                        icon: AppIcons.stop,
                        size: AppButtonSize.small,
                        variant: AppButtonVariant.neutralText,
                        label: _stopError == null ? '中断' : '重试中断',
                        onPressed: _canStop ? _stop : null,
                      ),
                  ],
                ),
              ),
            Container(
              padding: const EdgeInsets.only(
                left: AppSpacing.lg,
                right: AppSpacing.sm,
                top: AppSpacing.xs,
                bottom: AppSpacing.xs,
              ),
              decoration: BoxDecoration(
                color: colors.composerSurface,
                borderRadius: BorderRadius.circular(context.shape.input),
                border: Border.all(color: colors.dividerLine),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Focus(
                      canRequestFocus: false,
                      onKeyEvent: _key,
                      child: TextField(
                        key: const ValueKey('desktop.tool.input'),
                        contextMenuBuilder: AppTextSelectionMenu.editable,
                        controller: _draft,
                        focusNode: _focus,
                        minLines: 1,
                        maxLines: short ? 2 : 5,
                        textInputAction: TextInputAction.newline,
                        style: PartnerTypography.chatInput(colors),
                        decoration: InputDecoration(
                          hintText: widget.readOnlyReason == null
                              ? '给${widget.name}发消息或追问'
                              : '草稿仅保留在本机',
                          hintMaxLines: 1,
                          isDense: true,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: AppSpacing.md,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Tooltip(
                    message: writable ? '发送 · Enter' : 'Shift + Enter 换行',
                    child: AppSendButton(
                      key: const ValueKey('desktop.tool.send'),
                      hasInput: writable,
                      isProcessing: _sending,
                      onSend: _send,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => PartnerReadingPane(
    child: LayoutBuilder(
      builder: (context, box) {
        final short = box.maxHeight < 360;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: _history()),
            const SizedBox(height: AppSpacing.xs),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: box.maxHeight * .56),
              child: SingleChildScrollView(
                primary: false,
                padding: EdgeInsets.only(
                  bottom: short ? AppSpacing.sm : AppSpacing.lg,
                ),
                child: _composer(short),
              ),
            ),
          ],
        );
      },
    ),
  );
}
