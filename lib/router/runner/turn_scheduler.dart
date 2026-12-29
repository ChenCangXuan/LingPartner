/// 全双工轮次排队、阶段一抢占、阶段二注入与物理取消调度器。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/logging/app_logger.dart';
import '../../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceAttachments;
import '../input_ref.dart';
import '../model_client.dart';
import '../router_loop.dart';
import '../status_tag.dart';
import 'runner_models.dart';

/// 阶段一抢占或收尾续跑队列中的待合并用户消息。
class QueuedFollowup {
  QueuedFollowup(this.message, this.completer);

  final PendingUserMessage message;
  final Completer<PartnerReply> completer;
}

/// 阶段一已留档的输入只参与重发推理，不再重复写入。
class PreemptedSeed {
  const PreemptedSeed({required this.messages, this.minExcludeSeq});

  final List<PendingUserMessage> messages;
  final int? minExcludeSeq;
}

/// 阶段二无缝注入消息的投递追踪项。
class Phase2Delivery {
  Phase2Delivery(this.message, this.completer);

  final PendingUserMessage message;
  final Completer<PartnerReply> completer;
  bool consumed = false;
}

/// 当前正在运行的用户主动轮句柄（协调阶段一抢占与阶段二注入）。
class ActiveUserTurn {
  ActiveUserTurn({
    required this.epoch,
    required this.cancellation,
    required this.pendingQueue,
  });

  final int epoch;
  final ModelCancellation cancellation;
  final PendingUserQueue pendingQueue;
  bool hasEnteredPhase2 = false;
  bool superseded = false;
  final List<QueuedFollowup> phase1Followups = <QueuedFollowup>[];
  final List<Phase2Delivery> phase2Deliveries = <Phase2Delivery>[];
}

/// 单次全双工执行步的结果载体。
typedef FullDuplexStepResult = ({
  PartnerReply reply,
  bool supersededInPhase1,
  PreemptedSeed? nextSeed,
});

/// 单次全双工执行步回调签名。
typedef FullDuplexStepRunner =
    Future<FullDuplexStepResult> Function({
      required List<PendingUserMessage> entriesToAppend,
      required PreemptedSeed? seed,
      String? surfaceHint,
      required bool userInitiated,
      required bool allowSilent,
      required int epoch,
      required ActiveUserTurn? activeTurn,
    });

/// 伙伴单会话全双工两阶段调度器。
class TurnScheduler {
  TurnScheduler({required this._clock});

  final DateTime Function() _clock;

  /// 串行化队列尾部。
  Future<void> _tail = Future<void>.value();

  /// 正在跑的用户主动轮数量（系统唤醒轮不加不减）。
  int _busyUserTurns = 0;

  /// 忙碌起算时刻（用户按下发送的那一刻）。
  DateTime? _busyStartedAt;

  /// 取消代际：中止口递增它并同步中止在飞底层请求。
  int _cancelEpoch = 0;
  int get cancelEpoch => _cancelEpoch;

  /// 当前正在跑的活跃用户轮（支持阶段一抢占与阶段二注入）。
  ActiveUserTurn? _activeUserTurn;

  /// 已排队或正在跑的系统唤醒轮；用户主动发言时全部让路，不占用户忙碌位。
  final List<ActiveUserTurn> _pendingSystemTurns = <ActiveUserTurn>[];

  /// 当前实时阶段状态文本通知器（供席位下方透明状态行实时订阅，无读秒计时）。
  final ValueNotifier<String?> phaseStatusNotifier = ValueNotifier<String?>(
    null,
  );

  /// 当前用户主动轮是否已吐出可见流式正文（用于驱动在场层 `ArtSlot.speaking`）。
  bool isStreamingVisible = false;

  /// 是否已释放。
  bool _disposed = false;
  bool get isDisposed => _disposed;

  /// 最近一次完成的结果（供 UI 首帧直接显示）。
  PartnerReply? _lastReply;
  PartnerReply? get lastReply => _lastReply;

  /// 标记运行器已释放。
  void markDisposed() {
    _disposed = true;
  }

  /// 当前忙碌快照（只读，仅标识是否有用户轮在跑）。
  PartnerTurnBusySnapshot get busySnapshot {
    if (_disposed) return PartnerTurnBusySnapshot.idle;
    final bool busy = _busyUserTurns > 0;
    return PartnerTurnBusySnapshot(
      isUserTurnBusy: busy,
      busyStartedAt: busy ? _busyStartedAt : null,
    );
  }

  /// 当前用户主动轮是否处于可见流式吐字状态。
  bool get isUserTurnStreaming =>
      !_disposed && _busyUserTurns > 0 && isStreamingVisible;

  /// 执行阶段折成头像下方那一行短状态。
  ///
  /// streaming 返回 null 是有意的：正文一吐字，状态位就该消失。
  static String? formatExecutionPhase(
    RouterExecutionPhase phase, {
    String? toolName,
    String? argumentsJson,
    int? retryAttempt,
  }) => switch (phase) {
    RouterExecutionPhase.idle => null,
    RouterExecutionPhase.connecting => kStatusConnectingPhrase,
    RouterExecutionPhase.retrying => kStatusRetryPhrase,
    RouterExecutionPhase.thinking => kStatusThinkingPhrase,
    RouterExecutionPhase.executingTool =>
      toolName != null && toolName.trim().isNotEmpty
          ? toolStatusPhrase(toolName, argumentsJson: argumentsJson)
          : '做手头事',
    RouterExecutionPhase.streaming => null,
  };

  /// 中止当前用户轮（逻辑中止 + 物理取消协同）。
  ///
  /// 立刻递增取消代际、触发在飞 HTTP 请求取消句柄、复位忙碌快照与阶段提示，
  /// 让在飞结果到达后丢弃回答侧并取消未执行的排队追加。
  Future<void> cancelCurrentUserTurn() async {
    if (_busyUserTurns == 0 && _activeUserTurn == null) return;
    _cancelEpoch += 1;
    _busyUserTurns = 0;
    _busyStartedAt = null;
    isStreamingVisible = false;
    phaseStatusNotifier.value = null;
    final ActiveUserTurn? active = _activeUserTurn;
    _activeUserTurn = null;
    if (active != null) {
      active.cancellation.cancel();
      for (final QueuedFollowup f in active.phase1Followups) {
        if (!f.completer.isCompleted) {
          f.completer.complete(PartnerReply.cancelled());
        }
      }
      active.phase1Followups.clear();
      active.pendingQueue.drainAll();
      for (final Phase2Delivery d in active.phase2Deliveries) {
        if (!d.completer.isCompleted) {
          d.completer.complete(PartnerReply.cancelled());
        }
      }
      active.phase2Deliveries.clear();
    }
    assert(_busyUserTurns == 0);
    AppLogger.instance.i('用户轮次被中止', tag: LogTag.router);
  }

  /// 全双工两阶段入队与调度。永不抛异常：失败一律折成 [PartnerReply.failure]。
  Future<PartnerReply> scheduleSend(
    PartnerUtterance utterance, {
    required String sessionId,
    required String personaKey,
    required FullDuplexStepRunner runStep,
  }) {
    if (_disposed) {
      return Future<PartnerReply>.value(
        PartnerReply.failure('disposed', '（这条会话已经关掉了）'),
      );
    }
    final String text = utterance.text.trim();
    if (utterance.userInitiated &&
        text.isEmpty &&
        utterance.contentParts.isEmpty) {
      return Future<PartnerReply>.value(
        PartnerReply.failure('empty', '（没有输入内容）'),
      );
    }

    final at = utterance.at.microsecondsSinceEpoch == 0
        ? _clock()
        : utterance.at;
    final ref = utterance.inputRef;
    if (ref != null &&
        (!utterance.userInitiated ||
            ref.scope != sessionId ||
            ref.persona != personaKey ||
            !ref.localTime.isAtSameMomentAs(at) ||
            (utterance.contextAnchor != null &&
                ref.quotedItem != utterance.contextAnchor) ||
            ref.materialVersions.length != utterance.persistedAttachments.length)) {
      return Future.value(
        PartnerReply.failure('input-mismatch', '这条消息和原来的对话或材料对不上，请重新发送。'),
      );
    }
    final input = !utterance.userInitiated
        ? null
        : ref ?? InputRef.capture(
            persona: personaKey,
            scope: sessionId,
            localTime: at,
            quotedItem: utterance.contextAnchor,
            attachmentCount: utterance.persistedAttachments.length,
          );
    final parts = utterance.contentParts;
    // 编辑器附带的首个正文块已由 RouterLoop 加入，不能再拼到别条材料前。
    final hasBody = parts.isNotEmpty && parts.first.text == utterance.text;
    PendingUserMessage message({VoidCallback? onConsumed}) => PendingUserMessage(
      text: text,
      at: at,
      inputRef: input,
      contentParts: List.unmodifiable(hasBody ? parts.skip(1) : parts),
      persistedAttachments: List.unmodifiable(utterance.persistedAttachments),
      onConsumed: onConsumed,
    );

    final ActiveUserTurn? existingActive = _activeUserTurn;
    if (utterance.userInitiated) {
      // 用户插话优先：正在跑的系统轮立刻取消，排队中的系统轮在轮到它时
      // 直接让路，不再发模型请求，也不影响后续用户轮。
      for (final ActiveUserTurn system
          in List<ActiveUserTurn>.of(_pendingSystemTurns)) {
        if (system.superseded) continue;
        system.superseded = true;
        system.cancellation.cancel();
      }
    }
    if (utterance.userInitiated &&
        existingActive != null &&
        existingActive.epoch == _cancelEpoch) {
      _busyUserTurns += 1;
      _busyStartedAt ??= _clock();
      final Completer<PartnerReply> done = Completer<PartnerReply>();
      if (!existingActive.hasEnteredPhase2) {
        existingActive.superseded = true;
        existingActive.cancellation.cancel();
        existingActive.phase1Followups.add(QueuedFollowup(message(), done));
      } else {
        late final Phase2Delivery delivery;
        delivery = Phase2Delivery(
          message(onConsumed: () => delivery.consumed = true),
          done,
        );
        existingActive.phase2Deliveries.add(delivery);
        existingActive.pendingQueue.add(delivery.message);
      }
      return done.future;
    }

    final initialMessage = message();
    final ActiveUserTurn active = ActiveUserTurn(
      epoch: _cancelEpoch,
      cancellation: ModelCancellation(),
      pendingQueue: PendingUserQueue(),
    );
    if (utterance.userInitiated) {
      _busyUserTurns += 1;
      _busyStartedAt ??= _clock();
      _activeUserTurn = active;
    } else {
      _pendingSystemTurns.add(active);
    }
    final int epoch = _cancelEpoch;
    final Completer<PartnerReply> done = Completer<PartnerReply>();
    _tail = _tail.then((_) async {
      await _executeScheduledTurn(
        sessionId: sessionId,
        runStep: runStep,
        initialMessage: initialMessage,
        initialSurfaceHint: utterance.surfaceHint,
        userInitiated: utterance.userInitiated,
        allowSilent: utterance.allowSilent,
        epoch: epoch,
        initialActive: active,
        initialTarget: done,
        initialTurnCount: 1,
      );
    }).catchError((Object error, StackTrace stack) {
      AppLogger.instance.e(
        '伙伴对话队列异常',
        tag: LogTag.router,
        error: error,
        stackTrace: stack,
      );
      if (identical(_activeUserTurn, active)) {
        _activeUserTurn = null;
      }
      if (!utterance.userInitiated) {
        _pendingSystemTurns.remove(active);
      }
      if (utterance.userInitiated && epoch == _cancelEpoch) {
        _busyUserTurns = 0;
        _busyStartedAt = null;
        isStreamingVisible = false;
        phaseStatusNotifier.value = null;
      }
      if (!done.isCompleted) {
        done.complete(
          PartnerReply.failure('internal', '我这会儿有点乱，再说一次？'),
        );
      }
    });
    return done.future;
  }

  Future<void> _executeScheduledTurn({
    required String sessionId,
    required FullDuplexStepRunner runStep,
    required PendingUserMessage initialMessage,
    String? initialSurfaceHint,
    required bool userInitiated,
    required bool allowSilent,
    required int epoch,
    required ActiveUserTurn? initialActive,
    required Completer<PartnerReply> initialTarget,
    required int initialTurnCount,
  }) async {
    var entriesToAppend = [initialMessage];
    final String? currentSurfaceHint = initialSurfaceHint;
    ActiveUserTurn? active = initialActive;
    Completer<PartnerReply> target = initialTarget;
    int turnCount = initialTurnCount;
    PreemptedSeed? seed;

    if (userInitiated) {
      PendingWorkspaceAttachments.shared.beginTurn(sessionId);
    }
    try {
      if (!userInitiated && active != null && active.superseded) {
        // 排队期间用户已经开口：这一轮不再调用模型，把机会让给用户轮。
        if (!target.isCompleted) target.complete(PartnerReply.superseded());
        return;
      }
      while (true) {
        final FullDuplexStepResult step = await runStep(
          entriesToAppend: entriesToAppend,
          seed: seed,
          surfaceHint: currentSurfaceHint,
          userInitiated: userInitiated,
          allowSilent: allowSilent,
          epoch: epoch,
          activeTurn: active,
        );

        if (userInitiated && epoch != _cancelEpoch) {
          _lastReply = step.reply;
          if (!target.isCompleted) target.complete(step.reply);
          return;
        }

        if (step.supersededInPhase1 && active != null) {
          if (!target.isCompleted) {
            target.complete(PartnerReply.superseded());
          }
          if (userInitiated && epoch == _cancelEpoch) {
            _busyUserTurns =
                _busyUserTurns > turnCount ? _busyUserTurns - turnCount : 0;
          }
          if (!userInitiated) return;
          final List<QueuedFollowup> followups = List<QueuedFollowup>.of(
            active.phase1Followups,
          );
          active.phase1Followups.clear();
          if (followups.isEmpty) {
            return;
          }
          for (int i = 0; i < followups.length - 1; i++) {
            if (!followups[i].completer.isCompleted) {
              followups[i].completer.complete(PartnerReply.superseded());
            }
          }
          final ActiveUserTurn nextActive = ActiveUserTurn(
            epoch: epoch,
            cancellation: ModelCancellation(),
            pendingQueue: PendingUserQueue(),
          );
          if (identical(_activeUserTurn, active)) {
            _activeUserTurn = nextActive;
          }
          active = nextActive;
          seed = step.nextSeed;
          entriesToAppend = [for (final f in followups) f.message];
          target = followups.last.completer;
          turnCount = followups.length;
          continue;
        }

        _lastReply = step.reply;
        if (!target.isCompleted) target.complete(step.reply);

        if (active == null) return;
        // 系统轮没有用户续跑或阶段二注入，完成即收尾，绝不改用户忙碌计数。
        if (!userInitiated) return;

        int satisfied = turnCount;
        final List<QueuedFollowup> leftoverFollowups = <QueuedFollowup>[];
        for (final Phase2Delivery d in active.phase2Deliveries) {
          if (d.consumed) {
            satisfied += 1;
            if (!d.completer.isCompleted) {
              d.completer.complete(PartnerReply.absorbed());
            }
          } else {
            leftoverFollowups.add(QueuedFollowup(d.message, d.completer));
          }
        }
        active.phase2Deliveries.clear();
        active.pendingQueue.drainAll();

        if (active.phase1Followups.isNotEmpty) {
          leftoverFollowups.addAll(active.phase1Followups);
          active.phase1Followups.clear();
        }

        if (epoch == _cancelEpoch) {
          _busyUserTurns =
              _busyUserTurns > satisfied ? _busyUserTurns - satisfied : 0;
        }

        if (leftoverFollowups.isEmpty) {
          return;
        }

        for (int i = 0; i < leftoverFollowups.length - 1; i++) {
          if (!leftoverFollowups[i].completer.isCompleted) {
            leftoverFollowups[i].completer.complete(PartnerReply.superseded());
          }
        }
        final ActiveUserTurn chainActive = ActiveUserTurn(
          epoch: epoch,
          cancellation: ModelCancellation(),
          pendingQueue: PendingUserQueue(),
        );
        if (identical(_activeUserTurn, active)) {
          _activeUserTurn = chainActive;
        }
        active = chainActive;
        seed = null;
        entriesToAppend = [for (final f in leftoverFollowups) f.message];
        target = leftoverFollowups.last.completer;
        turnCount = leftoverFollowups.length;
      }
    } finally {
      if (userInitiated) {
        PendingWorkspaceAttachments.shared.endTurn(sessionId);
      }
      if (active != null && identical(_activeUserTurn, active)) {
        _activeUserTurn = null;
      }
      if (!userInitiated && active != null) {
        _pendingSystemTurns.remove(active);
      }
      if (userInitiated && epoch == _cancelEpoch && _activeUserTurn == null) {
        _busyUserTurns = 0;
        _busyStartedAt = null;
        isStreamingVisible = false;
        phaseStatusNotifier.value = null;
      }
    }
  }
}
