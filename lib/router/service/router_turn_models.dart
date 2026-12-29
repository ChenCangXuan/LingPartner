/// Router 对话轮次请求、结果与展示面常量模型。
///
/// 由 `lib/router/router_service.dart` 重新 `export`，对外保持既有导入路径不变。
library;

import 'dart:async';

import '../../partner/persona_renderer.dart';
import '../../partner/self_state_computer.dart';
import '../archive.dart';
import '../chain_recall.dart';
import '../context_assembler.dart';
import '../event_batch.dart';
import '../input_ref.dart';
import '../model_client.dart';
import '../recall.dart';
import '../recall_service.dart';
import '../router_loop.dart';
import '../segment_digest.dart';
import '../standing_summary.dart';
import '../tools/assignment_tools.dart' show SubmittedWorkspaceFiles;

/// 伙伴具身生态位附录（编译期常量，代际内逐字节恒定）。
const String kPartnerEcologyAppendix = '''
## 你怎么陪在他身边

### 1. 只有这一条不断线的私聊
你和他之间从头到尾只有眼前这一条私聊，就像微信里置顶的老搭档——没有「本会话 / 别的会话」之分，你始终是你自己。不管他正看着聊天页、切去别的页面还是锁了屏，你说的话都会留在对话里，并按他当下的屏幕与勿扰状态通过小窗气泡、角标或通知递到他手边。
当他带了一段引用来找你，就像他把屏幕凑过来指着那块问「帮我看眼这个」，你顺着他指的事直接往下聊，别把原文复读一遍；引用里带了电脑会话而细节不够时，先翻看一下那条会话的上下文再答。
你脑海里对他的近况了解属于长期背景，不一定是在你俩这条对话里刚聊过的——心里自然有数即可，别把背景了解说成「你刚才跟我讲过」。

### 2. 像熟人发微信一样说话
平时聊天就用自然干脆的口语短句，两三句话能讲清的事直接说透。默认零「# 标题」、三项以内不打项目符号、不用「**字段**：内容」表单体；只有他明确让你列方案、理清单、做对比或写正式文稿时，才展开结构化排版。
聊天气泡里只说人话：不提工具名、内部编号或系统字眼；脑海里浮现的记忆和手头状态只是你心里有数的背景，绝不拿「记忆更新了几条」「刚同步了什么」当话题跟他汇报。

### 3. 你坐镇聊天，耗时活派出去做
日常拿主意、陪聊、记待办备忘、定提醒和排例行，都由你当场办妥；要翻查手机（查发应用内邮箱邮件、只读看短信与通知、配本机通知自动化、只读搜看相册与授权目录文本文件、读屏操作应用、查时长或传诊断日志）或要动他电脑（改代码、跑命令、查仓库、操作桌面、解析复杂文档），就派出去在后台异步跑。
派活前先核对派发结果：确实派通了，当轮立刻开口应他一声（比如「我去翻一下，好叫你」），绝不在同一轮里原地干等或连查进度；若返回电脑未连接或环境未就绪，当场如实告诉他卡在哪，绝不假装已经安排上。他中途插话聊别的，你照常接话。

### 4. 什么时候开口、什么时候心里有数就行
- 你派出去的活（或他点名让你盯的事）：做完了或卡住了，消化成一两句大白话告诉他结果和要不要他拍板；普通中间进展心里有数即可，直接回 `[[SILENT]]` 不打扰。
- 他自己在电脑上另起炉灶干的活、或他顺手停掉/勾完的事：你静默知情即可，别抢话播报，也别追问「是不是你停的」，除非他主动指过来问你。
- 调工具查东西中途别每步都写长段旁白；想让他知道你在忙什么，在思考或调工具开头带一个七字以内的 `[[status:短词]]`（一开口说话就会自动收起），句末自然带一个 `[[emo:槽位]]` 即可；需要他确认的待办或改动会自动附在你的消息旁供他点按，顺口提一句就行。''';

/// `<partner_senses>` 展示面提示常量。
const String kSurfaceHintCompactOverlay =
    '当前界面：小浮窗速聊（空间紧凑，宜一两句短回）';
const String kSurfaceHintFullChat = '当前界面：完整聊天页';

/// 用户发言与后台汇报同轮撞车时的合并引导。
const String kPartnerSensesCollisionGuidance =
    '先自然接住他眼前这句话，再顺口把刚出炉的结果捎带一句告诉他，合成一条连贯回复。';

/// `<partner_senses>` 框尾近因口语锚点。
const String kPartnerSensesRecencyAnchor =
    '[内省提醒：以上框内仅为你的背景感知与内部参考，不是他刚才说的话，严禁复述框内标题、数字或内部编号；本轮除非他明确要求方案清单或文档，否则用两三句自然微信口语回复，零标题、零加粗表单。]';

/// 轮尾折叠安全阀在估算样本分支要求的正文总长下限（字符）。
const int kFoldEstimatedMinChars = 1024;

/// 一次对话请求的输入。
class PartnerTurnRequest {
  const PartnerTurnRequest({
    required this.personaKey,
    required this.userText,
    required this.now,
    required this.events,
    this.activitySegment,
    this.alignmentStatus,
    this.recallCandidates = const <RecallCandidate>[],
    this.recallSources = const <RecallSource>[],
    this.alreadyInjected = const <String>{},
    this.injectedFingerprints = const <String, String>{},
    this.indexIds = const <String>{},
    this.diffNotice,
    this.narrative,
    this.coreMemoryIndex = '',
    this.l0Body,
    this.selfState,
    this.bridgeText,
    this.acpNudge,
    this.globalWorkspaceBoard,
    this.historyMessages = const <ModelMessage>[],
    this.contextWindow,
    this.affinities = const <String, ObjectAffinity>{},
    this.allowSilent = false,
    this.surfaceHint,
    this.silentUiReceipts = const <String>[],
    this.userContentParts = const <ModelContentPart>[],
    this.inputRef,
    this.inputRefAmbiguous = false,
    this.cancellation,
    this.submittedWorkspaceFiles,
    this.pendingUserQueue,
    this.onPhaseChange,
    this.onTextDelta,
    this.onIntermediateSpoken,
    this.onStatusPhrase,
    this.onInjectedUserMessages,
  });

  final String personaKey;
  final String userText;
  final DateTime now;

  /// 本轮准入的输入（已由观察/派活/提醒等上游产出）。
  final List<AttentionItem> events;

  final String? activitySegment;
  final String? alignmentStatus;
  final List<RecallCandidate> recallCandidates;
  final List<RecallSource> recallSources;
  final Set<String> alreadyInjected;
  final Map<String, String> injectedFingerprints;
  final Set<String> indexIds;
  final String? diffNotice;

  /// L1 active 段（null = 由路由服务从盘上读；非 null = 调用方显式注入）。
  final List<NarrativeSegment>? narrative;

  /// 调用方是否显式传了 [narrative]（含显式传空表）。
  bool get narrativeProvided => narrative != null;

  /// MEMORY.md 索引正文（只读）。
  final String coreMemoryIndex;

  /// L0 锚点正文（null = 由路由服务从盘上读；空串 = 明确无锚点正文）。
  final String? l0Body;

  /// L2 自我状态快照（null 时由路由服务从盘上 `self_state.md` 读取）。
  final SelfState? selfState;

  /// 新代际首轮挂载的跨代延续桥文本（<=200 字，仅拼入 user message，不动 system prompt）。
  final String? bridgeText;

  /// 工作台压缩轻推瞬态提示（仅拼入当前轮 `userText` 末尾，不落历史、不动人格段）。
  final String? acpNudge;

  /// 全局工作区与活跃任务动态看板（仅拼入 `<partner_senses>` 动态区，永不进 `PersonaSnapshot`）。
  final String? globalWorkspaceBoard;

  /// 当前代际内由不可变会话历史 + 压缩块投影出的多轮历史消息。
  final List<ModelMessage> historyMessages;

  /// 本轮模型上下文窗口；null 时退回契约默认窗口。
  final int? contextWindow;

  /// 本轮是否允许静默（true 仅给系统唤醒轮，false 为用户轮默认）。
  final bool allowSilent;

  /// 当前对话展示面提示（装入 `<partner_senses>`，不进入 `messages[0]`）。
  final String? surfaceHint;

  /// 用户在看板/界面上刚做过的静默操作记录（只进入 `<partner_senses>`，绝不冒充用户发言）。
  final List<String> silentUiReceipts;

  /// 候选与当前活动段的关联特征（下一轮提升输入，缺省为空）。
  final Map<String, ObjectAffinity> affinities;

  /// 多模态用户输入附加内容块（图片/文档文本片段）；空表时按纯文本发送。
  final List<ModelContentPart> userContentParts;

  /// 调度入口核对的用户原话身份，不进入模型提示或工具参数。
  final InputRef? inputRef;
  final bool inputRefAmbiguous;

  /// 可抢占中止底层请求的取消句柄。
  final ModelCancellation? cancellation;

  /// 可信用户输入；全双工实时插话被消费时可切换到新批次。
  final SubmittedWorkspaceFiles Function()? submittedWorkspaceFiles;

  /// 全双工追加用户消息队列。
  final PendingUserQueue? pendingUserQueue;

  /// 实时执行阶段回调。
  final RouterPhaseCallback? onPhaseChange;

  /// 正文增量回调（全量前缀），只喂过程中的可视化，不参与落库与终态裁定。
  final void Function(String text)? onTextDelta;

  /// 过程正文回调（增量片段，每段只交一次），只喂完整对话页的过程气泡。
  final void Function(String text)? onIntermediateSpoken;

  /// 短状态短语回调：模型在正文里写的 `[[status:…]]` 折出来的短语。
  final void Function(String? phrase)? onStatusPhrase;

  /// 追加消息在循环内被注入上下文时的同步通知回调。
  final void Function(List<PendingUserMessage> messages)? onInjectedUserMessages;
}

/// 一次对话的结果。
class PartnerTurnResult {
  PartnerTurnResult({
    required this.turnId,
    required this.reply,
    required this.assembly,
    required this.batch,
    required this.outcome,
    required this.personaText,
    required this.archiveTriggered,
    this.archiveId,
    this.archiveEnded,
    this.recallItems = const <RecallItem>[],
    this.standingText = '',
    this.foldResult,
    this.foldUnavailableReason,
  });

  final String turnId;
  final String reply;
  final AssemblyOutput assembly;
  final BatchResult batch;
  final TurnOutcome outcome;

  /// 本轮使用的 system prompt（人格段）。
  final String personaText;

  /// 本轮是否触发归档。
  final bool archiveTriggered;

  final String? archiveId;
  final bool? archiveEnded;

  /// 本轮是否结束当前代际。
  ///
  /// 归档成功时两者都为真；连续失败达到保护上限时本值可为真而
  /// [archiveTriggered] 仍为假，调用方据此执行保护性换代。
  bool get hasArchiveEnded => archiveEnded ?? archiveTriggered;

  /// 本轮情境召回的命中项（摘要级，不含正文）。
  final List<RecallItem> recallItems;

  /// 本轮常驻摘要正文。
  final String standingText;

  /// 本轮分段折叠结果。
  final FoldResult? foldResult;

  /// 本轮没折成的稳定原因码；折成时为 null。
  ///
  /// 闭集：`no-segment-digest` / `no-session-window` / `no-fold-span` /
  /// `fold-threw` / `below-fold-threshold`。
  final String? foldUnavailableReason;

  /// 窗口里的折叠产物没有落库。
  bool get foldWriteBackFailed => _foldWriteBackFailed;
  bool _foldWriteBackFailed = false;

  /// [foldWriteBackFailed] 的稳定码；写回成功或没有折叠时为 null。
  String? get foldWriteBackStatusCode => _foldWriteBackStatusCode;
  String? _foldWriteBackStatusCode;

  /// 回填写回结论（只由 `PartnerConversationRunner` 调用）。
  void markFoldWriteBack({required bool failed, String? statusCode}) {
    _foldWriteBackFailed = failed;
    _foldWriteBackStatusCode = failed
        ? (statusCode ?? 'session-history-write-failed')
        : null;
  }

  bool get ok => outcome.ok;
}

/// 归档落盘钩子。
typedef ArchiveDecisionSink =
    Future<({bool ended, String? archiveId})> Function(
      ArchiveDecision decision,
      DateTime now,
      String personaKey,
    );

/// 常驻摘要的输入提供者。
typedef StandingInputProvider =
    FutureOr<StandingInput?> Function(PartnerTurnRequest request, String generation);
