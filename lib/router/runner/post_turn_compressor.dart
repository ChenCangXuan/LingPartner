/// 回合后自动压缩调度、执行、flush 与会话水位回写协作者。
library;

import 'dart:async';

import '../../core/logging/app_logger.dart';
import '../../data/session_history_store.dart';
import '../acp_kernel/acp_kernel.dart';
import '../budget.dart';
import '../model_client.dart';
import '../router_assembler.dart';
import '../session_window_session.dart';

/// 管理回合后低水位异步压缩与发模前硬紧急线确定性压缩。
class PostTurnCompressionCoordinator {
  PostTurnCompressionCoordinator({
    required this.enablePostTurnAutoCompression,
    this.autoCompressSummarizer,
    this.autoCompressor,
    this.productionAssembly,
    this.sessionHistoryStore,
    this.onRangeCompressed,
  });

  final bool enablePostTurnAutoCompression;
  final AcpSummaryGenerator? autoCompressSummarizer;
  final PostTurnAutoCompressor? autoCompressor;
  final RouterAssembly? productionAssembly;
  final PartnerSessionHistoryStore? sessionHistoryStore;
  final Future<void> Function(int startSeq, int endSeq)? onRangeCompressed;

  /// 正在后台执行的回合后自动压缩任务（下一轮组装历史前等待其落定防并发踩踏）。
  Future<PostTurnAutoCompressResult?>? _inFlightAutoCompress;

  /// 最近一次回合后自动压缩执行结果（供诊断与单测观测）。
  PostTurnAutoCompressResult? _lastAutoCompressResult;
  PostTurnAutoCompressResult? get lastAutoCompressResult =>
      _lastAutoCompressResult;

  /// 等待当前在途的后台回合后自动压缩完成（无在途任务时立刻返回最近结果）。
  Future<PostTurnAutoCompressResult?> flushPostTurnCompression() async {
    final Future<PostTurnAutoCompressResult?>? pending = _inFlightAutoCompress;
    if (pending != null) {
      return await pending;
    }
    return _lastAutoCompressResult;
  }

  /// 新轮次投影历史前等待在途自动压缩落定，吞掉异常避免阻断主对话。
  Future<void> waitIfInFlight() async {
    final Future<PostTurnAutoCompressResult?>? pendingAuto =
        _inFlightAutoCompress;
    if (pendingAuto != null) {
      try {
        await pendingAuto;
      } catch (_) {}
    }
  }

  /// 单轮开始前若活跃原文已触及硬紧急线，直接按真实消息对象确定性收敛。
  Future<void> maybeRunEmergencyCompression({
    required PartnerSessionWindowSession winSession,
    required DateTime now,
  }) async {
    if (!enablePostTurnAutoCompression) return;
    if (!winSession.needsEmergencyDeterministicCompression(
      contextWindow: winSession.lastEffectiveWindow,
    )) {
      return;
    }
    final ModelUsage prevUsage = winSession.lastModelUsage;
    final int? observedPeak = prevUsage.isRealSample
        ? (winSession.lastUsedTokens > prevUsage.promptTokens
              ? winSession.lastUsedTokens
              : prevUsage.promptTokens)
        : null;
    await runPostTurnAutoCompress(
      winSession: winSession,
      occupancy: prevUsage,
      systemPromptTokens: 0,
      now: now,
      observedRealPromptTokensOverride: observedPeak,
    );
  }

  /// 在回合结算后异步发起低水位自动压缩（绝不阻塞当前向用户返回回复）。
  void schedulePostTurnAutoCompress({
    required PartnerSessionWindowSession winSession,
    required ModelUsage occupancy,
    required int systemPromptTokens,
    required DateTime now,
  }) {
    if (!enablePostTurnAutoCompression) return;
    final Future<PostTurnAutoCompressResult?>? previous = _inFlightAutoCompress;
    final Future<PostTurnAutoCompressResult?> task = () async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      return runPostTurnAutoCompress(
        winSession: winSession,
        occupancy: occupancy,
        systemPromptTokens: systemPromptTokens,
        now: now,
      );
    }();
    _inFlightAutoCompress = task;
    unawaited(
      task.whenComplete(() {
        if (identical(_inFlightAutoCompress, task)) {
          _inFlightAutoCompress = null;
        }
      }),
    );
  }

  /// 执行一次自动压缩并在代际未变更时回写 ACP 状态、水位与压缩通知钩子。
  Future<PostTurnAutoCompressResult?> runPostTurnAutoCompress({
    required PartnerSessionWindowSession winSession,
    required ModelUsage occupancy,
    required int systemPromptTokens,
    required DateTime now,
    int? observedRealPromptTokensOverride,
  }) async {
    final int startGeneration = winSession.generationState.generationNumber;
    try {
      final PostTurnAutoCompressor compressor =
          autoCompressor ??
          PostTurnAutoCompressor(
            config: AcpConfig(contextWindow: winSession.lastEffectiveWindow),
            countTokens: TokenEstimator.estimate,
            summarizer:
                autoCompressSummarizer ?? productionAssembly?.summaryGenerator,
          );
      final List<AcpMessage> visible = winSession.projectVisibleAcpMessages();
      if (visible.isEmpty) return null;
      final bool Function(int startSeq, int endSeq)? backupCheck =
          winSession.backupPort != null
              ? winSession.backupPort!.hasFullCopy
              : (sessionHistoryStore != null ? (_, _) => false : null);

      final PostTurnAutoCompressResult outcome = await compressor.run(
        visibleMessages: visible,
        state: winSession.acpState,
        usage: AcpUsage(
          isRealSample: occupancy.isRealSample,
          promptTokens: occupancy.promptTokens,
          completionTokens: occupancy.completionTokens,
        ),
        estimateOnlyRounds: winSession.estimateOnlyRounds,
        observedRealPromptTokens:
            observedRealPromptTokensOverride ??
            (occupancy.isRealSample ? occupancy.promptTokens : null),
        systemPromptTokens: systemPromptTokens,
        hasFullBackup: backupCheck,
      );
      _lastAutoCompressResult = outcome;

      // 后台摘要期间若发生换代/遗忘，放弃本次旧代际落块，避免污染新代际工作台。
      if (winSession.generationState.generationNumber != startGeneration) {
        return outcome;
      }

      if (outcome.compressed) {
        winSession.acpState = outcome.state;
        if (winSession.lastUsedTokens > 0 && outcome.netFreedTokens > 0) {
          winSession.lastUsedTokens =
              winSession.lastUsedTokens > outcome.netFreedTokens
                  ? winSession.lastUsedTokens - outcome.netFreedTokens
                  : 0;
        }
        await winSession.persistAcpState(now: now);
        AppLogger.instance.i(
          'post-turn-auto-compress reason=${outcome.reason} '
          'rawBefore=${outcome.activeRawTokensBefore} '
          'rawAfter=${outcome.activeRawTokensAfter} '
          'freed=${outcome.netFreedTokens} '
          'tier1=${outcome.createdTier1Block?.blockId ?? 'none'} '
          'tier1Count=${outcome.createdTier1Blocks.length} '
          'tier2=${outcome.createdTier2Block?.blockId ?? 'none'} '
          'tier2Count=${outcome.createdTier2Blocks.length} '
          'fallback=${outcome.usedFallbackSummary}',
          tag: LogTag.router,
        );
        final int? startSeq = outcome.compressedStartSeq;
        final int? endSeq = outcome.compressedEndSeq;
        if (startSeq != null && endSeq != null && endSeq >= startSeq) {
          final Future<void> Function(int, int)? hook =
              onRangeCompressed ?? winSession.onRangeCompressed;
          if (hook != null) {
            try {
              await hook(startSeq, endSeq);
            } catch (error) {
              AppLogger.instance.w(
                'post-turn-compress-hook-failed type=${error.runtimeType}',
                tag: LogTag.router,
              );
            }
          }
        }
      }
      return outcome;
    } catch (error) {
      AppLogger.instance.w(
        'post-turn-auto-compress-failed type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return null;
    }
  }
}
