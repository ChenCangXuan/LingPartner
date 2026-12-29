import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/partner/present_result.dart';
import '../../data/db/db_names.dart' show PartnerPaths;
import '../../remote/partner_link/partner_chat_attachment.dart';
import '../../remote/partner_link/partner_desktop_chat.dart';
import '../../remote/partner_link/partner_desktop_chat_protocol.dart'
    show
        PartnerCollectionOriginalProtocol,
        PartnerDesktopDraft,
        PartnerDesktopChatProtocol,
        PartnerDesktopNoteOriginal,
        PartnerDesktopNoteOriginalManifest,
        PartnerDesktopNoteOriginalsProtocol;
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_todo_settings.dart';
import 'partner_read_aloud_auto.dart';
import '../../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment, ChatAttachmentKind;
import '../../widgets/common/partner_model_manager.dart' show ModelCommand;
import '../../widgets/common/quote_aware_text_editing_controller.dart';
import '../../writechain/confirm_card.dart' show ConfirmCardSummary;
import '../partner_write_flow.dart' show ConfirmCardPhase, ConfirmCardState;
import 'partner_chat_view_models.dart';
import 'partner_check_attempts.dart';
import 'partner_collection_state.dart';
import 'partner_context_anchor.dart';
import 'partner_delivery_message.dart';
import 'partner_desktop_entry.dart';
import 'partner_todo_edit.dart' show PartnerTodoEdit;

part 'partner_desktop_actions.dart';
part 'partner_desktop_cache.dart';
part 'partner_desktop_collection.dart';
part 'partner_desktop_edit.dart';
part 'partner_desktop_timer.dart';
part 'partner_desktop_originals.dart';
part 'partner_desktop_read_access.dart';
part 'partner_desktop_read_pool.dart';
part 'partner_desktop_messages.dart';
part 'partner_desktop_drafts.dart';

/// 生产入口只由移动端装配。老配对、无查看权限、未装配都不能打开电脑对话。
Future<PartnerDesktopChat?> Function() resolveDesktopChat = () async => null;
Future<void> Function(BuildContext)? openDesktopPairing;

enum DesktopOpenResult { opened, needsPairing, unavailable, cancelled }

typedef DesktopDraftOwner = ({Object account, String persona, String session});
typedef _Attempt = ({String id, String text, int version, String manifest});

bool _offline(Object error) =>
    error is TimeoutException ||
    error is SocketException ||
    error is PartnerLinkRefusal && error.code == PartnerLinkCode.unavailable;

bool _revoked(Object error) =>
    error is PartnerLinkRefusal &&
    const {
      PartnerLinkCode.scopeNotGranted,
      PartnerLinkCode.notLinked,
      PartnerLinkCode.staleSession,
      PartnerLinkCode.revoked,
      PartnerLinkCode.crossAccount,
      PartnerLinkCode.originMismatch,
      PartnerLinkCode.identityUnverified,
      PartnerLinkCode.peerMismatch,
      PartnerLinkCode.expired,
    }.contains(error.code);

/// 只投影电脑确认的内容。读到的 cursor 指向更早的记录，轮询总从最新一页读。
class DesktopConversation {
  DesktopConversation._(
    this.persona,
    PartnerDesktopChat chat,
    this._draft,
    _Page? page, {
    this.cache,
    PartnerDesktopPreview? snapshot,
    required this.personal,
    required this.quick,
    required this.fresh,
    required this._fullDraft,
    required this.focus,
    required this._current,
    required this._changed,
    required this._visible,
  }) : _pair = chat.pairingKey,
       sessionId = chat.sessionId,
       _pairedModels = chat.models,
       _canEditTodo = personal && chat.todoSettings != null,
       _hasOriginals = personal && chat.canReadNoteOriginals,
       _hasCollectionOriginals = personal && chat.canReadCollectionOriginal,
       _writable = chat.canSend {
    if (page == null) {
      _disconnected = true;
      if (snapshot != null) {
        _items = [
          for (final item in snapshot.items)
            _DesktopMessage(
              item.id,
              text: item.text,
              fromPartner: item.fromPartner,
              createdAt: DateTime.fromMillisecondsSinceEpoch(item.atMs),
            ),
        ];
        _cached = true;
      }
    } else {
      _apply(page, older: false);
    }
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        _foreground = state == AppLifecycleState.resumed;
        if (!_foreground) {
          _invalidateViewers();
          _draft.flush();
        }
        _updatePolling();
      },
    );
    field.addListener(_onPreviewEdit);
    _schedule();
    scheduleMicrotask(_syncPreview);
  }

  DesktopTodoPreviewState? _preview;
  (String, String, String, int)? _editingTodo;
  bool _canEditTodo;
  final String persona;
  final String sessionId;
  final String _pair;
  final bool personal;
  final bool _hasOriginals;
  final bool _hasCollectionOriginals;
  bool get draftSaveFailed => _draft.saveFailed;
  Future<bool> saveDraft() => _draft.save();
  bool _matches(PartnerDesktopChat chat) =>
      chat.sessionId == sessionId && chat.pairingKey == _pair;
  final _DesktopDraft _draft;
  final bool Function() _current;
  final VoidCallback _changed;
  late final AppLifecycleListener _lifecycle;
  bool _visible;
  bool _foreground = true;
  final _viewers = <ValueNotifier<bool>>{};
  Timer? _timer;
  Completer<void>? _reading;
  int _request = 0;

  QuoteAwareTextEditingController get field => _draft.field;
  final FocusNode focus;
  final bool quick;
  final bool fresh;
  final _DraftFile? _fullDraft;
  int? _initialTail;
  List<_DesktopMessage> _items = const [];
  List<PartnerMessage> get messages => _displayMessages;
  int _version = -1;
  int? _cursor;
  bool _writable;
  bool _pending = false;
  String? _error;
  bool _disconnected = false;
  bool _cached = false;
  final PartnerDesktopCache? cache;
  bool get showingSnapshot => _cached;
  bool _denied = false;
  bool _sending = false;
  bool _deciding = false;
  final _checking = <String>{};
  bool _awaitingRefresh = false;
  bool get writable => !_denied && _writable;
  bool get canSend =>
      writable &&
      !_deciding &&
      !_sending &&
      !_awaitingRefresh &&
      !_disconnected;
  bool get pending => !_denied && !_disconnected && _pending;
  bool get canLoadOlder => !fresh && _cursor != null && !_denied;
  bool get needsPairing => _denied || !_writable;
  bool get disconnected => _disconnected;

  // 只使用打开这段对话时绑定的配对。重新解析用于核对，不能把旧面板的选择转交给新电脑。
  ModelCommand? _pairedModels;
  ModelCommand? get models =>
      writable && _pairedModels != null && _current() ? _runModels : null;

  late final ModelCommand _runModels = _executeModelCommand;
  Future<Map<String, Object?>> _executeModelCommand(
    Map<String, Object?> params,
  ) async {
    ModelCommand verify(PartnerDesktopChat? live) {
      final command = _pairedModels;
      if (!_current() || _denied || live == null || !_matches(live)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.staleSession,
          '配对或伙伴已切换，请返回电脑对话。',
        );
      }
      if (!writable ||
          !live.canSend ||
          command == null ||
          live.models == null) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.scopeNotGranted,
          '当前配对未授权在电脑对话中选择模型。',
        );
      }
      return command;
    }

    final request = Map<String, Object?>.unmodifiable(params);
    final command = verify(await resolveDesktopChat());
    final result = await command(request);
    verify(await resolveDesktopChat());
    return result;
  }

  /// 检查在另一页，主聊暂停轮询时仍须在提交和展示前分别复核配对。
  Future<Map<String, Object?>> check(
    Map<String, Object?> request, {
    required bool Function() active,
    String? expectedLead,
    String? expectedPath,
  }) async {
    Future<PartnerDesktopChat> resolve() async {
      final chat = await resolveDesktopChat();
      if (!_current() ||
          !active() ||
          _denied ||
          chat == null ||
          !_matches(chat)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.staleSession,
          '配对或伙伴已切换，请返回电脑对话。',
        );
      }
      if (!chat.canCheck) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.scopeNotGranted,
          '请重新配对并允许“负责人只读检查”。',
        );
      }
      return chat;
    }

    // 先固定原稿，再等待授权与本机存储。调用方不能指定伙伴或重试编号。
    final draft = Map<String, Object?>.unmodifiable(request);
    if (draft.containsKey('operationId') || draft.containsKey('personaId')) {
      partnerLinkInvalid();
    }
    final chat = await resolve();
    if (draft['action'] != 'start' && draft['action'] != 'follow') {
      final result = await chat.check(persona, draft);
      await resolve();
      return result;
    }

    final reply = await PartnerCheckAttempts.submit(
      sessionId: sessionId,
      persona: persona,
      request: draft,
      send: (params) async {
        final live = await resolve();
        final result = await live.check(persona, params);
        await resolve();
        if (!result.containsKey('error') &&
            (expectedLead != result['leadName'] ||
                expectedPath != result['path'])) {
          throw const FormatException();
        }
        return result;
      },
    );
    // 清理已确认记录期间，用户也可能已经离开了这次检查。
    await resolve();
    return reply;
  }

  bool get hasAttachments => _draft.files.isNotEmpty;
  List<ChatStagedAttachment> get staged => [
    for (final (index, file) in _draft.files.indexed)
      ChatStagedAttachment(
        id: 'desktop-$index-${identityHashCode(file)}',
        kind: file.isImage ? ChatAttachmentKind.image : ChatAttachmentKind.file,
        name: file.name,
        mime: file.mime,
        bytes: file.bytes,
        sizeBytes: file.bytes.length,
      ),
  ];

  /// 选择器返回时冻结原件。之后重试和切回电脑都使用同一份字节，不重读外部路径。
  String? setStaged(List<ChatStagedAttachment> next) {
    if (!_current() || !writable || _draft.disposed) return null;
    if (next.any((file) => !file.hasInMemoryBytes)) return '无法读取附件原件，请重新选择';
    if (next.length > PartnerChatAttachment.maxCount ||
        next.fold<int>(0, (size, file) => size + file.bytes.length) >
            PartnerChatAttachment.maxBatchBytes) {
      return PartnerChatAttachment.limits;
    }
    final files = <PartnerChatAttachment>[];
    try {
      for (final file in next) {
        // 添加表格或移除其他附件时，保留已冻结的原图，不重复拷贝和计算摘要。
        final kept = _draft.files
            .where(
              (f) =>
                  identical(file.bytes, f.bytes) &&
                  file.name == f.name &&
                  file.mime == f.mime,
            )
            .firstOrNull;
        files.add(
          kept ?? PartnerChatAttachment.pick(file.name, file.mime, file.bytes),
        );
      }
      if (files.isNotEmpty) PartnerChatAttachment.checkBatch(files);
    } on PartnerLinkRefusal catch (error) {
      return error.message;
    }
    _draft.files = List.unmodifiable(files);
    _draft.edited();
    _draft._changed();
    return null;
  }

  String get _manifest => _draft.manifest;
  String get _outgoing => _draft.outgoing;

  bool get canSendAsNew {
    final previous = _draft.unconfirmed;
    return canSend &&
        previous != null &&
        previous.version != _version &&
        previous.text == _outgoing &&
        previous.manifest == _manifest;
  }

  String get status {
    if (_denied) return '电脑对话授权已变更';
    if (_draft.saveFailed) return '手机未能保存草稿，请留在本页，检查存储后重试';
    if (!_sending &&
        _draft.awaitingAck &&
        hasAttachments &&
        _draft.timeoutId == _draft.unconfirmed?.id) {
      return '附件传输超时，未确认送达。草稿已保留';
    }
    if (_cached) return '上次内容 · 连接后更新';
    if (_disconnected && personal) {
      if (_draft.awaitingAck) return '未确认送达，请重连后核对';
      return _draft.outgoing.isEmpty ? '电脑未连接，可先写草稿' : '电脑未连接，草稿未送达';
    }
    if (_disconnected) return '电脑连接中断，草稿已保留';
    if (_deciding) return '正在核对电脑上的草稿';
    if (_sending) {
      return _draft.unconfirmed?.manifest.isNotEmpty == true || hasAttachments
          ? '附件传输中'
          : '正在发送到电脑';
    }
    if (!_writable) return '仅可查看，发送需重新配对';
    if (_draft.awaitingAck) {
      if (hasAttachments &&
          PartnerChatAttachment.checkBatch(_draft.files) >
              PartnerChatAttachment.maxBytes) {
        return '附件未确认送达，请检查连接和电脑版本后重试';
      }
      return hasAttachments ? '附件未确认送达，点发送重试' : '未确认送达，原文可重试';
    }
    if (_error == PartnerChatAttachment.pictureRejected) {
      return '图片读取受限，请核对图片支持或移除图片再发';
    }
    if (_error != null && _error!.isNotEmpty) return '电脑回复失败，请检查电脑';
    if (_pending && !personal) return '电脑伙伴正在回复';
    return '';
  }

  bool get _poll => _visible && _foreground && !_denied && _current();

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!visible) _draft.flush();
    _updatePolling();
  }

  void _updatePolling() {
    _timer?.cancel();
    if (!_poll) _preview?._cancel();
    if (_poll) {
      unawaited(refresh());
    } else if (_verifyWhileReading) {
      _schedule();
    }
  }

  void _schedule() {
    _timer?.cancel();
    if (!_mayRead || _deciding || _sending || _reading != null) return;
    _timer = Timer(
      Duration(
        seconds: _disconnected
            ? 5
            : _pending || _preview?.remainingSeconds == 0
            ? 1
            : 3,
      ),
      () => unawaited(refresh()),
    );
  }

  void _stop() {
    _invalidateViewers();
    _forgetPreview();
    field.removeListener(_onPreviewEdit);
    _request++;
    _timer?.cancel();
    _draft.flush();
    _lifecycle.dispose();
    focus.unfocus();
  }

  bool _valid(int ticket) => ticket == _request && _current();

  bool _authorized(PartnerDesktopChat? chat) {
    if (chat == null || !_matches(chat) || (_writable && !chat.canSend)) {
      _denied = true;
      _invalidateViewers();
      _forgetPreview();
      _draft.invalidate();
      _items = const [];
      _cached = false;
      unawaited(cache?.clear().catchError((Object _) {}));
      _disconnected = false;
      focus.unfocus();
      return false;
    }
    _writable = chat.canSend;
    if (chat.models == null) _pairedModels = null;
    _canEditTodo = personal && chat.todoSettings != null;
    if (!_writable) focus.unfocus();
    return true;
  }

  void _failed(Object error) {
    _invalidateViewers();
    if (_revoked(error)) {
      _authorized(null);
    } else {
      _disconnected = true;
    }
  }

  Future<void> refresh({bool older = false}) async {
    // 菜单关闭时页面恢复可见，可能刚触发一次轮询。保留用户主动翻页的请求。
    final previous = _reading;
    if (older && previous != null) await previous.future;
    if (!_mayRead ||
        _reading != null ||
        _deciding ||
        _sending ||
        (older && !canLoadOlder)) {
      return;
    }
    final ticket = ++_request;
    final done = Completer<void>();
    _reading = done;
    _timer?.cancel();
    final before = (
      _items,
      pending,
      _error,
      _disconnected,
      writable,
      _pairedModels != null,
      _awaitingRefresh,
      _denied,
    );
    try {
      final chat = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(chat)) return;
      final page = _Page.parse(
        older && _cursor != null
            ? await PartnerDesktopReads.before(chat!, persona, _cursor!)
            : await PartnerDesktopReads.newest(chat!, persona),
      );
      if (!_valid(ticket)) return;
      // 掉线丢回执的旧卡可能已不在最新一页。按原消息单独回读，绝不补发决定。
      _DesktopMessage? checked;
      if (!older && _checking.isNotEmpty) {
        final id = _checking.first;
        if (!page.items.any((m) => m.id == id)) {
          final cursor = PartnerDesktopDraft.sequence(id)! + 1;
          final history = _Page.parse(await chat.read(persona, cursor: cursor));
          if (!_valid(ticket)) return;
          if (history.items.isEmpty || history.items.last.id != id) {
            throw const FormatException();
          }
          checked = history.items.last;
        }
      }
      // 读消息期间可能换电脑或撤销授权，展示前再核对同一配对。
      final live = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(live)) return;
      final save = !older && (_cached || _version != page.version);
      _apply(page, older: older);
      if (save && cache != null) {
        await cache!
            .save(PartnerDesktopPreview._fromPage(page))
            .catchError((Object _) {});
        if (!_valid(ticket)) return;
      }
      if (checked != null) _replace(checked);
      if (!older && _poll) {
        for (final item in [...page.items, ?checked]) {
          if (item.draft?.status != 'confirming') _checking.remove(item.id);
        }
        _checking.retainAll(_items.map((m) => m.id));
        unawaited(_syncPreview());
      }
    } on Object catch (error) {
      if (_valid(ticket)) _failed(error);
    } finally {
      if (_valid(ticket)) {
        _reading = null;
        if (before !=
            (
              _items,
              pending,
              _error,
              _disconnected,
              writable,
              _pairedModels != null,
              _awaitingRefresh,
              _denied,
            )) {
          _changed();
        }
        _schedule();
      }
      done.complete();
    }
  }

  void _replace(_DesktopMessage next) {
    _items = [for (final item in _items) item.id == next.id ? next : item];
  }

  /// 轮询可替换消息实例。只认原消息和该项回执，读取前后都核对配对及伙伴。
  Future<PresentDetail?> readResult(
    PartnerMessage message,
    PresentResult result,
  ) async {
    if (result.source != PresentSource.pairedDesktop ||
        (message is! _DesktopMessage && message is! PartnerDeliveryMessage)) {
      partnerLinkInvalid();
    }
    Future<({PartnerDesktopChat chat, String messageId})> resolve() async {
      final chat = await resolveDesktopChat();
      final messageId = _resultTarget(message, result)?.id;
      if (!_current() ||
          _denied ||
          chat == null ||
          !_matches(chat) ||
          !chat.canOpenResult(result.kind) ||
          messageId == null ||
          !_items.any(
            (m) =>
                m.id == messageId &&
                m.results.any((r) => r.identity == result.identity),
          )) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.staleSession,
          '配对或伙伴已切换，请返回电脑对话。',
        );
      }
      return (chat: chat, messageId: messageId);
    }

    final resolved = await resolve();
    final detail = await resolved.chat.readResult(
      persona,
      resolved.messageId,
      result,
    );
    await resolve();
    return detail;
  }

  /// 点击绑定到屏幕上那一条消息。换配对、换伙伴、离开对话或旧卡回调都不能提交。
  Future<void> decide(
    PartnerMessage message,
    String planId, {
    required bool confirm,
    void Function(int, Future<String> Function())? onBatch,
  }) => _decide(message, planId, confirm: confirm, onBatch: onBatch);

  /// fresh 只在用户看过新版对话、确认要另发一条之后使用。普通重试始终复用同一组参数。
  Future<void> send({bool fresh = false}) async {
    if (!_poll || !canSend || (fresh && !canSendAsNew)) return;
    final text = _outgoing;
    if (text.isEmpty) return;
    final revision = _draft.revision;
    final previous = _draft.unconfirmed;
    final files = _draft.files;
    final manifest = _manifest;
    final attempt =
        !fresh &&
            previous != null &&
            previous.text == text &&
            previous.manifest == manifest
        ? previous
        : (
            id: const Uuid().v4(),
            version: _version,
            text: text,
            manifest: manifest,
          );
    final ticket = ++_request;
    _timer?.cancel();
    final reading = _reading;
    _reading = null;
    _sending = true;
    _changed();
    try {
      if (reading != null) await reading.future;
      if (!_valid(ticket) || !_poll) return;
      final chat = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(chat) || !_writable || !_poll) return;
      if (_draft.revision != revision) return;
      _draft.unconfirmed = attempt;
      _draft.timeoutId = null;
      if (_draft.disk != null) {
        // 请求号先随冻结原稿保存。失败、切页或编辑期间不启动发送。
        final saved = await _draft.save();
        if (!saved ||
            !_valid(ticket) ||
            !_poll ||
            _draft.revision != revision) {
          if (_draft.unconfirmed == attempt) {
            _draft.unconfirmed = previous;
            if (saved && !_draft.disposed) unawaited(_draft.save());
          }
          return;
        }
        final live = await resolveDesktopChat();
        if (!_valid(ticket) ||
            !_authorized(live) ||
            !_writable ||
            !_poll ||
            _draft.revision != revision) {
          return;
        }
      }
      final eligible =
          personal &&
          files.isEmpty &&
          !field.hasQuotes &&
          chat!.todoSettings != null;
      final ack = eligible
          ? await chat.sendTodoEligible(
              persona,
              text: attempt.text,
              version: attempt.version,
              operationId: attempt.id,
              quick: quick,
            )
          : files.isEmpty
          ? await chat!.send(
              persona,
              text: attempt.text,
              version: attempt.version,
              operationId: attempt.id,
            )
          : await chat!.sendAttachments(
              persona,
              text: attempt.text,
              version: attempt.version,
              operationId: attempt.id,
              files: files,
            );
      if (ack['accepted'] != true || ack['operationId'] != attempt.id) {
        throw const FormatException();
      }
      final live = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(live) || !_writable) return;
      _draft.acceptedTodo =
          eligible && PartnerDesktopDraft.sequence(ack['messageId']) != null
          ? ack['messageId'] as String
          : null;
      _draft.todoPaused = null;
      _draft.todoQuick = quick;
      // 迟到的回执只对当初的那份草稿有效，即使已经切回手机也不碰手机输入框。
      if (!_draft.disposed && _draft.unconfirmed == attempt) {
        _draft.unconfirmed = null;
        if (_draft.revision == revision && _outgoing == text) {
          _draft.files = const [];
          field.clear();
        }
        if (_draft.disk != null) await _draft.save();
      }
    } on Object catch (error) {
      // 未确认时不追加本地气泡、不重新发起，先读电脑上的最新版本。
      if (_valid(ticket)) {
        if (error is TimeoutException &&
            files.isNotEmpty &&
            !_draft.disposed &&
            _draft.unconfirmed == attempt &&
            _draft.awaitingAck) {
          _draft.timeoutId = attempt.id;
          if (_draft.disk != null) unawaited(_draft.save());
        }
        _failed(error);
      }
    } finally {
      if (_valid(ticket)) {
        _sending = false;
        _awaitingRefresh = true;
        _changed();
        if (_poll) unawaited(refresh());
      }
    }
  }
}
