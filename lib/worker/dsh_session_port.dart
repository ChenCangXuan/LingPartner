/// DSH 会话端口的真实实现（契约 `02` §2.8、§2.13；RW-8/RW-13/RW-16/RW-17 的接线面）。
///
/// **这一层只做 wire 翻译，不做业务判断。**
/// 判活选择器、stop 六步、超时语义都在 `lib/worker/` 的纯逻辑与
/// `lib/router/tools/worker_assignment_port.dart` 的编排里；本文件只负责把
/// 「壳想要什么」翻译成 dsh_client 的真实调用。
///
/// 三条从契约抄下来的硬事实（都不是选择，是 wire 的形状）：
/// 1. `session/prompt` 的 `mode` 只有 `queue` / `steer`——**没有 inject**
///    （`PromptMode` 枚举本身就只有两个值）。
/// 2. **没有 `whenIdle`**。等静默只能靠事件流观察 `turn/end`，且必须有超时；
///    超时的语义是「不确定停没停」，**调用方必须落 needs-repair**。
/// 3. 归档端点是 `workspace/archiveSession`（`DshClient.archiveSession`），
///    不是 `session/archive`。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

import 'assignment_service.dart';
import 'delivery_selector.dart';
import 'dsh_execution_port.dart';
import 'execution_port.dart';

/// 会话操作的窄接口（`DshClient` 的一个子集）。
///
/// **为什么要这一层**：`DshClient` 是具体类、只能靠真实 WebSocket 构造，
/// 单测里造不出来。把用到的几个方法抽成接口后，测试可以注入假实现，
/// 从而把「超时返回 false」「mode 逐字翻译」这类**协议级判据**测出来，
/// 而不必拉一个真引擎。
abstract class DshSessionTransport {
  Future<SessionCreated> createSession({
    String? cwd,
    String? workspaceId,
    String? sessionId,
  });

  Future<String> prompt(
    String sessionId,
    String text, {
    List<PromptImage> images,
    List<String> fileReceiptIds,
    String? requestId,
    PromptMode mode,
    String? timeZone,
  });

  Future<void> cancel(String sessionId);

  Future<List<String>> archiveSession(String sessionId, {bool? stopActivity});

  Future<List<String>> unarchiveSession(String sessionId);

  Future<SessionProjections?> projections(String sessionId);

  /// `session/page`：以 [throughSeq] 为尾页边界的会话事件页（**有界**）。
  ///
  /// 落点核实要用它：消息既不在 `next-step` 也不在 `next-turn` 时，只有
  /// 「事件里已经出现这条 `user/message`」能证明它已被某一步 `claim` 走了。
  Future<HistoryPage> history(
    String sessionId, {
    required int throughSeq,
    int? maxMessages,
  });

  /// `session/updateQueue`：编辑 / 删除 / **提升**一条还排在收件箱里的消息。
  ///
  /// 本工程只用 `steer: true` 这一种（把 `next-turn` 的条目移到 `next-step`）。
  Future<void> updateQueue(
    String sessionId,
    String itemId, {
    String? editText,
    bool remove,
    bool steer,
  });

  Stream<DshEvent> watch(String sessionId);

  bool get supportsWorkspaceUpload => false;

  bool get supportsScopedUpload => false;

  Future<WorkspaceUploadedFile?> uploadWorkspaceFile(
    String sessionId,
    List<int> bytes, {
    required String name,
    String? placement,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async => null;

  bool get supportsAttachmentsList => false;

  Future<SessionAttachmentsResult> listSessionAttachments(
    String sessionId,
  ) async => SessionAttachmentsResult(
    sessionId: sessionId,
    items: const <SessionAttachmentItem>[],
  );
}

/// 把真实 `DshClient` 包成 [DshSessionTransport]。
class DshClientTransport implements DshSessionTransport {
  const DshClientTransport(this.client);

  final DshClient client;

  @override
  bool get supportsWorkspaceUpload => true;

  @override
  bool get supportsScopedUpload => client.supportsScopedUpload;

  @override
  Future<WorkspaceUploadedFile?> uploadWorkspaceFile(
    String sessionId,
    List<int> bytes, {
    required String name,
    String? placement,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) => client.uploadWorkspaceFile(
    sessionId,
    bytes,
    name: name,
    placement: placement,
    onProgress: onProgress,
  );

  @override
  bool get supportsAttachmentsList => client.supportsAttachmentsList;

  @override
  Future<SessionAttachmentsResult> listSessionAttachments(String sessionId) =>
      client.listSessionAttachments(sessionId);

  @override
  Future<SessionCreated> createSession({
    String? cwd,
    String? workspaceId,
    String? sessionId,
  }) => client.createSession(
    cwd: cwd,
    workspaceId: workspaceId,
    sessionId: sessionId,
  );

  @override
  Future<String> prompt(
    String sessionId,
    String text, {
    List<PromptImage> images = const <PromptImage>[],
    List<String> fileReceiptIds = const <String>[],
    String? requestId,
    PromptMode mode = PromptMode.queue,
    String? timeZone,
  }) => client.prompt(
    sessionId,
    text,
    images: images,
    fileReceiptIds: fileReceiptIds,
    requestId: requestId,
    mode: mode,
    timeZone: timeZone,
  );

  @override
  Future<void> cancel(String sessionId) => client.cancel(sessionId);

  @override
  Future<List<String>> archiveSession(String sessionId, {bool? stopActivity}) =>
      client.archiveSession(sessionId, stopActivity: stopActivity);

  @override
  Future<List<String>> unarchiveSession(String sessionId) =>
      client.unarchiveSession(sessionId);

  @override
  Future<SessionProjections?> projections(String sessionId) =>
      client.projections(sessionId);

  @override
  Future<HistoryPage> history(
    String sessionId, {
    required int throughSeq,
    int? maxMessages,
  }) => client.history(
    sessionId,
    throughSeq: throughSeq,
    maxMessages: maxMessages,
  );

  @override
  Future<void> updateQueue(
    String sessionId,
    String itemId, {
    String? editText,
    bool remove = false,
    bool steer = false,
  }) => client.updateQueue(
    sessionId,
    itemId,
    editText: editText,
    remove: remove,
    steer: steer,
  );

  @override
  Stream<DshEvent> watch(String sessionId) => client.watch(sessionId);
}

/// 基于 [DshSessionTransport] 的 Worker 会话端口。
class DshWorkerSessionPort implements WorkerSessionPort, ExecutionPort {
  DshWorkerSessionPort({
    required DshSessionTransport transport,
    this.defaultCwd,
    this.workspaceId,
    Future<List<SessionSummary>> Function()? listSessions,
  }) : _transport = transport,
       _listSessions =
           listSessions ??
           (transport is DshClientTransport
               ? transport.client.listSessions
               : null);

  /// 便捷构造：直接用真实 client。
  DshWorkerSessionPort.fromClient(
    DshClient client, {
    String? defaultCwd,
    String? workspaceId,
  }) : this(
         transport: DshClientTransport(client),
         defaultCwd: defaultCwd,
         workspaceId: workspaceId,
       );

  final DshSessionTransport _transport;
  final Future<List<SessionSummary>> Function()? _listSessions;

  /// Worker 任务目录（§9.8.6 第 3 条：每任务一个目录，不复用）。
  final String? defaultCwd;

  final String? workspaceId;

  @override
  Future<void> createSession(String sessionId, {String? workspaceId}) async {
    // 远程会话与用户手动开的会话同用宿主默认模式：这里**不传**
    // `session/create` 的 `agentPreset`，由宿主按默认模式建会话。
    // 专有 Worker 模式整条链已下线，派活前不再做 preset 存在性校验，
    // 也就不再需要 `agentPresets/list` 这次 RPC。
    //
    // ## 区与目录只能二选一（宿主硬约束，2026-12-01 修）
    //
    // 宿主 `SessionCommandController.create` 原文：
    // `if (request.workspaceId !== void 0 && request.cwd !== void 0) throw new
    // RemoteError("gateway/bad-request", "session.create accepts workspaceId or
    // cwd, not both")`。修前这里两个都传，等于给宿主递一个必然被拒的请求。
    //
    // 现在的口径：**有区就只给区**（该区的 path 就是会话 cwd），没有区才给裸
    // cwd（会话进 ungrouped，但能真跑起来）。诚实降级优于整条派活失败。
    final String? effectiveWorkspace = workspaceId ?? this.workspaceId;
    final String? effectiveCwd = defaultCwd;
    await _transport.createSession(
      sessionId: sessionId,
      cwd: effectiveWorkspace == null ? effectiveCwd : null,
      workspaceId: effectiveWorkspace,
    );
  }

  @override
  Future<void> prompt(
    String sessionId,
    String message, {
    required String requestId,
    DeliveryMode mode = DeliveryMode.queue,
  }) async {
    // **mode 必须逐字翻译，不能在这里再做一次判活判断**——
    // 判活是 `DeliverySelector` 的职责，两处各自判断会得到两个答案。
    await _transport.prompt(
      sessionId,
      message,
      requestId: requestId,
      mode: mode == DeliveryMode.steer ? PromptMode.steer : PromptMode.queue,
    );
  }

  /// 读一次会话投影，核实这条 `requestId` 落在哪条收件箱队列（§2.8.4）。
  ///
  /// 三档来源，按可信度递减：
  /// 1. 投影里的 `inbox`：`next-step` / `next-turn` 逐条比对 `source.rpcId`；
  /// 2. 两条队列都没有时，再看会话事件尾部有没有这条 `user/message`
  ///    ——有就说明已被某一步 `claim` 走了（等于进了它当前这轮）；
  /// 3. 投影读不到（未连宿主 / RPC 异常 / 会话不存在）→ `unknown`，
  ///    调用方必须回落成 `verified: false`，不得假装核实过。
  ///
  /// **`requestId` 落在 `source.rpcId` 上**（`session/prompt` 的幂等键由宿主原样回写），
  /// 不是消息正文里的字段；按正文找会把「同一句话发两次」判成同一条。
  @override
  Future<PlacementInspection> inspectPlacement(
    String sessionId,
    String requestId,
  ) async {
    final String wanted = requestId.trim();
    if (wanted.isEmpty) {
      return (placement: DeliveryPlacement.unknown, itemId: null);
    }
    try {
      final SessionProjections? p = await _transport.projections(sessionId);
      if (p == null) {
        return (placement: DeliveryPlacement.unknown, itemId: null);
      }
      for (final String target in const <String>['next-step', 'next-turn']) {
        for (final Message message in p.inbox[target] ?? const <Message>[]) {
          if (message.source.requestId != wanted) continue;
          return (
            placement: target == 'next-step'
                ? DeliveryPlacement.nextStep
                : DeliveryPlacement.nextTurn,
            itemId: message.id.isEmpty ? null : message.id,
          );
        }
      }
      final bool claimed = await _appearsInTailEvents(
        sessionId,
        wanted,
        p.asOfSeq,
      );
      return (
        placement: claimed
            ? DeliveryPlacement.claimed
            : DeliveryPlacement.absent,
        itemId: null,
      );
    } catch (_) {
      // 读不到就是读不到：不猜落点。
      return (placement: DeliveryPlacement.unknown, itemId: null);
    }
  }

  /// 会话事件尾部有没有这条 `user/message`（已被某一步 `claim` 的证据）。
  ///
  /// 只读尾页 20 条：投递到核实的间隔通常在秒级，真被 `claim` 一定落在最近几步里。
  /// 读不到一律按「没有」处理——那会落到 `absent`（`accept-uncertain`），
  /// 比谎称 `claimed` 安全。
  Future<bool> _appearsInTailEvents(
    String sessionId,
    String requestId,
    int throughSeq,
  ) async {
    if (throughSeq < 0) return false;
    try {
      final HistoryPage page = await _transport.history(
        sessionId,
        throughSeq: throughSeq,
        maxMessages: 20,
      );
      for (final SessionLogEvent event in page.events) {
        if (event is UserMessageEvent && event.requestId == requestId) {
          return true;
        }
      }
    } catch (_) {
      // 事件页读不到不算「已 claim」：宁可报 accept-uncertain，也不谎称已进。
    }
    return false;
  }

  /// 把 `next-turn` 里的一条提升为插队（`session/updateQueue{kind:'steer'}`）。
  ///
  /// 定位优先级：显式 `itemId` → 显式 `requestId` → 队首一条。
  /// 找不到条目时返回 `queued: false`，由调用方按「有没有显式指定」分成
  /// `nothing-queued`（没指定、队列空）与 `steer-unavailable`（指定了但已被取走）。
  @override
  Future<PromotionAttempt> promoteQueued(
    String sessionId, {
    String? itemId,
    String? requestId,
  }) async {
    final SessionProjections? p = await _transport.projections(sessionId);
    if (p == null) {
      throw const DshProtocolException(
        'session/projections: 读不到会话投影，无法定位待提升条目',
      );
    }
    final List<Message> queued = p.inbox['next-turn'] ?? const <Message>[];
    final String? wantedItem = itemId?.trim();
    final String? wantedRequest = requestId?.trim();
    Message? target;
    if (wantedItem != null && wantedItem.isNotEmpty) {
      for (final Message message in queued) {
        if (message.id == wantedItem) {
          target = message;
          break;
        }
      }
    } else if (wantedRequest != null && wantedRequest.isNotEmpty) {
      for (final Message message in queued) {
        if (message.source.requestId == wantedRequest) {
          target = message;
          break;
        }
      }
    } else if (queued.isNotEmpty) {
      target = queued.first;
    }
    if (target == null) {
      return (queued: false, requestId: null);
    }
    await _transport.updateQueue(sessionId, target.id, steer: true);
    return (queued: true, requestId: target.source.requestId);
  }

  @override
  Future<void> cancel(String sessionId) => _transport.cancel(sessionId);

  /// 等 run 落定（**有界**）。
  ///
  /// 实现方式：订阅 `session/follow` 的事件流，观察 `turn/end`；
  /// **超时返回 false**。
  ///
  /// 为什么不能「等到流结束」：Session 的 follow 流是**长活**的，它不会
  /// 因为一个 turn 结束就关。只能等某一条具体事件。
  ///
  /// 为什么超时必须返回 false：契约 §2.13.1 第 5 步原文——「超时的语义是
  /// 『不确定它停没停』，落到 §2.14 的 `needs-repair`，**不是当成功**」。
  @override
  Future<bool> awaitIdle(String sessionId, {required Duration timeout}) async {
    final Completer<bool> done = Completer<bool>();
    StreamSubscription<DshEvent>? sub;

    // 超时兜底：先起一个定时器，到点把 Completer 落成 false。
    final Timer timer = Timer(timeout, () {
      if (!done.isCompleted) done.complete(false);
    });

    try {
      sub = _transport
          .watch(sessionId)
          .listen(
            (DshEvent event) {
              if (done.isCompleted) return;
              // 1. 收到新的 `turn/end`：刚刚结束本轮。
              if (event is TurnEndedEvent) {
                done.complete(true);
                return;
              }
              // 2. 宿主显式广播该会话转入空闲。
              if (event is SessionStatusEvent &&
                  event.sessionId == sessionId &&
                  !event.running) {
                done.complete(true);
                return;
              }
              // 3. 首帧快照已证明会话早就静默（例如任务已跑完再调 stop）：
              //    此时不会再冒出新的 `turn/end`，必须立即确认静默，不再干等 30 秒落 needs-repair。
              if (event is SessionSnapshotEvent && _snapshotIsIdle(event)) {
                done.complete(true);
              }
            },
            onError: (Object _) {
              // 事件流自己断了：**不能当作已停**。但也不该在这里干等满超时——
              // 这条订阅断了就再也不会收到 turn/end，等到超时只会把「等不到落定」
              // 拖成 30 秒的假等待（远程工作线点「停」恒落 needs-repair 的成因之一）。
              // 立即按「不确定」落定：false 的语义本来就是「不确定停没停」，
              // 由上层落 needs-repair，**不是当成功**（02 §2.10.1 第 5 步）。
              if (!done.isCompleted) done.complete(false);
            },
            onDone: () {
              // 流正常收尾但没等到 turn/end：同样证不出「已停」，按不确定落定。
              if (!done.isCompleted) done.complete(false);
            },
            cancelOnError: false,
          );
      return await done.future;
    } catch (_) {
      return false;
    } finally {
      timer.cancel();
      await sub?.cancel();
    }
  }

  /// 透传：当前链路是否支持按会话隔离的内容仓库上传。
  bool get supportsScopedUpload => _transport.supportsScopedUpload;

  /// 透传：当前链路是否支持查询会话传入素材列表。
  bool get supportsAttachmentsList => _transport.supportsAttachmentsList;

  /// 透传：上传文件到指定会话工作区。
  Future<WorkspaceUploadedFile?> uploadWorkspaceFile(
    String sessionId,
    List<int> bytes, {
    required String name,
    String? placement,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) => _transport.uploadWorkspaceFile(
    sessionId,
    bytes,
    name: name,
    placement: placement,
    onProgress: onProgress,
  );

  /// 透传：拉取指定会话的只读传入素材列表。
  Future<SessionAttachmentsResult> listSessionAttachments(String sessionId) =>
      _transport.listSessionAttachments(sessionId);

  /// `workspace/archiveSession`。
  ///
  /// **能力不可用时抛错**（让调用方区分「不支持」与「被拒」），
  /// 返回 false 只表示「DSH 说会话仍有活动」那种业务拒绝。
  @override
  Future<bool> archive(String sessionId) async {
    try {
      final List<String> archived = await _transport.archiveSession(sessionId);
      // 端点语义是「返回归档后的完整集合」。目标 id 不在里面，说明没归档成功。
      return archived.contains(sessionId);
    } on DshRemoteException catch (error) {
      // 「仍有活动」是业务拒绝，不抛；其他 RPC 错误照抛（那是能力/连接问题）。
      if (_looksLikeStillActive(error)) return false;
      rethrow;
    }
  }

  @override
  Future<LookupResult> lookup(ActionKey action) => DshExecutionPort(
    watch: _transport.watch,
    listSessions: _listSessions,
  ).lookup(action);

  /// 撤销归档（§2.13.4：归档是可逆的，只往 id 集合里加删字符串）。
  Future<bool> unarchive(String sessionId) async {
    final List<String> archived = await _transport.unarchiveSession(sessionId);
    return !archived.contains(sessionId);
  }

  /// 判活（**有滞后的判定**，§2.12.4）。
  ///
  /// 壳侧拿不到「有没有活 run」的即时事实；这里用 projections 里的
  /// `inbox` / `queuedMessages` 做启发式判断：有排队消息或非空 inbox 就认为
  /// 还有活。**调用方不得把它的结论当正确性前提**——
  /// `mode='steer'` 在目标空闲时 DSH 自己会当成开新轮，不会丢消息。
  Future<bool> isRunning(String sessionId) async {
    try {
      final SessionProjections? p = await _transport.projections(sessionId);
      if (p == null) return false;
      if (p.queuedMessages.isNotEmpty) return true;
      return p.inbox.values.any((List<Message> msgs) => msgs.isNotEmpty);
    } catch (_) {
      // 读不到就按「不在跑」处理：最坏结果是选 queue 而不是 steer，
      // 那只是「多起一个 turn」，不丢消息。
      return false;
    }
  }

  /// 从 `session/follow` 快照判断目标会话是否已经静默。
  static bool _snapshotIsIdle(SessionSnapshotEvent snapshot) {
    if (snapshot.activeAttempt != null) return false;
    if (snapshot.projections.queuedMessages.isNotEmpty) return false;
    final bool hasInbox = snapshot.projections.inbox.values.any(
      (List<Message> msgs) => msgs.isNotEmpty,
    );
    if (hasInbox) return false;
    for (int i = snapshot.events.length - 1; i >= 0; i--) {
      final SessionLogEvent event = snapshot.events[i];
      if (event is TurnEndedEvent) return true;
      if (event is TurnStartedEvent) return false;
    }
    // 窗口里既没见开始也没见结束：仅在已拿到完整历史（非截断的空会话）时判静默。
    return !snapshot.hasMore;
  }

  static bool _looksLikeStillActive(DshRemoteException error) {
    final String text = '${error.code} ${error.message}'.toLowerCase();
    return text.contains('still') || text.contains('active');
  }
}
