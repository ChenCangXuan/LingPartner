/// 会话代际轮换与跨代延续桥协调器。
///
/// 统一管理四类代际边界（跨自然日静默换代、用户显式新对话、遗忘纠偏失效换代、
/// 极端水位归档换代）以及 `generation_bridge_state` 的读写与清桥。
library;

import '../../core/logging/app_logger.dart';
import '../session_rotation.dart';
import '../session_window.dart';
import '../session_window_session.dart';
import 'runner_inputs_reader.dart';
import 'runner_models.dart';

/// 会话代际与跨代桥状态协调器。
class GenerationRotationCoordinator {
  GenerationRotationCoordinator({
    required this.personaKey,
    required this.window,
    required this.seqWatermark,
    required this.inputsReader,
    required this._clock,
    required this._windowSessionGetter,
    this.beforeGenerationRotate,
    this.bridgeGenerator,
    this.bridgeStore,
    this.openItemsReader,
  });

  final String personaKey;
  final SessionWindow window;
  final SessionSeqWatermark seqWatermark;
  final RunnerInputsReader inputsReader;
  final DateTime Function() _clock;
  final PartnerSessionWindowSession? Function() _windowSessionGetter;

  /// 代际切换前的线索沉淀钩子。
  final Future<void> Function(String reason)? beforeGenerationRotate;

  /// 可选跨代桥生成器（产 <=200 字衔接摘要；缺省由近期对话概括）。
  final String Function(SessionWindow window, String reason)? bridgeGenerator;

  /// 跨代桥持久化存储（`generation_bridge_state`）。
  final GenerationBridgeStore? bridgeStore;

  /// 当前是否存在未结事项的只读探针。
  final Future<bool> Function()? openItemsReader;

  /// 当前代际序号（未注入 `windowSession` 时的本地兜底真源）。
  int _generationSeq = 1;

  /// 当前代际标签（供 `alreadyInjected` 与代际感知 Core Memory 索引使用）。
  String get generationLabel =>
      _windowSessionGetter()?.generationState.generationLabel ??
      'gen-$_generationSeq';

  /// 当前会话代际只读视图。
  SessionGeneration get currentGeneration {
    final PartnerSessionWindowSession? session = _windowSessionGetter();
    if (session != null) {
      return session.generationState.toView(
        lastActivityAt: session.rotationState?.lastActivityAt,
        hasOpenItems: session.rotationState?.hasOpenItems ?? false,
      );
    }
    return SessionGeneration(generationId: _generationSeq);
  }

  /// 边界 2：用户显式发起「新对话」——先沉淀未抽取线索、立即换代、清空延续桥。
  Future<void> startNewConversation({DateTime? at}) async {
    final DateTime now = at ?? _clock();
    try {
      await beforeGenerationRotate?.call(
        SessionRotationPolicy.reasonExplicitChat,
      );
    } catch (error) {
      AppLogger.instance.w(
        '显式新对话前置线索沉淀失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    final PartnerSessionWindowSession? session = _windowSessionGetter();
    if (session != null) {
      session.generationState.consumeActiveBridgeText();
      session.generationState.rotate(
        reason: SessionRotationPolicy.reasonExplicitChat,
      );
      _generationSeq = session.generationState.generationNumber;
      session.rotationState = const SessionRotationPolicy().beginNew(
        current: session.rotationState,
        now: now,
        reasonCode: SessionRotationPolicy.reasonExplicitChat,
      );
      await session.resetCompressionForGeneration(
        nextStartSeq: seqWatermark.value,
        wipeAllInDb: false,
        now: now,
      );
    } else {
      _generationSeq += 1;
    }
    inputsReader.clearInputsLedger();
    if (bridgeStore != null) {
      try {
        await bridgeStore!.clearAllUncleared(personaKey, now);
      } catch (error) {
        // 清桥只是换代收尾，失败不阻断换代，但必须留下类型名供定位。
        AppLogger.instance.w(
          'bridge-clear-failed type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
  }

  /// 轮次入口评估边界 3（遗忘/纠偏失效）与边界 1（跨自然日静默换代）。
  Future<void> prepareForTurn({
    required PartnerSessionWindowSession winSession,
    required DateTime now,
  }) async {
    // 边界 3：遗忘或关键纠偏标记失效，下一轮入口静默切代并重置去重台账。
    if (winSession.generationState.consumeInvalidationAndRotate()) {
      _generationSeq = winSession.generationState.generationNumber;
      inputsReader.clearInputsLedger();
      winSession.rotationState = const SessionRotationPolicy().beginNew(
        current: winSession.rotationState,
        now: now,
        reasonCode: SessionRotationPolicy.reasonForgetInvalidation,
      );
      if (bridgeStore != null) {
        try {
          await bridgeStore!.clearAllUncleared(personaKey, now);
        } catch (error) {
          // 纠偏换代清桥失败也放行，只记类型名。
          AppLogger.instance.w(
            'bridge-clear-failed type=${error.runtimeType}',
            tag: LogTag.router,
          );
        }
      }
      await winSession.resetCompressionForGeneration(
        nextStartSeq: seqWatermark.value,
        wipeAllInDb: true,
        now: now,
      );
    }
    // 边界 1：跨自然日且静默 >= 4 小时且无未结事项，沉淀线索并生成跨代桥。
    final SessionState? prevState = winSession.rotationState;
    if (prevState == null) return;

    bool openItems = prevState.hasOpenItems;
    if (openItemsReader != null) {
      try {
        openItems = await openItemsReader!();
      } catch (error) {
        // 读失败保留上一状态值，不把未知当成「无未结」而误换代。
        AppLogger.instance.w(
          'open-items-read-failed type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    final SessionState evaluatedState = SessionState(
      sessionId: prevState.sessionId,
      generation: winSession.generationState.generationNumber,
      lastActivityAt: prevState.lastActivityAt,
      openAskCount: openItems ? 1 : 0,
      runningWorkerCount: prevState.runningWorkerCount,
      unreadReportCount: prevState.unreadReportCount,
      activeArchiveId: prevState.activeArchiveId,
    );
    final RotationOutcome rotationOutcome = const SessionRotationPolicy()
        .decide(current: evaluatedState, now: now);
    if (!rotationOutcome.isNewSession) return;

    try {
      await beforeGenerationRotate?.call(rotationOutcome.reasonCode);
    } catch (error) {
      AppLogger.instance.w(
        '跨日换代前置线索沉淀失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    if (rotationOutcome.generatesBridge) {
      final String rawBridge =
          bridgeGenerator?.call(window, rotationOutcome.reasonCode) ??
          defaultBridgeSummary(window);
      final String clamped = GenerationBridge.clampBridgeText(rawBridge);
      if (clamped.isNotEmpty) {
        winSession.generationState.setActiveBridgeText(clamped);
        if (bridgeStore != null) {
          try {
            await bridgeStore!.save(
              personaKey,
              GenerationBridge(
                generationId: winSession.generationState.generationNumber + 1,
                bridgeText: clamped,
                sourceKind: GenerationBridgeKind.dailyBoundary,
                createdAt: now,
              ),
            );
          } catch (error) {
            // 桥已写进内存态，落盘失败只影响下次冷启读回，先记类型名。
            AppLogger.instance.w(
              'bridge-save-failed type=${error.runtimeType}',
              tag: LogTag.router,
            );
          }
        }
      }
    }
    winSession.generationState.rotate(reason: rotationOutcome.reasonCode);
    _generationSeq = winSession.generationState.generationNumber;
    inputsReader.clearInputsLedger();
    winSession.rotationState = rotationOutcome.state;
    await winSession.resetCompressionForGeneration(
      nextStartSeq: seqWatermark.value,
      wipeAllInDb: false,
      now: now,
    );
  }

  /// 消费内存态或从持久存储回读当前代际的延续桥，并在消费后标记已清。
  Future<String?> consumeOrLoadTurnBridge({
    required PartnerSessionWindowSession? winSession,
    required DateTime now,
  }) async {
    String? turnBridge = winSession?.generationState.consumeActiveBridgeText();
    if (turnBridge == null && winSession != null && bridgeStore != null) {
      try {
        final GenerationBridge? persisted = await bridgeStore!
            .latestActiveForGeneration(
              personaKey,
              winSession.generationState.generationNumber,
            );
        if (persisted != null && persisted.isActive) {
          turnBridge = persisted.bridgeText;
        }
      } catch (error) {
        // 读回失败就当没有持久桥（本轮少一段承接），只记类型名。
        AppLogger.instance.w(
          'bridge-readback-failed type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    if (turnBridge != null && winSession != null && bridgeStore != null) {
      try {
        await bridgeStore!.markCleared(
          personaKey,
          winSession.generationState.generationNumber,
          now,
        );
      } catch (error) {
        // 标记已清失败会让同一桥下次再注入一次，不阻断本轮但须留痕。
        AppLogger.instance.w(
          'bridge-mark-cleared-failed type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    return turnBridge;
  }

  /// 边界 4：本轮触发归档后的换代同步、极端水位延续桥保存与压缩状态重置。
  Future<void> handleArchiveTriggered({
    required PartnerSessionWindowSession? winSession,
    required bool usageIsRealSample,
    required DateTime now,
  }) async {
    _generationSeq =
        _windowSessionGetter()?.generationState.generationNumber ??
        (_generationSeq + 1);
    inputsReader.clearInputsLedger();
    if (winSession == null) return;

    if (usageIsRealSample) {
      final String rawExtremeBridge =
          bridgeGenerator?.call(
            window,
            SessionRotationPolicy.reasonForcedBoundary,
          ) ??
          defaultBridgeSummary(window);
      final String clampedBridge = GenerationBridge.clampBridgeText(
        rawExtremeBridge,
      );
      if (clampedBridge.isNotEmpty) {
        winSession.generationState.setActiveBridgeText(clampedBridge);
        if (bridgeStore != null) {
          try {
            await bridgeStore!.save(
              personaKey,
              GenerationBridge(
                generationId: winSession.generationState.generationNumber,
                bridgeText: clampedBridge,
                sourceKind: GenerationBridgeKind.extreme95,
                createdAt: now,
              ),
            );
          } catch (error) {
            // extreme95 桥同理：内存态已生效，落盘失败只影响冷启读回。
            AppLogger.instance.w(
              'bridge-save-failed type=${error.runtimeType}',
              tag: LogTag.router,
            );
          }
        }
      }
    }
    await winSession.resetCompressionForGeneration(
      nextStartSeq: seqWatermark.value,
      wipeAllInDb: false,
      now: now,
    );
  }

  /// 缺省跨代桥摘要生成（摘取最近最多两句用户/伙伴发言）。
  static String defaultBridgeSummary(SessionWindow window) {
    final List<String> snippets = <String>[];
    for (int i = window.entries.length - 1; i >= 0; i--) {
      final SessionEntry e = window.entries[i];
      if (e.kind != SessionEntryKind.user &&
          e.kind != SessionEntryKind.assistant) {
        continue;
      }
      final String line = e.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (line.isEmpty) continue;
      final String roleLabel = e.kind == SessionEntryKind.user ? '用户' : '伙伴';
      snippets.insert(
        0,
        '$roleLabel：${line.length > 50 ? '${line.substring(0, 49)}…' : line}',
      );
      if (snippets.length >= 2) break;
    }
    if (snippets.isEmpty) return '';
    return GenerationBridge.clampBridgeText('上一轮延续：${snippets.join('；')}');
  }
}
