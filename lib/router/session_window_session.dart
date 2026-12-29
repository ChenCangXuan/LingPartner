/// 会话窗口在进程内的唯一持有者（契约 `04` §4.7.9）。
///
/// 轻量层与伙伴会话页共用模块级单例 [partnerSessionWindowCache]，首次装载后复用同一实例；
/// 写库经 [GuardedSessionHistoryStore] 守门，未完成回填时拒绝从 1 起号覆写历史。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../data/db/acp_compression_store.dart';
import '../data/db/databases.dart';
import '../data/session_history_store.dart';
import '../services/file_library/chat_attachment_io.dart'
    show readReplayImageBytes;
import '../worker/session_backup_port.dart';
import 'acp_kernel/acp_kernel.dart';
import 'acp_kernel/acp_search.dart' as acp_search;
import 'budget.dart';
import 'model_client.dart';
import 'router_service.dart';
import 'session_entry_json.dart';
import 'session_registry.dart';
import 'session_rotation.dart';
import 'session_window.dart';
import 'session_window_rehydrate.dart';
import 'tools/context_tools.dart';
import 'tools/domain_ports.dart';

part 'session_write_back.dart';

/// 历史轮（距今超过最近 2 轮）单个工具调用参数或工具返回正文的最大投影字符数。
///
/// 超过此阈值仅在只读投影层缩略为头尾摘要；磁盘 `session_history` 原始行 100% 保留，
/// 随时可经 `search_context` / `decompress` 按 `seq` 无损展开。
const int kHistoricalToolPayloadMaxChars = 1200;
const int _kHistoricalToolPreviewHeadChars = 450;
const int _kHistoricalToolPreviewTailChars = 350;

/// 一个会话的窗口持有物：窗口 + 备份口 + 写库口。
class PartnerSessionWindowSession {
  PartnerSessionWindowSession({
    required this.sessionId,
    required this.window,
    String? personaKey,
    this.backupPort,
    this.historyStore,
  }) : personaKey = personaKey ?? personaKeyOfSessionId(sessionId) {
    if (sessionId.trim().isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', '会话窗口必须有确切会话来源');
    }
    // 按**对象身份**登记：装配层交出的是同一个 `SessionWindow` 实例，
    // runner 只拿得到窗口（`main.dart` 与伙伴会话页都是这样构造 runner 的），
    // 靠这条索引才找得回它所属的持有物，从而共用待重试表与库里最大事件号。
    _sessionsByWindow[window] = this;
  }

  /// 会话 id（伙伴主对话是 `partner-main`）。
  final String sessionId;

  /// 这个会话的窗口。**进程内唯一**，折叠改的就是它。
  final SessionWindow window;

  /// 这个会话归属的人格键。
  ///
  /// 伙伴域按人格分键：压缩态（`acp_compression_state`）与代际桥
  /// （`generation_bridge_state`）都按它隔离，两个人格互不覆盖。
  final String personaKey;

  /// 从会话 id 反推人格键。
  ///
  /// 伙伴主对话的会话 id 由 [PartnerSessionIds.mainConversationFor] 生成：
  /// 默认人格是 `partner-main`，其他人格是 `partner-main-<personaKey>`。
  /// 会话窗口自身没有别的人格来源，所以调用方没显式给键时按这条约定反推。
  static String personaKeyOfSessionId(String sessionId) {
    final String prefix = '${PartnerSessionIds.mainConversation}-';
    if (sessionId.startsWith(prefix)) {
      final String suffix = sessionId.substring(prefix.length);
      if (suffix.isNotEmpty) return suffix;
    }
    return PartnerPersonaKeys.dafeiyu;
  }

  /// 备份口（`hasFullCopy` 的答案来自它）；表未就绪时为 null。
  SessionHistoryBackupPort? backupPort;

  /// 写库口；表未就绪时为 null。
  PartnerSessionHistoryStore? historyStore;

  /// 写回链路的进程内状态（待重试条目 / 已写行键 / 库里已有行键缓存）。
  ///
  /// **跨 runner 实例存活**：轻量层入口每提交新建一个 runner，这张表跟着窗口
  /// 持有物走，写失败的行下一轮还有人来补（见 [SessionWriteBackState]）。
  final SessionWriteBackState writeBack = SessionWriteBackState();

  /// 跨轮长驻的代际与人格冻结状态（V1.3-W5b / W6b 准入前提）。
  final GenerationState generationState = GenerationState();

  /// 方案 A 会话轮换状态（记录上次真实活动时间与未结事项计数）。
  SessionState? rotationState;

  /// 当前代际的改造版 `acp-kernel` 工作上下文状态（`V1.3-W6b`）。
  AcpState acpState = AcpState();

  /// 当前代际起始事件水位（`seq <= generationStartSeq` 属前序代际，不进新代际历史流）。
  int generationStartSeq = 0;

  /// 当前正在跑的那一轮用户句 `seq`（投影历史时排除它，避免与尾条 `turn.userText` 重复）。
  int? activeTurnExcludeSeq;

  /// 按 `seq` 索引的用户附件持久化摘要。
  final Map<int, List<PersistedChatAttachment>> userAttachmentsBySeq =
      <int, List<PersistedChatAttachment>>{};
  void noteUserAttachments(int seq, List<PersistedChatAttachment> items) {
    if (seq <= 0 || items.isEmpty) return;
    userAttachmentsBySeq[seq] = List<PersistedChatAttachment>.unmodifiable(
      items.map((item) => item.withoutSubmission()),
    );
  }

  /// `acp_compression_state` 持久化存储；表未就绪时为 null。
  AcpCompressionStore? acpStore;

  /// 最近一次真实/估算模型用量与前缀稳定性快照（供 `acp_status` 读取）。
  ModelUsage lastModelUsage = const ModelUsage.zero();
  int lastEffectiveWindow = ContractDefaults.contextWindow;
  int lastUsedTokens = 0;
  bool prefixHashStable = true;

  /// 连续缺失服务端真实 usage 的轮数；达 [kMaxEstimateHoldRounds] 时晋升本地估算。
  int _estimateOnlyRounds = 0;

  int get estimateOnlyRounds => _estimateOnlyRounds;

  /// 是否已因连续缺真实 usage 达到 [kMaxEstimateHoldRounds] 而晋升本地估算。
  bool get isEstimatePromoted => _estimateOnlyRounds >= kMaxEstimateHoldRounds;

  /// 记录本轮模型用量样本并推进或重置缺失真实 usage 计数器（契约 `04` §4.7.1）。
  void recordTurnUsage(ModelUsage usage, {required int effectiveUsedTokens}) {
    lastModelUsage = usage;
    lastUsedTokens = effectiveUsedTokens;
    if (usage.isRealSample && usage.totalTokens > 0) {
      _estimateOnlyRounds = 0;
    } else {
      _estimateOnlyRounds += 1;
    }
  }

  /// 触发压缩后通知外部线索抽取器的可选回调。
  Future<void> Function(int startSeq, int endSeq)? onRangeCompressed;

  /// 渲染带三行免责头的统一用户态工作摘要块正文（契约 `04` §4.7.2）。
  static String renderCompressedBlockBody(AcpBlock block) {
    int? seqStart;
    int? seqEnd;
    for (final String msgId in block.effectiveMessageIds) {
      final int? seq = _parseEntrySeq(msgId);
      if (seq == null) continue;
      if (seqStart == null || seq < seqStart) seqStart = seq;
      if (seqEnd == null || seq > seqEnd) seqEnd = seq;
    }
    return renderCompressedBlockEnvelope(
      block,
      seqStart: seqStart,
      seqEnd: seqEnd,
    );
  }

  /// 当前代际尚未被 `digest` 替代的原始会话条目 → `AcpMessage` 流。
  List<AcpMessage> buildRawGenerationAcpMessages() {
    final int? excludeFromSeq = activeTurnExcludeSeq;
    final List<SessionEntry> entries = window.entries
        .where(
          (SessionEntry e) =>
              e.seq > generationStartSeq &&
              (excludeFromSeq == null || e.seq < excludeFromSeq) &&
              e.kind != SessionEntryKind.digest,
        )
        .toList(growable: false);
    final List<AcpMessage> out = <AcpMessage>[];
    String? pendingCallId;
    String? pendingCallName;
    for (final SessionEntry entry in entries) {
      final String id = 'entry:${entry.seq}';
      switch (entry.kind) {
        case SessionEntryKind.user:
          pendingCallId = null;
          pendingCallName = null;
          out.add(
            AcpMessage(
              id: id,
              kind: AcpMessageKind.user,
              text: entry.text,
              ledgerSeq: entry.seq,
            ),
          );
        // 过程正文与终态结论在模型上下文里都是「伙伴说过的话」：回放成同一种
        // 消息，模型才看得见自己上一轮中途说过什么（W4 问题 C）。
        case SessionEntryKind.assistant:
        case SessionEntryKind.intermediate:
          pendingCallId = null;
          pendingCallName = null;
          out.add(
            AcpMessage(
              id: id,
              kind: AcpMessageKind.assistant,
              text: entry.text,
              ledgerSeq: entry.seq,
            ),
          );
        case SessionEntryKind.toolCall:
          final ({String name, String argumentsJson}) parsed = _splitToolCall(
            entry.text,
          );
          final String callId = 'hist_tc_${entry.seq}';
          pendingCallId = callId;
          pendingCallName = parsed.name;
          out.add(
            AcpMessage(
              id: id,
              kind: AcpMessageKind.toolCall,
              text: entry.text,
              toolCallId: callId,
              toolName: parsed.name,
              ledgerSeq: entry.seq,
            ),
          );
        case SessionEntryKind.toolResult:
          final String? linkedId = pendingCallId;
          final String? linkedName = pendingCallName;
          pendingCallId = null;
          pendingCallName = null;
          out.add(
            AcpMessage(
              id: id,
              kind: AcpMessageKind.toolResult,
              text: entry.text,
              toolCallId: linkedId,
              toolName: linkedName,
              ledgerSeq: entry.seq,
            ),
          );
        default:
          pendingCallId = null;
          pendingCallName = null;
          out.add(
            AcpMessage(
              id: id,
              kind: AcpMessageKind.system,
              text: entry.text,
              ledgerSeq: entry.seq,
            ),
          );
      }
    }
    return out;
  }

  /// 通过当前 `acpState` 投影出可见消息并锁定 `mNNNNN` 标签与 `tokenSnapshot`。
  List<AcpMessage> projectVisibleAcpMessages() {
    final List<AcpMessage> rawMessages = buildRawGenerationAcpMessages();
    if (rawMessages.isEmpty) return const <AcpMessage>[];

    final Map<String, AcpBlock> activeCoverByMsgId = <String, AcpBlock>{};
    for (final AcpBlock block in acpState.blocks) {
      if (!block.active) continue;
      for (final String msgId in block.effectiveMessageIds) {
        activeCoverByMsgId[msgId] = block;
      }
    }

    final List<AcpMessage> visible = <AcpMessage>[];
    final Set<String> emittedBlockIds = <String>{};
    for (final AcpMessage msg in rawMessages) {
      final AcpBlock? covering = activeCoverByMsgId[msg.id];
      if (covering != null) {
        if (emittedBlockIds.add(covering.blockId)) {
          visible.add(
            AcpMessage(
              id: summaryMessageId(covering.blockId),
              kind: AcpMessageKind.user,
              text: renderCompressedBlockBody(covering),
            ),
          );
        }
        continue;
      }
      visible.add(msg);
    }

    final AcpSyncResult synced = syncBlocks(visible, acpState);
    final AcpRenderResult rendered = renderVisibleRefs(
      messages: visible,
      state: synced.state,
      countTokens: TokenEstimator.estimate,
    );
    acpState = rendered.state;
    return rendered.messages;
  }

  /// 将当前代际的可见历史投影成可直传给模型的 `ModelMessage` 列表（`W6b`）。
  List<ModelMessage> buildHistoryModelMessages() {
    final List<AcpMessage> visible = projectVisibleAcpMessages();
    if (visible.isEmpty) return const <ModelMessage>[];

    final Map<int, String> rawTextBySeq = <int, String>{
      for (final SessionEntry e in window.entries) e.seq: e.text,
    };
    final int recentTwoTurnStart = _recentTwoTurnStartIndex(visible);
    final List<ModelMessage> out = <ModelMessage>[];
    final Set<String> emittedToolCallIds = <String>{};
    for (int i = 0; i < visible.length; i++) {
      final AcpMessage m = visible[i];
      if (isSummaryMessageId(m.id)) {
        // 历史摘要块统一走用户态信封，严禁在消息数组中途发出 role: "system"（契约 04 §4.7.2）。
        out.add(ModelMessage.user(m.text));
        continue;
      }
      // 引用标签只服务于 ACP 压缩核的区间定位，**不进模型看到的正文**：
      // 以前把它拼在每条消息前面，模型会把「m00119 19:38:00」当成对话文字
      // 原样抄进回复（用户实测）。压缩需要区间时由工作台提示单独给出引用，
      // 那里是工具调用语境，不会被当成正文学习。
      final String body = _stripLeadingRefPrefix(m.text);
      switch (m.kind) {
        case AcpMessageKind.user:
          // 读图口子由 services 层实现：Router 不碰 `dart:io`（RW-2）。
          out.add(
            buildHistoricalUserMessageWithAttachments(
              body: body,
              attachments: m.ledgerSeq == null
                  ? null
                  : userAttachmentsBySeq[m.ledgerSeq!],
              includeInlineImages: i >= recentTwoTurnStart,
              readImageBytes: readReplayImageBytes,
            ),
          );
        case AcpMessageKind.assistant:
          final String projected = i < recentTwoTurnStart
              ? sanitizeHistoricalAssistantProjection(body)
              : body;
          out.add(ModelMessage.assistant(projected));
        case AcpMessageKind.toolCall:
          final String? callId = m.toolCallId;
          final bool hasPairedResult =
              callId != null &&
              i + 1 < visible.length &&
              visible[i + 1].kind == AcpMessageKind.toolResult &&
              visible[i + 1].toolCallId == callId;
          if (hasPairedResult) {
            final String rawCallText = m.ledgerSeq != null
                ? (rawTextBySeq[m.ledgerSeq!] ?? m.text)
                : _stripLeadingRefPrefix(m.text);
            final ({String name, String argumentsJson}) parsed = _splitToolCall(
              rawCallText,
            );
            final String projectedArgs = i < recentTwoTurnStart
                ? slimHistoricalToolCallArgumentsJson(
                    parsed.argumentsJson,
                    toolName: parsed.name,
                    ledgerSeq: m.ledgerSeq,
                  )
                : parsed.argumentsJson;
            emittedToolCallIds.add(callId);
            out.add(
              ModelMessage.assistant(
                '',
                toolCalls: <ModelToolCall>[
                  ModelToolCall(
                    id: callId,
                    name: parsed.name,
                    argumentsJson: projectedArgs,
                  ),
                ],
              ),
            );
          } else {
            final String projectedCall = i < recentTwoTurnStart
                ? slimHistoricalToolResultProjection(
                    body,
                    ledgerSeq: m.ledgerSeq,
                  )
                : body;
            out.add(ModelMessage.assistant(projectedCall));
          }
        case AcpMessageKind.toolResult:
          final String projectedResult = i < recentTwoTurnStart
              ? slimHistoricalToolResultProjection(body, ledgerSeq: m.ledgerSeq)
              : body;
          final String? callId = m.toolCallId;
          if (callId != null && emittedToolCallIds.contains(callId)) {
            out.add(ModelMessage.tool(callId, projectedResult));
          } else {
            out.add(ModelMessage.user(projectedResult));
          }
        default:
          // 历史流中途严禁插入 system 角色，统一降级为用户态条目以保持前缀与角色交替稳定。
          out.add(ModelMessage.user(body));
      }
    }
    return out;
  }

  /// 计算当前窗口的真实硬紧急收敛阈值（tokens）。
  ///
  /// 128k 窗口严格锁定 `kActiveHardEmergencyTokens`（64,000），不再因 `tier2TokenLimit`
  /// 拖累误降为 28,000；小窗口受 `usableWindow * 0.85` 封顶保护。
  int computeEmergencyThreshold({int? contextWindow}) {
    final AcpConfig cfg = AcpConfig(
      contextWindow: contextWindow ?? lastEffectiveWindow,
    );
    final int windowCap = (cfg.usableWindow * 0.85).round();
    return math.min(cfg.activeHardEmergencyTokens, windowCap);
  }

  /// 判断当前活跃未压缩上下文是否已触及硬紧急收敛线，需要由确定性 [PostTurnAutoCompressor]
  /// 在回合前按真实消息对象立即执行压缩（绝不依赖前台模型盲猜 `mNNNNN` 编号）。
  bool needsEmergencyDeterministicCompression({int? contextWindow}) {
    final List<AcpMessage> visible = projectVisibleAcpMessages();
    if (visible.isEmpty) return false;
    final AcpConfig cfg = AcpConfig(
      contextWindow: contextWindow ?? lastEffectiveWindow,
    );
    int estimatedRawTokens = 0;
    for (final AcpMessage m in visible) {
      if (isSummaryMessageId(m.id)) continue;
      if (cfg.nonCompressibleKinds.contains(m.kind)) continue;
      estimatedRawTokens += TokenEstimator.estimate(m.text);
    }
    if (estimatedRawTokens <= 0) return false;
    final int emergencyThreshold = computeEmergencyThreshold(
      contextWindow: contextWindow,
    );
    if (estimatedRawTokens >= emergencyThreshold) {
      return true;
    }
    final bool hasReal = lastModelUsage.isRealSample && lastUsedTokens > 0;
    if (hasReal && lastUsedTokens >= emergencyThreshold) {
      return true;
    }
    return false;
  }

  /// 前台盲编号压缩催促已永久废止，恒返回 `null`（W3 裁定四）。
  ///
  /// 模型可见历史流已剥离 `mNNNNN` 前缀，前台催促模型猜编号调 `compress` 会导致错盖早期摘要；
  /// 日常 28k 与应急 64k 收敛 100% 交由确定性 [PostTurnAutoCompressor] 按真实消息对象执行，
  /// T15 工具继续保留供伙伴按需显式检索与展开原文。
  String? buildCompressionNudgePrompt({int? contextWindow}) => null;

  /// 将当前代际压缩态编码为数据库快照。
  AcpStoredGenerationState toStoredAcpState() {
    final List<AcpStoredBlock> storedBlocks = <AcpStoredBlock>[];
    for (final AcpBlock block in acpState.blocks) {
      int seqStart = generationStartSeq + 1;
      int seqEnd = seqStart;
      final List<int> seqs = <int>[
        for (final String msgId in block.effectiveMessageIds)
          if (_parseEntrySeq(msgId) case final int seq) seq,
      ];
      if (seqs.isNotEmpty) {
        seqs.sort();
        seqStart = seqs.first;
        seqEnd = seqs.last;
      }
      storedBlocks.add(
        AcpStoredBlock(
          generationId: generationState.generationNumber,
          blockId: block.blockId,
          sessionId: sessionId,
          seqStart: seqStart,
          seqEnd: seqEnd,
          compressedBody: renderCompressedBlockBody(block),
          tier: block.tier,
          topic: block.topic,
          active: block.active,
          retired: block.retired,
          expanded: block.expanded,
          compressedTokens: block.compressedTokens,
          directMessageIds: List<String>.of(block.directMessageIds),
          effectiveMessageIds: List<String>.of(block.effectiveMessageIds),
          directBlockIds: List<String>.of(block.directBlockIds),
          previousSummary: block.summary,
        ),
      );
    }
    return AcpStoredGenerationState(
      generationId: generationState.generationNumber,
      sessionId: sessionId,
      generationStartSeq: generationStartSeq,
      nextBlockId: acpState.nextBlockId,
      nextRefIndex: acpState.nextRefIndex,
      byRaw: Map<String, String>.of(acpState.refs.byRaw),
      byRef: Map<String, String>.of(acpState.refs.byRef),
      tokenSnapshot: Map<String, int>.of(acpState.tokenSnapshot),
      blocks: storedBlocks,
    );
  }

  /// 从数据库持久化行无损恢复工作态（供冷重启恢复使用）。
  void restoreAcpFromStored(AcpStoredGenerationState stored) {
    generationStartSeq = stored.generationStartSeq;
    while (generationState.generationNumber < stored.generationId) {
      generationState.rotate(reason: 'cold-restart-restore');
    }
    acpState = AcpState(
      blocks: <AcpBlock>[
        for (final AcpStoredBlock row in stored.blocks)
          AcpBlock(
            blockId: row.blockId,
            tier: row.tier,
            summary:
                row.previousSummary ??
                _extractRawSummary(
                  row.compressedBody,
                  blockId: row.blockId,
                  topic: row.topic,
                ),
            directMessageIds: List<String>.of(row.directMessageIds),
            effectiveMessageIds: List<String>.of(row.effectiveMessageIds),
            directBlockIds: List<String>.of(row.directBlockIds),
            topic: row.topic,
            active: row.active,
            retired: row.retired,
            expanded: row.expanded,
            compressedTokens: row.compressedTokens,
          ),
      ],
      refs: AcpRefMap(byRaw: stored.byRaw, byRef: stored.byRef),
      tokenSnapshot: Map<String, int>.of(stored.tokenSnapshot),
      nextBlockId: stored.nextBlockId,
      nextRefIndex: stored.nextRefIndex,
    );
  }

  /// 落盘当前代际压缩态；未绑数据库时不抛错。
  Future<void> persistAcpState({DateTime? now}) async {
    final AcpCompressionStore? store = acpStore;
    if (store == null) return;
    await store.saveGeneration(personaKey, toStoredAcpState(), now: now);
  }

  /// 换代或遗忘时清理当前代际工作台（防跨代摘要泄漏与被遗忘记忆复活）。
  Future<void> resetCompressionForGeneration({
    required int nextStartSeq,
    bool wipeAllInDb = false,
    DateTime? now,
  }) async {
    generationStartSeq = nextStartSeq;
    acpState = AcpState();
    lastModelUsage = const ModelUsage.zero();
    lastUsedTokens = 0;
    _estimateOnlyRounds = 0;
    prefixHashStable = true;
    final AcpCompressionStore? store = acpStore;
    if (store == null) return;
    if (wipeAllInDb) {
      // 只清本会话本 人格的块：整库清会把另一个人格的工作台一起抹掉。
      await store.clearForSession(personaKey, sessionId);
    } else {
      await store.saveGeneration(personaKey, toStoredAcpState(), now: now);
    }
  }

  /// 构造直接绑定本会话工作台的 T15 `ContextPort` 实现。
  ContextPort createContextPort({
    int? contextWindow,
    Future<void> Function(int startSeq, int endSeq)? onRangeCompressed,
    DateTime Function()? clock,
  }) => SessionContextPort(
    session: this,
    contextWindow: contextWindow,
    onRangeCompressed: onRangeCompressed,
    clock: clock,
  );

  static ({String name, String argumentsJson}) _splitToolCall(String raw) {
    final String trimmed = raw.trim();
    final int space = trimmed.indexOf(' ');
    if (space <= 0) {
      return (name: trimmed, argumentsJson: '{}');
    }
    final String name = trimmed.substring(0, space).trim();
    final String args = trimmed.substring(space + 1).trim();
    return (name: name, argumentsJson: args.isEmpty ? '{}' : args);
  }

  static int _recentTwoTurnStartIndex(List<AcpMessage> visible) {
    int turnsSeen = 0;
    bool sawAssistant = false;
    for (int i = visible.length - 1; i >= 0; i--) {
      final AcpMessage m = visible[i];
      if (isSummaryMessageId(m.id)) continue;
      if (m.kind == AcpMessageKind.assistant) {
        sawAssistant = true;
      } else if (m.kind == AcpMessageKind.user && sawAssistant) {
        turnsSeen += 1;
        sawAssistant = false;
        if (turnsSeen >= 2) return i;
      }
    }
    // 纯唤醒历史（无 user 条目）兜底：保留最近 2 条 assistant 原样。
    int assistantSeen = 0;
    for (int i = visible.length - 1; i >= 0; i--) {
      final AcpMessage m = visible[i];
      if (isSummaryMessageId(m.id)) continue;
      if (m.kind == AcpMessageKind.assistant) {
        assistantSeen += 1;
        if (assistantSeen >= 2) return i;
      }
    }
    return 0;
  }

  /// 对距今超过 2 轮的旧 `assistant` 历史消息做只读投影去工单化：
  /// 剥离行首 `#` 标题井号与 `**字段**：` 加粗表单标签，绝不改动磁盘原文与气泡。
  static String sanitizeHistoricalAssistantProjection(String text) {
    if (text.isEmpty) return text;
    final RegExp headingPrefix = RegExp(r'^(\s*)#{1,4}\s+');
    final RegExp boldLabel = RegExp(r'^(\s*)\*\*([^*]{1,12})\*\*([:：]\s*)');
    final RegExp bulletBoldLabel = RegExp(
      r'^(\s*[-*]\s+)\*\*([^*]{1,12})\*\*([:：]\s*)',
    );
    final List<String> lines = text.split('\n');
    final List<String> out = <String>[
      for (final String line in lines)
        line
            .replaceFirstMapped(headingPrefix, (Match m) => m.group(1)!)
            .replaceFirstMapped(
              boldLabel,
              (Match m) => '${m.group(1)}${m.group(2)}${m.group(3)}',
            )
            .replaceFirstMapped(
              bulletBoldLabel,
              (Match m) => '${m.group(1)}${m.group(2)}${m.group(3)}',
            ),
    ];
    return out.join('\n');
  }

  /// 对距今超过最近 2 轮的超大工具返回正文做只读头尾摘要投影，原文 100% 留存在 `session_history`。
  static String slimHistoricalToolResultProjection(
    String body, {
    int? ledgerSeq,
  }) {
    if (body.length <= kHistoricalToolPayloadMaxChars) return body;
    final String head = clampPrefix(body, _kHistoricalToolPreviewHeadChars);
    final String tail = _clampSuffix(body, _kHistoricalToolPreviewTailChars);
    final int omitted = math.max(0, body.length - head.length - tail.length);
    final String seqAnchor = ledgerSeq != null ? 'seq=$ledgerSeq' : '原始历史记录';
    return '$head\n'
        '[...已省略 $omitted 字符，原始完整载荷保留在历史 $seqAnchor，如需查阅全文请用 search_context 或 decompress...]\n'
        '$tail';
  }

  /// 对距今超过最近 2 轮的超大工具调用 `argumentsJson` 做只读瘦身投影，确保产出恒为合法 JSON。
  static String slimHistoricalToolCallArgumentsJson(
    String argumentsJson, {
    required String toolName,
    int? ledgerSeq,
  }) {
    if (argumentsJson.length <= kHistoricalToolPayloadMaxChars) {
      return argumentsJson;
    }
    String encodeWith(int headBudget, int tailBudget) {
      final String head = clampPrefix(argumentsJson, headBudget);
      final String tail = _clampSuffix(argumentsJson, tailBudget);
      final int omitted = math.max(
        0,
        argumentsJson.length - head.length - tail.length,
      );
      return jsonEncode(<String, Object?>{
        '_slimmed': true,
        'tool': toolName,
        'seq': ?ledgerSeq,
        'originalChars': argumentsJson.length,
        'omittedChars': omitted,
        'hint': ledgerSeq != null
            ? '原始完整参数保留在历史 seq=$ledgerSeq，如需查阅全文请用 search_context 或 decompress'
            : '原始完整参数保留在历史记录中，如需查阅全文请用 search_context 或 decompress',
        'previewHead': head,
        'previewTail': tail,
      });
    }

    String encoded = encodeWith(
      _kHistoricalToolPreviewHeadChars,
      _kHistoricalToolPreviewTailChars,
    );
    if (encoded.length >= argumentsJson.length) {
      encoded = encodeWith(220, 160);
    }
    if (encoded.length >= argumentsJson.length) {
      encoded = encodeWith(80, 60);
    }
    return encoded;
  }

  static String _clampSuffix(String text, int maxLength) {
    final String cleaned = scrubLoneSurrogates(text);
    if (cleaned.length <= maxLength) return cleaned;
    int start = cleaned.length - maxLength;
    while (start < cleaned.length) {
      final int code = cleaned.codeUnitAt(start);
      if (code < 0xDC00 || code > 0xDFFF) break;
      start++;
    }
    return cleaned.substring(start);
  }

  static String _stripLeadingRefPrefix(String text) {
    final Match? m = RegExp(r'^m\d{5,7}(?:\s+\d{2}:\d{2}:\d{2})?\s+')
        .firstMatch(text);
    if (m == null) return text;
    return text.substring(m.end);
  }

  static int? _parseEntrySeq(String messageId) {
    if (!messageId.startsWith('entry:')) return null;
    return int.tryParse(messageId.substring('entry:'.length));
  }

  static String _extractRawSummary(
    String compressedBody, {
    required String blockId,
    String? topic,
  }) {
    String body = compressedBody;
    final String disclaimerBlock = kAcpDisclaimerLines.join('\n');
    final String disclaimerWithAntiShorthand = <String>[
      ...kAcpDisclaimerLines,
      kAcpAntiShorthandReminder,
    ].join('\n');
    // 新格式：`[历史对话摘要块 #bN | seq a..b]\n<免责>\n\n[主题：...]\n<正文>`
    final Match? envelopeHeader = RegExp(
      '^\\[历史对话摘要块 #${RegExp.escape(blockId)}(?: \\| seq \\d+\\.\\.\\d+)?\\]\\n',
    ).firstMatch(body);
    if (envelopeHeader != null) {
      body = body.substring(envelopeHeader.end);
      final String afterNewDisclaimer = '$disclaimerWithAntiShorthand\n\n';
      final String afterDisclaimer = '$disclaimerBlock\n\n';
      if (body.startsWith(afterNewDisclaimer)) {
        body = body.substring(afterNewDisclaimer.length);
      } else if (body.startsWith(afterDisclaimer)) {
        body = body.substring(afterDisclaimer.length);
      }
      if (topic != null && topic.trim().isNotEmpty) {
        final String topicPrefix = '主题：${topic.trim()}\n';
        if (body.startsWith(topicPrefix)) {
          body = body.substring(topicPrefix.length);
        }
      }
      return body;
    }
    // 兼容历史旧格式：`<三行免责>\n\n[bN] <topic>\n<正文>`
    final String disclaimerPrefix = '$disclaimerBlock\n\n';
    if (body.startsWith(disclaimerPrefix)) {
      body = body.substring(disclaimerPrefix.length);
    }
    final String headerWithTopic = (topic != null && topic.trim().isNotEmpty)
        ? '[$blockId] ${topic.trim()}\n'
        : '[$blockId]\n';
    if (body.startsWith(headerWithTopic)) {
      body = body.substring(headerWithTopic.length);
    }
    return body;
  }

  /// **库里出现过**的最大事件号（由 `payloadsOf` 的载荷反推，只增不减）。
  ///
  /// 取号水位只看得见窗口：窗口外的行（rehydrate 跳过的坏行、被外层 digest
  /// 吃掉的内层区间）在窗口里不存在，水位就会低到与库里已有行同键——写下去
  /// 要么覆盖旧行（`insertOnConflictUpdate`），要么被「已存」判掉而静默不写。
  /// 所以装载时顺手把库内最大事件号也记下来，作为取号的下界。
  int storedMaxSeq = 0;

  /// 抬高 [storedMaxSeq]（只增不减：它表达的是「库里已经用到过这个号」）。
  void noteStoredMaxSeq(int value) {
    if (value > storedMaxSeq) storedMaxSeq = value;
  }

  /// 还没把库里的历史装进窗口（表未就绪，或回填失败）。
  ///
  /// 为 true 时下一次 [PartnerSessionWindowCache.acquire] 会重试装载。
  bool needsReload = true;

  /// 现在能不能往库里写条目。
  ///
  /// **只有「回填未完成 + 窗口为空」算不能**：那时窗口里没有可信的 seq 起点，
  /// 写下去就是拿新对话覆盖库里 1..N 的原始行（MAJOR-2）。窗口非空说明本
  /// 进程已经取过号，写库沿用既有行为（失败由 runner 如实上报）。
  bool get historyWritable => !(needsReload && window.isEmpty);

  /// 写库前的门禁：不许写就抛 [SessionHistoryWriteBlocked]。
  ///
  /// **抛而不是返回 bool**：写库入口的调用方（`PartnerSessionHistoryStore.putAll`
  /// 的语义面）没有办法把 false 当成「什么都没发生」——那正是修前「静默跳过」
  /// 的形态。抛出来才能一路冒到 runner 的写回报告里。
  void ensureHistoryWritable() {
    if (!historyWritable) throw const SessionHistoryWriteBlocked();
  }

  /// 写库之后让备份口重新装载快照。
  ///
  /// **每次调用现查 [backupPort]**：端口可能在第一次 acquire 时还没就绪，
  /// 晚些时候才绑上，闭包捕获端口会让刷新悄悄失效。
  Future<void> Function() get refreshBackup => refresh;

  /// 让备份口重新装载快照。
  Future<void> refresh() async {
    final SessionHistoryBackupPort? port = backupPort;
    if (port == null) return;
    await port.refresh();
  }
}

/// 带门禁的写库口：回填未完成且窗口为空时，写库被**拒绝并抛错**。
///
/// **为什么做成包装而不是在调用点判**：写库口由 `main.dart` 与伙伴会话页
/// 从 [PartnerSessionWindowSession.historyStore] 取走，两处都不该各自记得
/// 「先看 needsReload」——那正是本工程反复出现的「谁记得传什么」。包装层让
/// 门禁跟着写库口走，谁拿它写都过同一道闸。
class GuardedSessionHistoryStore
    implements PartnerSessionHistoryStore, SessionHistoryWriteGate {
  const GuardedSessionHistoryStore(this._inner, this._session);

  final PartnerSessionHistoryStore _inner;
  final PartnerSessionWindowSession _session;

  @override
  bool get historyWriteBlocked => !_session.historyWritable;

  @override
  Future<void> putAll(
    String sessionId,
    Map<int, Map<String, Object?>> payloads, {
    DateTime? at,
  }) async {
    _session.ensureHistoryWritable();
    await _inner.putAll(sessionId, payloads, at: at);
  }

  @override
  Future<List<Map<String, Object?>>> payloadsOf(String sessionId) =>
      _inner.payloadsOf(sessionId);

  @override
  Future<int> pruneExpired({DateTime? now}) => _inner.pruneExpired(now: now);

  /// 透传带写入时刻的历史快照读取（避免 `PartnerHistoryTimestamps` 扩展在包装层上
  /// 访问私有数据库句柄触发 `NoSuchMethodError` 导致历史时间戳全丢失）。
  Future<List<PartnerHistoryRowSnapshot>> payloadsWithUpdatedAtOf(
    String sessionId,
  ) async {
    final PartnerSessionHistoryStore inner = _inner;
    if (inner is GuardedSessionHistoryStore) {
      return inner.payloadsWithUpdatedAtOf(sessionId);
    }
    try {
      return await inner.payloadsWithUpdatedAtOf(sessionId);
    } on NoSuchMethodError {
      final List<Map<String, Object?>> all = await inner.payloadsOf(sessionId);
      final List<PartnerHistoryRowSnapshot> fallback =
          <PartnerHistoryRowSnapshot>[];
      for (final Map<String, Object?> payload in all) {
        final Object? rawSeq = payload['seq'];
        fallback.add(
          PartnerHistoryRowSnapshot(
            payload: payload,
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            seq: rawSeq is int ? rawSeq : 0,
          ),
        );
      }
      return fallback;
    }
  }

  /// 透传按区间回读原始历史条目快照。
  Future<List<PartnerHistoryRowSnapshot>> payloadsInRange(
    String sessionId, {
    int? startSeq,
    int? endSeq,
    bool includeDigests = false,
  }) {
    final PartnerSessionHistoryStore inner = _inner;
    if (inner is GuardedSessionHistoryStore) {
      return inner.payloadsInRange(
        sessionId,
        startSeq: startSeq,
        endSeq: endSeq,
        includeDigests: includeDigests,
      );
    }
    return inner.payloadsInRange(
      sessionId,
      startSeq: startSeq,
      endSeq: endSeq,
      includeDigests: includeDigests,
    );
  }

  /// 透传读取全部原始历史条目快照。
  Future<List<PartnerHistoryRowSnapshot>> allOriginalEntriesOf(
    String sessionId, {
    int? minSeq,
    int? maxSeq,
  }) {
    final PartnerSessionHistoryStore inner = _inner;
    if (inner is GuardedSessionHistoryStore) {
      return inner.allOriginalEntriesOf(
        sessionId,
        minSeq: minSeq,
        maxSeq: maxSeq,
      );
    }
    return inner.allOriginalEntriesOf(
      sessionId,
      minSeq: minSeq,
      maxSeq: maxSeq,
    );
  }

  /// 透传清空会话历史行。
  Future<int> clearSession(String sessionId) {
    final PartnerSessionHistoryStore inner = _inner;
    if (inner is GuardedSessionHistoryStore) {
      return inner.clearSession(sessionId);
    }
    return inner.clearSession(sessionId);
  }
}

/// 库内载荷里出现过的最大**事件号**（digest 的负行键不算）。
///
/// ## 为什么不能用行键求最大
///
/// session_history 的 `seq` 列对 digest 存的是 `-startSeq`（负数，见
/// `lib/router/session_window_rehydrate.dart::digestHistoryRowKey`）。直接对行键
/// 取 max 会把「没有任何正行」的库算成负数上限，等于没有下限；所以这里解码
/// 回条目、只取 `entry.seq` 与 digest 的 `lineage`（被折掉的原始事件号）。
///
/// 解码失败的坏行**也要算**：它们的行键就是原始事件号，正因为它解码不出来才
/// 会被 rehydrate 跳过——那正是「窗口看不见但库里真实占着这个号」的形态。
int maxEventSeqOfPayloads(List<Map<String, Object?>> payloads) {
  int max = 0;
  for (final Map<String, Object?> payload in payloads) {
    final SessionEntry? entry = decodeSessionEntry(payload);
    if (entry == null) {
      // 坏行：载荷里的 seq 仍是它在库里占的事件号（正数才有效）。
      final Object? rawSeq = payload['seq'];
      if (rawSeq is int && rawSeq > max) max = rawSeq;
      continue;
    }
    if (entry.seq > max) max = entry.seq;
    for (final int seq in entry.lineage ?? const <int>[]) {
      if (seq > max) max = seq;
    }
  }
  return max;
}

/// 按会话缓存窗口的持有物。
class PartnerSessionWindowCache {
  PartnerSessionWindowCache({
    @visibleForTesting
    PartnerSessionHistoryStore Function(PartnerDatabase db)? storeFactory,
  }) : _storeFactory = storeFactory;

  /// 建写库口的工厂（**测试钩子**）。
  ///
  /// 生产走 [PartnerSessionHistoryStore] 本体；只有单元测试需要一条
  /// 「`payloadsOf` 抛错」的桩来验回填失败路径——那正是 MAJOR-2 的事故形态
  /// （`load` 成功、`payloadsOf` 抛错），用真库造不出来。
  final PartnerSessionHistoryStore Function(PartnerDatabase db)? _storeFactory;

  final Map<String, PartnerSessionWindowSession> _sessions =
      <String, PartnerSessionWindowSession>{};

  /// 拿到这个会话的窗口持有物，**第一次调用时装载**，之后复用同一实例。
  ///
  /// 装载失败（表未初始化 / 回填失败）不抛错，也不缓存「失败状态」：
  /// 窗口实例仍在（seq 不会回退），失败会被记为 [PartnerSessionWindowSession.needsReload]，
  /// 下一次 acquire 重试装载。
  Future<PartnerSessionWindowSession> acquire({
    required PartnerDatabase db,
    required String sessionId,

    /// 人格键；不给时按会话 id 反推
    /// （见 [PartnerSessionWindowSession.personaKeyOfSessionId]）。
    String? personaKey,
  }) async {
    final String key = '$sessionId#${identityHashCode(db)}';
    PartnerSessionWindowSession? session = _sessions[key];
    if (session == null) {
      session = PartnerSessionWindowSession(
        sessionId: sessionId,
        window: SessionWindow(entries: <SessionEntry>[]),
        personaKey:
            personaKey ??
            PartnerSessionWindowSession.personaKeyOfSessionId(sessionId),
      );
      _sessions[key] = session;
    }
    if (session.needsReload) {
      await _reload(session, db);
    }
    return session;
  }

  /// 同一身份的其他设备补来新记录。下一次使用原窗口时重读，先抬高取号水位。
  void imported(PartnerDatabase db, String id, int tail) {
    final active = _sessions['$id#${identityHashCode(db)}'];
    if (active == null) return;
    active.noteStoredMaxSeq(tail);
    active.needsReload = true;
  }

  /// 按会话 id 精准驱逐缓存条目，避免删除单个归档会话时误杀活跃会话窗口。
  void evict(String sessionId) {
    final String prefix = '$sessionId#';
    _sessions.removeWhere((String key, _) => key.startsWith(prefix));
  }

  /// 清晨补跑落地后对所有活跃会话触发单日一次静默热刷新（不清历史、不升代际）。
  int silentHotRefreshAllForDay(String logicalDayKey) {
    int refreshed = 0;
    for (final PartnerSessionWindowSession session in _sessions.values) {
      if (session.generationState.silentHotRefreshForMorningCatchup(
        logicalDayKey,
      )) {
        refreshed += 1;
      }
    }
    return refreshed;
  }

  /// 丢弃缓存（**测试钩子**）：下一次 acquire 重新装载并新建窗口。
  void reset() {
    _sessions.clear();
  }

  /// 把库里的历史装进窗口。
  ///
  /// **成功才开写**（MAJOR-2）：`load` + `payloadsOf` + [rehydrateSessionWindow]
  /// 三步全部走完，才把窗口标成已回填（`needsReload = false`）并绑上备份口。
  /// 任一步抛错，`needsReload` 保持 true、备份口保持 null（装配层如实报
  /// `no-backup-port`），写库口绑成**门禁版**——runner 拿得到写库面，但
  /// 一旦真去写就会被拒绝并报 `session-history-write-blocked`，不会从 1 起号
  /// 去覆盖库里的原始行。
  ///
  /// 早前是「先绑 store，再在 try 里 payloadsOf」：回填抛错后留下
  /// 「空窗口 + 可写 store」，`_nextSeq` 从 1 起，`putAll` 的
  /// `insertOnConflictUpdate` 把库里 seq 1..N 逐条覆盖——不可逆。
  Future<void> _reload(
    PartnerSessionWindowSession session,
    PartnerDatabase db,
  ) async {
    // **store 先建出来**：回填失败时写库口照样要存在——只是它带门禁，
    // 回填未完成且窗口为空时 putAll 抛 [SessionHistoryWriteBlocked]。
    // 留一个「没有写库口」的空档会让 runner 静默跳过写库、从 1 起号，
    // 正是 MAJOR-2 要堵的那条路。
    final PartnerSessionHistoryStore Function(PartnerDatabase db) factory =
        _storeFactory ?? (PartnerDatabase db) => PartnerSessionHistoryStore(db);
    final PartnerSessionHistoryStore store = factory(db);
    try {
      final SessionHistoryBackupPort port = await SessionHistoryBackupPort.load(
        db,
        sessionId: session.sessionId,
      );
      final List<Map<String, Object?>> payloads = await store.payloadsOf(
        session.sessionId,
      );
      final SessionWindow rebuilt = rehydrateSessionWindow(payloads);
      // **库内最大事件号一起收下**（K-2）：窗口看不全库——rehydrate 会跳过
      // 解码失败的坏行、被外层 digest 吃掉的内层区间也不在窗口里。取号若只看
      // 窗口，新条目就会拿到与库里已有行同键的 seq（覆盖旧行，或被「已存」
      // 判掉而静默不写）。digest 的行键是 `-startSeq`（负数），不能当序号上限。
      session.noteStoredMaxSeq(maxEventSeqOfPayloads(payloads));
      for (final Map<String, Object?> payload in payloads) {
        final SessionEntry? entry = decodeSessionEntry(payload);
        if (entry != null && entry.seq > 0) {
          session.noteUserAttachments(entry.seq, attachmentsOfPayload(payload));
        }
      }
      _mergeInto(session.window, rebuilt);
      final AcpCompressionStore acpStore = AcpCompressionStore(db);
      session.acpStore = acpStore;
      final AcpStoredGenerationState? storedAcp = await acpStore
          .loadLatestGeneration(
            session.personaKey,
            sessionId: session.sessionId,
          );
      if (storedAcp != null) {
        session.restoreAcpFromStored(storedAcp);
      }
      // **三步都成功之后**才开写（顺序即语义）。
      session.backupPort = port;
      session.historyStore = GuardedSessionHistoryStore(store, session);
      session.needsReload = false;
    } catch (error) {
      // 回填失败：窗口原样、`needsReload` 保持 true（下一次 acquire 重试），
      // 备份口不绑（装配层如实报 no-backup-port），写库口绑**门禁版**。
      // 日志只记类型与稳定码（`AGENTS` §9）。
      session.historyStore = GuardedSessionHistoryStore(store, session);
      AppLogger.instance.w(
        'session-history-backfill-failed（回填失败，写库被门禁拦住） '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  }

  /// 把重建出来的投影并进现有窗口（**原地**，窗口实例不变）。
  ///
  /// 库里的内容优先（它是已写库的事实），但**窗口里尚未写库的条目要留下**——
  /// 上一轮写库失败时那些条目只在窗口里，丢掉就等于把用户说过的话弄丢。
  static void _mergeInto(SessionWindow window, SessionWindow rebuilt) {
    final Set<int> rebuiltSeqs = <int>{
      for (final SessionEntry entry in rebuilt.entries) entry.seq,
    };
    final Set<int> covered = <int>{
      for (final SessionEntry entry in rebuilt.entries)
        if (entry.kind == SessionEntryKind.digest)
          for (final int seq in entry.lineage ?? const <int>[]) seq,
    };
    final List<SessionEntry> merged = <SessionEntry>[...rebuilt.entries];
    for (final SessionEntry entry in window.entries) {
      if (rebuiltSeqs.contains(entry.seq)) continue;
      if (covered.contains(entry.seq)) continue;
      merged.add(entry);
    }
    merged.sort((SessionEntry a, SessionEntry b) => a.seq.compareTo(b.seq));
    window.entries
      ..clear()
      ..addAll(merged);
  }
}

/// 进程内共享的窗口缓存（**模块级单例**）。
///
/// 两个装配点都用它：`main.dart` 的轻量层提交与伙伴会话页，
/// 因此伙伴主对话在两处看到的是**同一个窗口**。
final PartnerSessionWindowCache partnerSessionWindowCache =
    PartnerSessionWindowCache();

/// **窗口实例 → 它的持有物**（按对象身份）。
///
/// ## 为什么需要这张索引
///
/// runner 的构造参数是 `SessionWindow`（两个生产装配点都是这样把它交给
/// `RouterAssembler` 与 `PartnerConversationRunner` 的），而待重试表、已写行键、
/// 库内最大事件号都挂在持有物上。靠这条索引，runner 拿窗口就能找回它所属的
/// 持有物，不必让每个构造点再多传一个参数（多传一个参数就是多一个「谁记得传」
/// 的漏点）。
///
/// **用 `Expando` 而不是 `Map`**：这里不许把窗口「钉住」在内存里——持有物的
/// 生命周期由 [PartnerSessionWindowCache] 决定，索引只借用它的身份做查找。
final Expando<PartnerSessionWindowSession> _sessionsByWindow =
    Expando<PartnerSessionWindowSession>('session-window-owner');

/// 这个窗口所属的持有物；没有登记（纯单测自造窗口）时返回 null。
PartnerSessionWindowSession? sessionOwningWindow(SessionWindow window) =>
    _sessionsByWindow[window];

/// 没登记持有物的窗口各给一张写回状态（单测自造窗口的退化路径）。
final Expando<SessionWriteBackState> _orphanWriteBackStates =
    Expando<SessionWriteBackState>('orphan-write-back');

/// **写回链路的进程内状态**：拿窗口所属持有物的那张表，没有就退化成一张
/// 一次性的（单测自造窗口没有持有物，行为与修前一致）。
SessionWriteBackState writeBackStateForWindow(SessionWindow window) {
  final PartnerSessionWindowSession? owner = _sessionsByWindow[window];
  if (owner != null) return owner.writeBack;
  final SessionWriteBackState? existing = _orphanWriteBackStates[window];
  if (existing != null) return existing;
  final SessionWriteBackState created = SessionWriteBackState();
  _orphanWriteBackStates[window] = created;
  return created;
}

/// 窗口所属持有物的库内最大事件号；没有持有物时为 0。
int storedMaxSeqForWindow(SessionWindow window) =>
    _sessionsByWindow[window]?.storedMaxSeq ?? 0;

/// 绑定在 [PartnerSessionWindowSession] 上的 T15 `ContextPort` 真实实现（`W6b`）。
class SessionContextPort implements ContextPort {
  SessionContextPort({
    required this.session,
    this.contextWindow,
    this.onRangeCompressed,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final PartnerSessionWindowSession session;
  final int? contextWindow;
  final Future<void> Function(int startSeq, int endSeq)? onRangeCompressed;
  final DateTime Function() _clock;

  AcpConfig get _effectiveConfig =>
      AcpConfig(contextWindow: contextWindow ?? session.lastEffectiveWindow);

  static bool _isForbiddenRef(String raw) {
    final String lower = raw.trim().toLowerCase();
    return lower == 'persona' ||
        lower == 'l0' ||
        lower == 'l1' ||
        lower == 'l2' ||
        lower == 'l4' ||
        lower == 'blocked' ||
        lower == 'm00000' ||
        lower.startsWith('sys:');
  }

  @override
  Future<DomainRecord> compress({
    int? startSeq,
    int? endSeq,
    String? startId,
    String? endId,
    required String summary,
    String? topic,
    List<String> refs = const <String>[],
  }) async {
    if ((startSeq != null && startSeq <= 0) ||
        (endSeq != null && endSeq <= 0) ||
        (startId != null && _isForbiddenRef(startId)) ||
        (endId != null && _isForbiddenRef(endId))) {
      throw const DomainFailure(
        'forbidden_kind',
        'non_compressible_persona_layer',
      );
    }

    final List<AcpMessage> visible = session.projectVisibleAcpMessages();
    if (visible.isEmpty) {
      throw const DomainFailure('not_found', 'no_history_messages');
    }

    String? resolvedStart = startId;
    String? resolvedEnd = endId;
    if (startSeq != null && endSeq != null) {
      final int lowSeq = math.min(startSeq, endSeq);
      final int highSeq = math.max(startSeq, endSeq);
      String? firstRef;
      String? lastRef;
      for (final AcpMessage msg in visible) {
        if (isSummaryMessageId(msg.id)) {
          final String bId = msg.id.substring('summary:'.length);
          final AcpBlock? block = blockById(session.acpState, bId);
          if (block != null) {
            final bool overlaps = block.effectiveMessageIds.any((String id) {
              final int? seq = PartnerSessionWindowSession._parseEntrySeq(id);
              return seq != null && seq >= lowSeq && seq <= highSeq;
            });
            if (overlaps) {
              firstRef ??= bId;
              lastRef = bId;
            }
          }
          continue;
        }
        final int? seq = msg.ledgerSeq;
        if (seq != null && seq >= lowSeq && seq <= highSeq) {
          final String? allocated = session.acpState.refs.refForRaw(msg.id);
          if (allocated != null && allocated != kBlockedRef) {
            firstRef ??= allocated;
            lastRef = allocated;
          }
        }
      }
      if (firstRef == null || lastRef == null) {
        throw const DomainFailure('not_found', 'no_entries_in_range');
      }
      resolvedStart = firstRef;
      resolvedEnd = lastRef;
    }

    if (resolvedStart == null || resolvedEnd == null) {
      throw const DomainFailure('missing_argument', 'startSeq/startId');
    }

    final AcpApplyResult result = applyCompression(
      AcpApplyInput(
        rawArgs: <String, Object?>{
          'startId': resolvedStart,
          'endId': resolvedEnd,
          'content': summary,
          if (topic != null && topic.trim().isNotEmpty) 'topic': topic.trim(),
        },
        messages: visible,
        state: session.acpState,
        config: _effectiveConfig,
        countTokens: TokenEstimator.estimate,
      ),
    );

    if (!result.applied) {
      final String code = result.refusalCode ?? 'FAILED_COMPRESS';
      if (code == 'NON_COMPRESSIBLE_OVERLAP') {
        throw DomainFailure('forbidden_kind', result.reason);
      }
      if (code == 'BOUNDARY_NOT_FOUND') {
        throw DomainFailure('not_found', result.reason);
      }
      throw DomainFailure('bad_argument', '$code:${result.reason}');
    }

    session.acpState = result.state;
    final AcpBlock block = result.block!;
    if (session.lastUsedTokens > 0) {
      final int netFreed = math.max(
        0,
        block.compressedTokens - TokenEstimator.estimate(block.summary),
      );
      session.lastUsedTokens = math.max(0, session.lastUsedTokens - netFreed);
    }
    final List<int> seqs = <int>[
      for (final String msgId in block.effectiveMessageIds)
        if (PartnerSessionWindowSession._parseEntrySeq(msgId) case final int s)
          s,
    ]..sort();
    final int coveredStart = seqs.isEmpty ? (startSeq ?? 0) : seqs.first;
    final int coveredEnd = seqs.isEmpty ? (endSeq ?? coveredStart) : seqs.last;

    await session.persistAcpState(now: _clock());
    final Future<void> Function(int, int)? externalHook = onRangeCompressed;
    if (externalHook != null &&
        coveredStart > 0 &&
        coveredEnd >= coveredStart) {
      try {
        await externalHook(coveredStart, coveredEnd);
      } catch (error) {
        AppLogger.instance.w(
          '压缩区间线索抽取回调失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    final Future<void> Function(int, int)? sessionHook =
        session.onRangeCompressed;
    if (sessionHook != null &&
        !identical(sessionHook, externalHook) &&
        coveredStart > 0 &&
        coveredEnd >= coveredStart) {
      try {
        await sessionHook(coveredStart, coveredEnd);
      } catch (_) {}
    }

    return <String, Object?>{
      'blockId': block.blockId,
      'tier': block.tier,
      'startSeq': coveredStart,
      'endSeq': coveredEnd,
      'shadowedTokens': block.compressedTokens,
      'replaced': result.foldedIds.length,
    };
  }

  /// 读取本会话全部 `origin = 'partner'` 原始历史条目（**跨天无代际封锁墙**，契约 `04` §4.7.9）。
  ///
  /// 无论经历多少次每日凌晨会话代际轮转，不施加 `minSeq: generationStartSeq + 1` 截断，
  /// 确保 `search_context` 与 `decompress` 始终可跨全量历史 seq 无损命中并逐字还原。
  Future<Map<int, SessionEntry>> _loadOriginalEntriesBySeq() async {
    final Map<int, SessionEntry> bySeq = <int, SessionEntry>{};
    final PartnerSessionHistoryStore? hist = session.historyStore;
    if (hist != null) {
      try {
        final List<PartnerHistoryRowSnapshot> rows =
            hist is GuardedSessionHistoryStore
            ? await hist.allOriginalEntriesOf(session.sessionId)
            : await hist.allOriginalEntriesOf(session.sessionId);
        for (final PartnerHistoryRowSnapshot row in rows) {
          final SessionEntry? entry = decodeSessionEntry(row.payload);
          if (entry != null && entry.kind != SessionEntryKind.digest) {
            bySeq[entry.seq] = entry;
          }
        }
      } catch (_) {}
    }
    for (final SessionEntry entry in session.window.entries) {
      if (entry.seq > 0 && entry.kind != SessionEntryKind.digest) {
        bySeq.putIfAbsent(entry.seq, () => entry);
      }
    }
    return bySeq;
  }

  static final RegExp _seqRangeRefRx = RegExp(
    r'^(?:entry:|seq:)?(\d+)\s*(?:\.\.|-)\s*(\d+)$',
  );

  @override
  Future<DomainRecord> decompress({
    required String blockId,
    List<String> refs = const <String>[],
    bool full = false,
    String? cursor,
    int? startSeq,
    int? endSeq,
  }) async {
    final Map<int, SessionEntry> originalsBySeq =
        await _loadOriginalEntriesBySeq();
    final List<String> wantedMsgIds = <String>[];
    String? normalizedBlockId;
    AcpBlock? matchedBlock;

    if (blockId.trim().isNotEmpty) {
      normalizedBlockId = parseBlockIdArg(blockId);
      if (normalizedBlockId == null) {
        throw const DomainFailure('bad_argument', 'invalid_block_id');
      }
      matchedBlock = blockById(session.acpState, normalizedBlockId);
      if (matchedBlock == null) {
        throw DomainFailure('not_found', 'block:$normalizedBlockId');
      }
      wantedMsgIds.addAll(matchedBlock.effectiveMessageIds);
    }

    if (startSeq != null && endSeq != null) {
      final int lo = math.min(startSeq, endSeq);
      final int hi = math.max(startSeq, endSeq);
      final Set<String> rangeIds = <String>{
        for (final int seq in originalsBySeq.keys)
          if (seq >= lo && seq <= hi) 'entry:$seq',
      };
      if (wantedMsgIds.isEmpty) {
        wantedMsgIds.addAll(rangeIds);
      } else {
        wantedMsgIds.retainWhere(rangeIds.contains);
      }
    }

    if (refs.isNotEmpty) {
      final Set<String> refMsgIds = <String>{};
      for (final String r in refs) {
        final String trimmed = r.trim();
        if (trimmed.isEmpty) continue;
        final String lower = trimmed.toLowerCase();
        final String? raw =
            session.acpState.refs.rawForRef(lower) ??
            session.acpState.refs.rawForRef(trimmed);
        if (raw != null) {
          refMsgIds.add(raw);
          continue;
        }
        final Match? rangeMatch = _seqRangeRefRx.firstMatch(lower);
        if (rangeMatch != null) {
          final int a = int.parse(rangeMatch.group(1)!);
          final int b = int.parse(rangeMatch.group(2)!);
          final int lo = math.min(a, b);
          final int hi = math.max(a, b);
          for (final int seq in originalsBySeq.keys) {
            if (seq >= lo && seq <= hi) {
              refMsgIds.add('entry:$seq');
            }
          }
          continue;
        }
        if (lower.startsWith('entry:')) {
          refMsgIds.add(lower);
        } else if (lower.startsWith('seq:')) {
          final int? seq = int.tryParse(lower.substring('seq:'.length));
          if (seq != null && seq > 0) refMsgIds.add('entry:$seq');
        } else {
          final int? mIndex = refToIndex(lower);
          if (mIndex != null) {
            refMsgIds.add('entry:$mIndex');
          } else {
            final int? bareSeq = int.tryParse(lower);
            if (bareSeq != null && bareSeq > 0) {
              refMsgIds.add('entry:$bareSeq');
            }
          }
        }
      }
      if (wantedMsgIds.isEmpty) {
        wantedMsgIds.addAll(refMsgIds);
      } else {
        wantedMsgIds.retainWhere(refMsgIds.contains);
      }
    }

    final Set<int> seenSeqs = <int>{};
    final List<Map<String, Object?>> allItems = <Map<String, Object?>>[];
    for (final String msgId in wantedMsgIds) {
      final int? seq = PartnerSessionWindowSession._parseEntrySeq(msgId);
      if (seq == null || !seenSeqs.add(seq)) continue;
      final SessionEntry? entry = originalsBySeq[seq];
      if (entry == null) continue;
      allItems.add(<String, Object?>{
        'seq': entry.seq,
        'ref': session.acpState.refs.refForRaw(msgId) ?? msgId,
        'role': entry.role,
        'kind': entry.kind,
        'text': entry.text,
      });
    }

    allItems.sort(
      (Map<String, Object?> a, Map<String, Object?> b) =>
          (a['seq']! as int).compareTo(b['seq']! as int),
    );

    final int offset = cursor == null ? 0 : (int.tryParse(cursor) ?? -1);
    if (offset < 0) {
      throw const DomainFailure('bad_argument', 'invalid_cursor');
    }
    final int pageSize = full ? allItems.length.clamp(1, 200) : 20;
    final int end = math.min(offset + pageSize, allItems.length);
    final List<Map<String, Object?>> page = offset >= allItems.length
        ? const <Map<String, Object?>>[]
        : allItems.sublist(offset, end);
    final String? nextCursor = end < allItems.length ? '$end' : null;

    if (normalizedBlockId != null && matchedBlock != null) {
      markBlockRestoredInline(session.acpState, normalizedBlockId);
      await session.persistAcpState(now: _clock());
    }

    return <String, Object?>{
      'blockId': normalizedBlockId,
      if (matchedBlock != null)
        'title': matchedBlock.topic ?? matchedBlock.blockId,
      if (matchedBlock != null) 'summary': matchedBlock.summary,
      'entries': page,
      'nextCursor': nextCursor,
    };
  }

  /// 单条原文命中直接内联完整正文的最大字符数。
  static const int kInlineOriginalMaxChars = 600;

  /// 单次 `search_context` 调用累计内联原文字符预算。
  static const int kInlineTotalBudgetChars = 8000;

  @override
  Future<DomainRecord> searchContext({
    required String query,
    int? limit,
    String? scope,
    String? algorithm,
    String? order,
    String? cursor,
  }) async {
    final int maxHits = limit ?? 10;
    final AcpSearchAlgorithm algo = algorithm == 'substring'
        ? AcpSearchAlgorithm.substring
        : AcpSearchAlgorithm.bm25;
    final AcpSearchOrder effectiveOrderEnum = acp_search.parseAcpSearchOrder(
      order,
    );
    final String effectiveOrder = switch (effectiveOrderEnum) {
      AcpSearchOrder.newest => 'newest',
      AcpSearchOrder.oldest => 'oldest',
      AcpSearchOrder.relevance => 'relevance',
    };
    final String effectiveScope = scope ?? 'all';
    final List<AcpSearchDoc> docs = <AcpSearchDoc>[];
    final Map<String, int> seqByRef = <String, int>{};
    final Map<String, SessionEntry> entryByRef = <String, SessionEntry>{};

    if (effectiveScope == 'all' || effectiveScope == 'blocks') {
      docs.addAll(blockDocs(session.acpState));
    }
    if (effectiveScope == 'all' || effectiveScope == 'originals') {
      final Map<int, SessionEntry> bySeq = await _loadOriginalEntriesBySeq();
      final List<int> seqs = bySeq.keys.toList()..sort();
      for (final int seq in seqs) {
        final SessionEntry entry = bySeq[seq]!;
        final String msgId = 'entry:$seq';
        final String ref = session.acpState.refs.refForRaw(msgId) ?? msgId;
        String? coveringBlockId;
        for (final AcpBlock b in session.acpState.blocks) {
          if (b.active && b.effectiveMessageIds.contains(msgId)) {
            coveringBlockId = b.blockId;
            break;
          }
        }
        seqByRef[ref] = seq;
        entryByRef[ref] = entry;
        docs.add(
          AcpSearchDoc(
            ref: ref,
            text: entry.text,
            title: '${entry.role}@$seq',
            blockId: coveringBlockId,
            role: entry.role,
            seq: seq,
          ),
        );
      }
    }

    final int offset = cursor == null ? 0 : (int.tryParse(cursor) ?? -1);
    if (offset < 0) {
      throw const DomainFailure('bad_argument', 'invalid_cursor');
    }
    final AcpSearchResult detailed = acp_search.searchContextDetailed(
      docs,
      query,
      algorithm: algo,
      order: effectiveOrderEnum,
      limit: offset + maxHits + 1,
    );
    final List<AcpSearchHit> ranked = detailed.hits;
    final int end = math.min(offset + maxHits, ranked.length);
    final List<Map<String, Object?>> hits = <Map<String, Object?>>[];
    int usedInlineChars = 0;
    for (int i = offset; i < end; i++) {
      final AcpSearchHit item = ranked[i];
      final SessionEntry? original = entryByRef[item.ref];
      final Map<String, Object?> row = <String, Object?>{
        'ref': item.ref,
        if (seqByRef.containsKey(item.ref)) 'seq': seqByRef[item.ref],
        if (item.blockId != null) 'blockId': item.blockId,
        'title': item.title,
        'score': item.score,
        'preview': item.preview,
      };
      if (original != null) {
        final bool canInline =
            original.text.length <= kInlineOriginalMaxChars &&
            usedInlineChars + original.text.length <= kInlineTotalBudgetChars;
        if (canInline) {
          row['text'] = original.text;
          row['complete'] = true;
          usedInlineChars += original.text.length;
        } else {
          row['complete'] = false;
        }
      }
      hits.add(row);
    }
    final String? nextCursor = end < ranked.length ? '$end' : null;
    return <String, Object?>{
      'query': query,
      'scope': effectiveScope,
      'algorithm': algo == AcpSearchAlgorithm.substring ? 'substring' : 'bm25',
      'order': effectiveOrder,
      'hits': hits,
      'count': hits.length,
      'totalMatches': detailed.totalMatches,
      'nextCursor': nextCursor,
    };
  }

  @override
  Future<DomainRecord> acpStatus() async {
    final AcpConfig cfg = _effectiveConfig;
    final int effectiveWindow = cfg.usableWindow;
    final int emergencyThreshold = math.min(
      (effectiveWindow * cfg.emergencyThresholdPct).round(),
      cfg.activeHardEmergencyTokens,
    );
    final int activeBlocks = session.acpState.blocks
        .where((AcpBlock b) => b.active)
        .length;
    return <String, Object?>{
      'generationId': session.generationState.generationNumber,
      'blocks': activeBlocks,
      'totalBlocks': session.acpState.blocks.length,
      'usedTokens': session.lastUsedTokens,
      'effectiveWindow': effectiveWindow,
      'threshold': cfg.activeRawSoftLimitTokens,
      'softLimitTokens': cfg.activeRawSoftLimitTokens,
      'hardEmergencyTokens': emergencyThreshold,
      'tier2Threshold': cfg.tier2BlockMergeThreshold,
      'isRealUsageSample': session.lastModelUsage.isRealSample,
      'estimateOnlyRounds': session.estimateOnlyRounds,
      'estimatePromoted': session.isEstimatePromoted,
      'cachedPromptTokens': session.lastModelUsage.cachedPromptTokens,
      'prefixHashStable': session.prefixHashStable,
    };
  }
}
