/// 远控工作台输入栏协作者：按会话隔离的草稿、智能体预设清单与本地乐观回显。
library;

import 'dart:async';
import 'dart:convert' show base64Decode;
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../../app/runtime/app_runtime_container.dart';
import '../../../remote/host_link.dart' show HostLinkError, HostLinkErrorKind;
import '../../../remote/remote_storage_scope.dart';
import '../../../worker/assignment_request_claim.dart'
    show UnconfirmedSubmission;
import '../../../worker/bound_action_dispatcher.dart';
import '../../../worker/delivery_selector.dart' show DeliveryPlacement;
import '../../../widgets/common/quote_aware_text_editing_controller.dart'
    show
        kInlineQuoteEnd,
        kInlineQuoteStart,
        normalizeInlineQuote,
        serializeInlineQuotesForSend;
import 'remote_composer_cleanup.dart';
import '../composer/remote_composer_draft_store.dart';
import '../remote_composer_parts.dart';
import '../remote_message_stream.dart'
    show RemotePendingEcho, generateRemoteUserRequestId;
import '../remote_workbench_models.dart';
import 'remote_workbench_controller.dart' show kRemoteNewSessionDraftKey;
import 'remote_send_ledger.dart';

part 'remote_composer_draft_recovery.dart';
part 'remote_composer_send.dart';

/// 草稿态本地暂存文件的占位路径前缀（不指向电脑端任何真实文件）。
const String kDraftStagedPathPrefix = 'dshpartner-draft-staged/';

/// 草稿态暂存的一条本地文件（字节只在本次进程内有效）。
class _StagedDraftUpload {
  const _StagedDraftUpload({
    required this.placeholder,
    required this.name,
    required this.bytes,
    this.ownerId,
  });

  final String placeholder;
  final String name;
  final Uint8List bytes;

  /// 这项暂存件的归属标识：真正上传时交给电脑，之后撤销凭它认账。
  final String? ownerId;
}

/// 管理远控输入栏草稿、预设切换、乐观回显与重发流程。
class RemoteWorkbenchComposerCoordinator {
  RemoteWorkbenchComposerCoordinator({
    required this.gatewayProvider,
    required this.activeSessionIdProvider,
    required this.transcriptProvider,
    required this.drawerProvider,
    required this.readOnlyReasonProvider,
    required this.sessionRowLookup,
    required this.onSetSendReceipt,
    required this.onClearSendReceipt,
    required this.onChanged,
    this.currentSessionTitleProvider,
    this.replyVersions,
    this.onSwitchVersionSession,
    this.onRecordMissionAction,
    this.boundDispatcherProvider,
  }) {
    // 冷启与重进页面读回盘上草稿（方案 2134 §2.2）：读取幂等，重复进页不重复解析。
    unawaited(restoreDrafts());
    // 上次没删完的材料接着删：这时可能还没连上，真正动手要等连上之后。
    unawaited(cleanup.retryPending());
  }

  final RemoteWorkbenchGateway? Function() gatewayProvider;
  final String? Function() activeSessionIdProvider;
  final ChatTranscript Function() transcriptProvider;
  final RemoteDrawerSnapshot Function() drawerProvider;
  final String? Function() readOnlyReasonProvider;
  final RemoteSessionSummary? Function(String sessionId) sessionRowLookup;
  final void Function(RemoteFailureReceipt receipt) onSetSendReceipt;
  final void Function() onClearSendReceipt;
  final void Function() onChanged;
  final String Function()? currentSessionTitleProvider;
  final RemoteReplyVersionRegistry? replyVersions;
  final Future<void> Function(String sessionId)? onSwitchVersionSession;
  final void Function(String sessionId, RemoteMissionActionKind action)?
  onRecordMissionAction;
  final BoundActionDispatcher? Function()? boundDispatcherProvider;

  late final RemoteSendLedger _sendLedger = RemoteSendLedger(
    dispatcherProvider: boundDispatcherProvider ?? _defaultDispatcher,
  );

  BoundActionDispatcher? _defaultDispatcher() {
    final db = AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
    return db == null ? null : BoundActionDispatcher(db);
  }

  final Map<String, _OpenRemoteSend> _openSends = <String, _OpenRemoteSend>{};
  final Map<String, String> _retryActionByDraft = <String, String>{};
  int _sendActionNonce = 0;
  final Map<String, RemoteFailureReceipt> _pendingSendReceipts =
      <String, RemoteFailureReceipt>{};
  String? _publishedSendActionId;

  /// 引用/回复触发时自增，通知输入栏立即拉起焦点。
  final ValueNotifier<int> focusRequestRevision = ValueNotifier<int>(0);

  /// 输入栏草稿：进程级草稿库按 (hostId, sessionId) 复合键隔离存放。
  ///
  /// 修前是页面级 Map，页面一 dispose 整份就没了——退出远控页再回来输入内容
  /// 全部清空。改由 [RemoteComposerDraftStore] 持有之后，切会话、退页再进、
  /// 冷启回来都还在（方案 2134 §2.2）。
  final RemoteComposerDraftStore _draftStore = RemoteComposerDraftStore.shared;

  /// 这台电脑的标识：换电脑时同名会话的草稿不串台，草稿库据此只留内存不写盘。
  String get _hostId {
    final gateway = gatewayProvider();
    if (gateway is DshRemoteWorkbenchGateway) {
      return remoteStorageHostKey(
        gateway.port.storageScope,
        temporary: gateway.port.isStorageScopeTemporary,
      );
    }
    return (gateway?.activeHostId ?? '').trim();
  }

  /// 这台电脑上的智能体预设清单；null 表示还没读到（读取失败也保持 null）。
  ///
  /// 一次读取、按会话复用：清单是整台电脑共有的，切会话不重读。
  /// 读不到就是不渲染预设行，不弹错、不打断输入。
  List<AgentPresetInfo>? _agentPresets;

  /// 拉过清单的网关实例：换代后清单作废，不能把上一台电脑的预设带过来。
  RemoteWorkbenchGateway? _presetsGateway;

  /// 清单请求在飞：防同一帧里重复发。
  bool _presetsLoading = false;

  /// 待清理账本：点掉了但电脑上还没删掉的材料，按电脑身份隔离落盘。
  late final RemoteComposerCleanup cleanup = RemoteComposerCleanup(
    gatewayProvider: gatewayProvider,
    hostIdProvider: () => _hostId,
    sessionIdProvider: activeSessionIdProvider,
    onChanged: _notify,
  );

  /// 草稿态本地暂存文件：未发送前只留在内存里，绝不触发任何网络往返。
  final List<_StagedDraftUpload> _stagedDraftUploads = <_StagedDraftUpload>[];
  int _stagedSeq = 0;

  /// 本地乐观回显：发送后立刻出气泡，服务端项一到就地撤掉。
  final List<RemotePendingEcho> _echoes = <RemotePendingEcho>[];
  int _echoSeq = 0;
  Timer? _echoSweep;
  bool _disposed = false;

  List<AgentPresetInfo>? get agentPresets => _agentPresets;

  List<RemotePendingEcho> get echoes => _echoes;

  /// 当前来源身份（主机/账号/服务）；供输入栏隔离迟到回执。
  String get sourceHostIdentity => _hostId;

  /// 换网关时清空上一台电脑的预设缓存。
  void resetPresets() {
    _presetsGateway = null;
    _agentPresets = null;
    _presetsLoading = false;
  }

  /// 草稿态挂本地文件：只在内存里暂存字节与原名，返回占位上传结果。
  ///
  /// 占位路径不指向电脑端任何真实文件，界面照常显示附件胶囊；真正上传留到发送那一刻。
  WorkspaceUploadedFile stageDraftUpload(
    Uint8List bytes,
    String name, {
    String? ownerId,
  }) {
    final int seq = _stagedSeq++;
    final String cleanName = name.trim().isEmpty ? 'file-$seq' : name.trim();
    final String placeholder = '$kDraftStagedPathPrefix$seq/$cleanName';
    _stagedDraftUploads.add(
      _StagedDraftUpload(
        placeholder: placeholder,
        name: cleanName,
        bytes: bytes,
        ownerId: ownerId,
      ),
    );
    _notify();
    return WorkspaceUploadedFile(
      name: cleanName,
      path: placeholder,
      bytes: bytes.length,
      ownerId: ownerId,
    );
  }

  /// 草稿态点预览：直接取回内存里暂存的字节；不是暂存件返回 null。
  Uint8List? resolveDraftAttachmentBytes(String? workspacePath) {
    if (workspacePath == null || workspacePath.isEmpty) return null;
    for (final _StagedDraftUpload staged in _stagedDraftUploads) {
      if (staged.placeholder == workspacePath) return staged.bytes;
    }
    return null;
  }

  /// 建出真实会话后，把正文里仍被引用的暂存文件逐一上传，并把占位引用换成真实路径。
  ///
  /// 队列为空时原样返回；上传失败抛出，由调用方保留草稿以便原地重试（不会重复建会话）。
  Future<String> flushDraftUploadsForSend(
    String sessionId,
    RemoteWorkbenchGateway gw,
    String text,
  ) async {
    if (_stagedDraftUploads.isEmpty) return text;
    String next = text;
    for (final _StagedDraftUpload staged in List<_StagedDraftUpload>.of(
      _stagedDraftUploads,
    )) {
      final String? mention = formatFileMention(
        staged.placeholder,
        directory: false,
      );
      if (mention == null || !next.contains(mention)) continue;
      final WorkspaceUploadedFile uploaded = await gw.uploadWorkspaceFile(
        sessionId,
        staged.bytes,
        name: staged.name,
        ownerId: staged.ownerId,
        placement: gw.supportsScopedUpload ? 'scoped' : null,
      );
      next = next.replaceAll(
        mention,
        formatFileMention(uploaded.path, directory: false) ??
            '@${uploaded.path}',
      );
      _stagedDraftUploads.remove(staged);
    }
    _dropStagedAttachmentsFromDrafts();
    _notify();
    return next;
  }

  void discardStagedBytes() {
    _stagedDraftUploads.clear();
  }

  /// 进入新草稿、切走或丢弃草稿时清空内存暂存。
  void clearPendingDraftUploads() {
    if (_stagedDraftUploads.isEmpty) {
      _dropStagedAttachmentsFromDrafts();
      return;
    }
    _stagedDraftUploads.clear();
    _dropStagedAttachmentsFromDrafts();
    _notify();
  }

  /// 把草稿里只剩占位路径的附件一并撤掉：字节已经不在内存，不能再假称可发。
  void _dropStagedAttachmentsFromDrafts() {
    for (final String sid in _draftStore.sessionIdsOf(_hostId)) {
      final RemoteComposerDraft draft = _draftStore.read(_hostId, sid);
      final List<RemoteAttachmentDraft> kept = <RemoteAttachmentDraft>[
        for (final RemoteAttachmentDraft a in draft.attachments)
          if (!(a.workspacePath?.startsWith(kDraftStagedPathPrefix) ?? false))
            a,
      ];
      if (kept.length == draft.attachments.length) continue;
      _draftStore.write(_hostId, sid, draft.copyWith(attachments: kept));
    }
  }

  /// 切换会话时清空旧会话的本地回显。
  void clearEchoes() {
    _echoes.clear();
  }

  /// 读一条草稿：切走再切回原样恢复，退页再进也还在。
  RemoteComposerDraft draftOf(String sessionId) =>
      _draftStore.read(_hostId, sessionId);

  /// 输入变化：先落内存（立刻可见），磁盘走 500ms 防抖合批。
  ///
  /// 空草稿（无文字且无附件）等同于用户手动清空输入框，库内会直接删键；
  /// 发送失败时调用方不会走到这里，草稿原样留存。
  void onDraftChanged(String sessionId, RemoteComposerDraft draft) {
    _draftStore.write(_hostId, sessionId, draft);
    _notify();
  }

  /// 冷启或重进页面时把盘上的草稿读回内存，读完刷新一次界面。
  Future<void> restoreDrafts() async {
    await _draftStore.ensureLoaded();
    if (!_disposed) _notify();
  }

  /// 立刻把脏草稿写盘（退页与切后台时调）。
  Future<void> flushDrafts() => _draftStore.flush();

  /// 按原会话回写附件终态：上传期间切会话不污染新会话，也不让旧会话卡死在 uploading。
  void updateAttachment(String sessionId, RemoteAttachmentDraft next) {
    String? targetKey;
    final RemoteComposerDraft direct = _draftStore.read(_hostId, sessionId);
    if (direct.attachments.any((RemoteAttachmentDraft a) => a.id == next.id)) {
      targetKey = sessionId;
    } else if (sessionId == kRemoteNewSessionDraftKey) {
      // 上传是异步的：回包时用户可能已经切到新建会话草稿态，按附件 id 反查。
      for (final String candidate in _draftStore.sessionIdsOf(_hostId)) {
        final RemoteComposerDraft draft = _draftStore.read(_hostId, candidate);
        if (draft.attachments.any(
          (RemoteAttachmentDraft a) => a.id == next.id,
        )) {
          targetKey = candidate;
          break;
        }
      }
    }
    if (targetKey == null) return;
    final RemoteComposerDraft draft = _draftStore.read(_hostId, targetKey);
    _draftStore.write(
      _hostId,
      targetKey,
      draft.copyWith(
        attachments: <RemoteAttachmentDraft>[
          for (final RemoteAttachmentDraft a in draft.attachments)
            if (a.id == next.id) next else a,
        ],
      ),
    );
    _notify();
  }

  /// 将草稿从一个会话键迁到新创建的真实会话键（保留正文、附件与预设以便发送或失败重试）。
  void migrateDraft({
    required String fromSessionId,
    required String toSessionId,
    String? agentPresetOverride,
  }) {
    final bool hadDraft = _draftStore.has(_hostId, fromSessionId);
    if (!hadDraft && agentPresetOverride == null) return;
    final RemoteComposerDraft base = _draftStore.read(_hostId, fromSessionId);
    final String? preset = (agentPresetOverride?.trim().isNotEmpty ?? false)
        ? agentPresetOverride!.trim()
        : base.agentPreset;
    _draftStore.write(_hostId, toSessionId, base.copyWith(agentPreset: preset));
    _draftStore.remove(_hostId, fromSessionId);
  }

  void insertSkillText(String sessionId, String text) {
    final RemoteComposerDraft draft = draftOf(sessionId);
    final String nextText = draft.text.isEmpty ? text : '${draft.text} $text';
    _draftStore.write(_hostId, sessionId, draft.copyWith(text: nextText));
    _notify();
  }

  /// 回显用的预设 id：这条会话草稿里记过的为准，其次清单里的默认项。
  ///
  /// 只在渲染时回退，不为回显写草稿：草稿里空着表示「用户没在这条会话上选过」，
  /// 写进去就把默认项冒充成了用户的选择。
  String? activeAgentPreset(String sessionId) {
    final String picked = (draftOf(sessionId).agentPreset ?? '').trim();
    if (picked.isNotEmpty) return picked;
    final List<AgentPresetInfo>? presets = _agentPresets;
    if (presets == null || presets.isEmpty) return null;
    for (final AgentPresetInfo preset in presets) {
      if (preset.isDefault) return preset.id;
    }
    return presets.first.id;
  }

  /// 预设是否锁死：连接不可用、只读、或会话已有内容（非空白）都锁。
  ///
  /// 会话在抽屉里查不到时（刚建、抽屉还没刷新）按轨迹有没有消息兜底：
  /// 宁可先锁住，也不让人点出一个上游必然拒绝的切换。
  bool isPresetLocked(String? sessionId) {
    if (sessionId == null) return true;
    final RemoteWorkbenchGateway? gw = gatewayProvider();
    if (!(gw?.isConnected ?? false) || readOnlyReasonProvider() != null) {
      return true;
    }
    if (drawerProvider().readOnly) return true;
    if (sessionId == kRemoteNewSessionDraftKey) return false;
    final RemoteSessionSummary? row = sessionRowLookup(sessionId);
    if (row != null) return !row.blank || row.readOnly;
    return transcriptProvider().items.isNotEmpty;
  }

  /// 读一次本机可用的预设清单；失败静默（保持 null，不打断输入）。
  Future<void> ensureAgentPresets() async {
    final RemoteWorkbenchGateway? gw = gatewayProvider();
    if (gw == null || !gw.isConnected) return;
    if (!identical(_presetsGateway, gw)) {
      // 换了网关实例：上一台电脑的清单不认。
      _presetsGateway = gw;
      _agentPresets = null;
      _presetsLoading = false;
    }
    if (_agentPresets != null || _presetsLoading) return;
    _presetsLoading = true;
    try {
      final List<AgentPresetInfo> presets = await gw.listAgentPresets();
      if (_disposed || !identical(gatewayProvider(), gw)) return;
      _agentPresets = presets;
      _notify();
    } on Object {
      // 清单读不到就不出预设行，输入栏照常可用。
    } finally {
      _presetsLoading = false;
    }
  }

  /// 空白会话切预设，以宿主实际回执为准；不支持或已开始时明确拒绝。
  Future<String> selectAgentPreset(
    String sessionId,
    String presetId, [
    bool Function()? isCurrent,
  ]) async {
    if (isCurrent?.call() == false || isPresetLocked(sessionId)) {
      throw StateError('会话已有内容，预设不能再改');
    }
    // 未发送新会话草稿态尚未在电脑端建会话：本地先记住预设，首次发送建会话时一并带给电脑端。
    if (sessionId == kRemoteNewSessionDraftKey) {
      final String clean = presetId.trim();
      if (!_disposed && clean.isNotEmpty) {
        final RemoteComposerDraft draft = draftOf(sessionId);
        _draftStore.write(
          _hostId,
          sessionId,
          draft.copyWith(agentPreset: clean),
        );
        _notify();
      }
      return clean;
    }
    // 切换能力是独立接口，与主接口没有子类型关系：显式取一份再判空，
    // 不假定每台电脑、每个假实现都带这项能力。
    final RemoteWorkbenchGateway? gw = gatewayProvider();
    if (gw is! AgentPresetSwitcher) {
      throw UnsupportedError('这台电脑不支持切换预设');
    }
    final AgentPresetSwitcher switcher = gw as AgentPresetSwitcher;
    final String echo = await switcher.selectAgentPreset(sessionId, presetId);
    if (!_disposed && isCurrent?.call() != false) {
      final RemoteComposerDraft draft = draftOf(sessionId);
      // 正文、附件、发送档位都不动，只把预设记下来。
      _draftStore.write(_hostId, sessionId, draft.copyWith(agentPreset: echo));
      _notify();
    }
    return echo;
  }

  /// 引用原文填进输入栏：向草稿追加自包含内联蓝色引用芯片（零外部内存字典），并请求焦点。
  void quoteIntoComposer(String sessionId, String text) {
    final String normalized = normalizeInlineQuote(text);
    if (normalized.isEmpty) return;
    final String chip = '$kInlineQuoteStart$normalized$kInlineQuoteEnd';
    final RemoteComposerDraft draft = draftOf(sessionId);
    final String body = draft.text;
    final bool needsGap =
        body.isNotEmpty && !body.endsWith(' ') && !body.endsWith('\n');
    final String next = '$body${needsGap ? ' ' : ''}$chip ';
    _draftStore.write(_hostId, sessionId, draft.copyWith(text: next));
    if (!_disposed) {
      focusRequestRevision.value = focusRequestRevision.value + 1;
    }
    _notify();
  }

  /// 历史消息里的图：像素留在电脑上，按需取一次；取不到就退回文件胶囊。
  Future<Uint8List?> loadImageBytes(ImageAttachment image) async {
    final RemoteWorkbenchGateway? raw = gatewayProvider();
    final String? sid = activeSessionIdProvider();
    if (sid == null) return null;
    if (raw is! RemoteImageBytesGateway) return null;
    return (raw as RemoteImageBytesGateway).loadImageBytes(sid, image);
  }

  /// 本地回显：先出气泡再等服务端项，预生成 `dshp:remote-user:<uuid>` 与 [UserRow] 严格同键。
  String pushEcho(
    String sessionId,
    String text,
    List<PromptImage> images, {
    String? requestId,
  }) {
    final String localId = 'echo-${_echoSeq++}';
    final String resolvedRequestId = (requestId != null && requestId.isNotEmpty)
        ? requestId
        : generateRemoteUserRequestId();
    // 每张图各自一个本地身份：共用同一个 id 会让多图回显里只有第一张画得出来。
    final List<ImageAttachment> attachments = <ImageAttachment>[
      for (int i = 0; i < images.length; i++)
        ImageAttachment(
          attachmentId: '$localId-$i',
          mediaType: images[i].mediaType,
          name: images[i].name,
        ),
    ];
    // 回显自带像素：本机刚发的图，不必再回电脑取一趟。
    final Map<String, Uint8List> bytes = <String, Uint8List>{
      for (int i = 0; i < images.length; i++)
        attachments[i].attachmentId: base64Decode(images[i].base64Data),
    };
    _echoes.add(
      RemotePendingEcho(
        localId: localId,
        text: text,
        createdAt: DateTime.now(),
        images: attachments,
        imageBytes: bytes,
        requestId: resolvedRequestId,
      ),
    );
    _notify();
    return resolvedRequestId;
  }

  void dismissEcho(String localId) {
    if (_disposed) return;
    _echoes.removeWhere((RemotePendingEcho e) => e.localId == localId);
    _notify();
  }

  /// 服务端项一到就撤掉对应回显；超过 15 秒仍未接住的回显降级为失败回执。
  void sweepEchoes() {
    _echoSweep?.cancel();
    if (_echoes.isEmpty) return;
    _echoSweep = Timer.periodic(const Duration(milliseconds: 400), (Timer t) {
      if (_disposed) {
        t.cancel();
        return;
      }
      final List<UserChatItem> users = transcriptProvider().items
          .whereType<UserChatItem>()
          .toList();
      final Map<String, int> used = <String, int>{};
      final List<String> drop = <String>[];
      for (final RemotePendingEcho echo in _echoes) {
        final String key = echo.requestId ?? 'text:${echo.text.trim()}';
        final int taken = used[key] ?? 0;
        final int available = users.where((UserChatItem item) {
          if (echo.requestId != null) return item.requestId == echo.requestId;
          return echo.text.trim().isNotEmpty &&
              item.text.trim() == echo.text.trim();
        }).length;
        if (available > taken) {
          used[key] = taken + 1;
          drop.add(echo.localId);
        } else if (DateTime.now().difference(echo.createdAt) >
            const Duration(seconds: 15)) {
          drop.add(echo.localId);
        }
      }
      if (drop.isEmpty) return;
      _echoes.removeWhere((RemotePendingEcho e) => drop.contains(e.localId));
      _notify();
      if (_echoes.isEmpty) t.cancel();
    });
  }

  /// 重新回答：仅支持按能力建多版本分叉；没有原子重做能力时如实拒绝并留稿。
  Future<String?> regenerateFrom(int assistantSeq) =>
      remoteComposerRegenerate(this, assistantSeq);

  /// 发送：走统一动作簿，按明确拒绝、接纳与未知三路回执。
  Future<void> sendFromComposer(
    String sessionId,
    String text,
    List<PromptImage> images,
    PromptMode mode,
  ) => remoteComposerSend(this, sessionId, text, images, mode);

  void dispose() {
    // 幂等：调用方既可能自己收尾，也可能在 tearDown 里再收一次，重复收尾不该炸。
    if (_disposed) return;
    _disposed = true;
    _echoSweep?.cancel();
    // 退页立刻把脏草稿写盘：500ms 防抖还没到点就退页时，这一句是唯一的保命索。
    // 顺带叫停挂起的防抖定时器，不把进程级单例的定时器留到页面之外。
    unawaited(_draftStore.flushAndStop());
    focusRequestRevision.dispose();
  }

  void _notify() {
    if (!_disposed) onChanged();
  }
}
