/// 对话页的值类型与纯函数（P3 笔 0 从页面拆出）。
///
/// 这里只放值类型与纯函数：不放 Widget、不放 ValueNotifier、不 import 任何
/// 视图模块。薄壳 partner_conversation_page.dart 通过 export ... show 原样
/// 透出本文件的公开符号，外部 import 路径零变化。
library;

import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show VoidCallback, immutable;

import '../../core/config/router_model_config.dart' show RouterModelConfig;
import '../../core/partner/emotion_marker.dart' show PartnerEmotionSegment;
import '../../core/platform/document_picker_channel.dart' show PickedDocument;
import '../../core/partner/pack_manifest.dart' show PartnerPackManifest;
import '../../core/partner/present_result.dart';
import '../../core/partner/session_entry_projection.dart' as projection;
import '../../present/pack_loader.dart' show LoadedPack;
import '../../present/pack_prefs.dart' show PartnerSeatSize;
import '../../present/presentation_state.dart'
    show PresentationState, PresentationTier;
import '../../router/session_window.dart' show SessionEntry, SessionEntryKind;
import '../partner_write_flow.dart' show ConfirmCardState;
import 'partner_collection_state.dart' show CollectionMessage;
import 'partner_context_anchor.dart' show PartnerContextAnchor;

part 'partner_message_timestamps.dart';

/// 「取数前用户已在底部」的滚动回差（dp）。
const double kPinnedToBottomSlack = 24;

/// 会话面板里「新建会话」与「已归档（N）」哨兵返回值（契约 `08` §8.4.1）。
const String kNewSessionSentinel = '__new__';
const String kArchivedSessionsSentinel = '__archived__';

/// 一条消息附带的预览资产（仅用于用户发送侧气泡展示）。
class PartnerMessageAttachment {
  const PartnerMessageAttachment({
    required this.name,
    required this.isImage,
    this.bytes,
  });

  final String name;
  final bool isImage;
  final Uint8List? bytes;
}

/// 一条消息在对话里的角色（W4 问题 C）。
///
/// 过程与结论要分开呈现：一轮里伙伴可能先交代一句「我先看一下」，再调工具，
/// 最后给结论；三段都是真说过的话，但分量不同——过程段是过程，结论才是结论。
enum PartnerMessageKind {
  /// 终态结论（也含用户自己说的话）。气泡按既有样式画。
  finalReply,

  /// 过程正文（工具调用之前说出口的那一段）。气泡画轻一些，见 [_buildBubble]。
  process,

  /// **临时**流式气泡：内容是模型正在写的全量前缀，每帧覆盖，终态到达即消失。
  /// 不进 [_PartnerConversationPageState._messages]，因此也不会进历史。
  streaming,
}

/// 一条消息。
class PartnerMessage {
  const PartnerMessage({
    required this.text,
    required this.fromPartner,
    this.emotionId,
    this.card,
    this.results = const [],
    this.workFiles,
    this.todoReceipt,
    this.collection,
    this.cards = const <ConfirmCardState>[],
    this.segments = const <PartnerEmotionSegment>[],
    this.packVersion,
    this.worklineIds = const <String>[],
    this.attachments = const <PartnerMessageAttachment>[],
    this.kind = PartnerMessageKind.finalReply,
    this.createdAt,
    this.contextAnchor,
    this.seq,
    this.desktopSeq,
  });

  /// **源文本，原样保留（含 `[[emo:...]]` 标记）**。
  ///
  /// 删掉标记就永久丢失「模型当时挑了哪一条」，审计与回放无从复原
  /// （契约 `07` §7.6.3「源文本保留标记作为位置唯一真源」）。
  final String text;

  final bool fromPartner;

  /// 段尾小表情的 emotionId（来自 `emotionIds` 允许档位，§3.10.2）。
  ///
  /// **2026-11-07 降级为派生值**：真实承载是 [segments]。保留这个字段只为
  /// 兼容既有调用点（`_replaceCard` 用同名参数搬运）。
  final String? emotionId;

  /// 确认卡（null = 纯文本消息）。状态机与回执都挂在卡片上（W1）。
  final ConfirmCardState? card;

  /// 单条回执下可挂的多张确认卡（例如模型同轮连续提议两条任务）。
  final List<ConfirmCardState> cards;

  /// 直接写入与电脑结果，手机提案的结果由各确认卡携带。
  final List<PresentResult> results;

  /// Opaque pairing-specific work identity, never a filename or local path.
  final ({String session, String work})? workFiles;
  final CollectionMessage? collection;

  /// 电脑端使用实际回执中的截止时间，重新打开消息不会重新计时。
  final ({String id, int until})? todoReceipt;

  List<PresentResult> get presented =>
      fromPartner && kind == PartnerMessageKind.finalReply
      ? groupPresentResults(results, [
          for (final card in effectiveCards) card.results,
        ])
      : const [];

  /// 这条消息上生效的全部确认卡（兼容单卡 [card] 与多卡 [cards]）。
  List<ConfirmCardState> get effectiveCards {
    if (cards.isNotEmpty) return cards;
    if (card != null) return <ConfirmCardState>[card!];
    return const <ConfirmCardState>[];
  }

  /// 解析后的有序片段（文本段与表情段交替）——**行内渲染的唯一输入**。
  ///
  /// 为什么存 segments 而不是存渲染后的 span/widget：渲染结果依赖当时的
  /// 字体、主题、pack；存下来换主题或换 pack 就变成错误的快照
  /// （契约 `07` §7.6.3）。
  final List<PartnerEmotionSegment> segments;

  /// 解析时的 pack 版本快照。
  ///
  /// 同一个 id 在不同 pack 版本可能指向不同动作；回放要说明「按哪一版解析」。
  final String? packVersion;

  /// 这条回执背后建成的工作线（§8.4.4：回执气泡下挂状态条）。
  ///
  /// **只在真建成了工作线的回执上有值**：模型只是口头说「我让它去做了」
  /// 而没调 `create_assignment`，这里就是空——不拿「最近一条派活」凑数。
  final List<String> worklineIds;

  /// 用户本条发言附带的图片或文件摘要列表。
  final List<PartnerMessageAttachment> attachments;

  /// 这条消息是终态结论还是过程正文。
  ///
  /// 默认 [PartnerMessageKind.finalReply]：既有调用点（卡片回执、失败兜底、
  /// 用户发言）全部不用改，它们本来就是结论那一侧。
  final PartnerMessageKind kind;

  /// 消息发送或落库时间（用于对话页按时间间隔渲染时间戳分隔条）。
  final DateTime? createdAt;

  /// 该条消息附带的可选界面事项引用锚点（来自 `metadata['contextAnchor']`，预留给 W2 气泡引用头渲染）。
  final PartnerContextAnchor? contextAnchor;

  /// 本条消息在 `session_history` 中的单调序号（实时发回后由回写协调器立即回填，用于引用与滚回定位）。
  final int? seq;
  final int? desktopSeq;
  Iterable<PartnerMessage> get sourceMessages => [this];

  /// 仅更新实时回填的 [seq]，其余字段保持原样。
  PartnerMessage withSeq(int nextSeq) => PartnerMessage(
    text: text,
    fromPartner: fromPartner,
    emotionId: emotionId,
    card: card,
    cards: cards,
    results: results,
    workFiles: workFiles,
    todoReceipt: todoReceipt,
    collection: collection,
    segments: segments,
    packVersion: packVersion,
    worklineIds: worklineIds,
    attachments: attachments,
    kind: kind,
    createdAt: createdAt,
    contextAnchor: contextAnchor,
    seq: nextSeq,
    desktopSeq: desktopSeq,
  );

  /// 消息在时间锚点展开态字典中的稳定主键（与列表动态索引解耦，防插删漂移）。
  String get stableTimestampKey =>
      '${fromPartner ? 'p' : 'u'}_${kind.name}_'
      '${createdAt?.microsecondsSinceEpoch ?? 0}_${text.hashCode}';

  /// 是不是过程正文（气泡要画轻的那种）。
  bool get isProcess => kind == PartnerMessageKind.process;

  /// 最后一个表情段（[emotionId] 派生自它）。
  ///
  /// 语义从「唯一表情」变成「最后一个表情」——一条回复里可以有多个表情。
  String? get lastEmotionId {
    for (int i = segments.length - 1; i >= 0; i--) {
      if (segments[i].isEmotion) return segments[i].emotionId;
    }
    return null;
  }
}

/// 把会话窗口条目投影成气泡（规则唯一真源在 `lib/core/partner/session_entry_projection.dart`）。
List<PartnerMessage> projectSessionEntries(
  List<SessionEntry> entries, {
  required Set<String> emotionIds,
  Map<String, String> labels = const <String, String>{},
  Map<int, List<String>> worklineIdsBySeq = const <int, List<String>>{},
  Map<int, List<PresentResult>> resultsBySeq = const {},
  Map<int, List<ConfirmCardState>> cardsBySeq =
      const <int, List<ConfirmCardState>>{},
  Map<int, DateTime> createdAtBySeq = const <int, DateTime>{},
  Map<int, int> desktopSeqs = const {},
  Map<int, PartnerContextAnchor> contextAnchorsBySeq =
      const <int, PartnerContextAnchor>{},
  Map<int, List<PartnerMessageAttachment>> attachmentsBySeq =
      const <int, List<PartnerMessageAttachment>>{},
}) {
  final List<projection.SessionProjectedMessage> projected = projection
      .projectSessionEntries(entries, emotionIds: emotionIds, labels: labels);
  // 投影保留 user / assistant / intermediate，且与 entries 同序；按 seq 挂回元数据。
  final List<SessionEntry> visible = <SessionEntry>[
    for (final SessionEntry entry in entries)
      if (entry.kind == SessionEntryKind.user ||
          entry.kind == SessionEntryKind.assistant ||
          entry.kind == SessionEntryKind.intermediate)
        entry,
  ];
  final List<PartnerMessage> out = <PartnerMessage>[];
  for (int i = 0; i < projected.length; i++) {
    final int? seq = i < visible.length ? visible[i].seq : null;
    out.add(
      _messageFromCore(
        projected[i],
        desktopSeq: desktopSeqs[seq],
        results: resultsBySeq[seq] ?? const [],
        worklineIds: seq == null
            ? const <String>[]
            : (worklineIdsBySeq[seq] ?? const <String>[]),
        cards: seq == null
            ? const <ConfirmCardState>[]
            : (cardsBySeq[seq] ?? const <ConfirmCardState>[]),
        attachments: seq == null
            ? const <PartnerMessageAttachment>[]
            : (attachmentsBySeq[seq] ?? const <PartnerMessageAttachment>[]),
        createdAt: seq == null ? null : createdAtBySeq[seq],
        contextAnchor: seq == null ? null : contextAnchorsBySeq[seq],
      ),
    );
  }
  return out;
}

/// 把回填出来的历史气泡合并进当前列表（**规则在核心层**）。
///
/// 合并语义（历史在前、已有在后、按 (text, fromPartner) 多重集去重、幂等）
/// 由 `mergeRestoredMessages` 唯一实现。
///
/// 这里只做一件事：把结果拆回页面类型。核心层的契约是「新鲜的 restored 在前、
/// 传入的 existing 原样追加在后」，所以**已有条目直接搬运原对象**——它们可能
/// 带着确认卡（[PartnerMessage.card]）与卡片状态机，重建一份会把卡片的回执
/// 挂到另一个对象上。历史条目走 [_messageFromCore]（投影从不产生卡片）。
List<PartnerMessage> mergeRestoredMessages({
  required List<PartnerMessage> existing,
  required List<PartnerMessage> restored,
}) {
  final projection.MergeRestoredResult result = projection
      .mergeRestoredMessages(
        // 去重键只看 (text, fromPartner)，但**片段必须原样带过去**：
        // 新鲜的 restored 会经 [`_messageFromCore`] 变成页面消息，
        // 丢掉 segments 就等于回填出来的历史全部没有行内小表情。
        existing: <projection.SessionProjectedMessage>[
          for (final PartnerMessage message in existing)
            projection.SessionProjectedMessage(
              text: message.text,
              fromPartner: message.fromPartner,
              segments: message.segments,
              packVersion: message.packVersion,
              // 段类要进键：同一句话既是过程段又是结论段时，按正文去重会吞掉一条。
              isProcess: message.isProcess,
              seq: message.seq,
            ),
        ],
        restored: <projection.SessionProjectedMessage>[
          for (final PartnerMessage message in restored)
            projection.SessionProjectedMessage(
              text: message.text,
              fromPartner: message.fromPartner,
              segments: message.segments,
              packVersion: message.packVersion,
              isProcess: message.isProcess,
              seq: message.seq,
            ),
        ],
      );
  // 核心层只认 (text, fromPartner)，会把 `worklineIds` 丢掉；恢复出来的气泡
  // 按 `result.freshIndexes`（**相对 restored 的下标**）回原表取自己的 id。
  // 不再按 (fromPartner, text) 建池：池按内容聚合，同文本重复时本来就分不清
  // 谁是谁，一旦中间夹了空表或某条被 existing 抵消，领取顺序就与气泡错位。
  final List<PartnerMessage> fresh = <PartnerMessage>[];
  for (int k = 0; k < result.freshIndexes.length; k++) {
    final int i = result.freshIndexes[k];
    fresh.add(
      _messageFromCore(
        result.messages[k],
        results: restored[i].results,
        desktopSeq: restored[i].desktopSeq,
        worklineIds: restored[i].worklineIds,
        cards: restored[i].effectiveCards,
        attachments: restored[i].attachments,
        createdAt: restored[i].createdAt,
        contextAnchor: restored[i].contextAnchor,
      ),
    );
  }
  return <PartnerMessage>[...fresh, ...existing];
}

/// 核心层的中立载体 → 页面消息（字段一一对应，附带的 [cards] 与 [worklineIds]
/// 由 seq 外键从历史载荷与提案库补回）。`packVersion` 缺省为空——投影不携带 pack
/// 版本，回填历史按当前 pack 渲染，与逐条追加的实时回复同一口径。
PartnerMessage _messageFromCore(
  projection.SessionProjectedMessage message, {
  int? desktopSeq,
  List<String> worklineIds = const <String>[],
  List<ConfirmCardState> cards = const <ConfirmCardState>[],
  List<PresentResult> results = const [],
  List<PartnerMessageAttachment> attachments =
      const <PartnerMessageAttachment>[],
  DateTime? createdAt,
  PartnerContextAnchor? contextAnchor,
}) => PartnerMessage(
  text: message.text,
  fromPartner: message.fromPartner,
  emotionId: message.emotionId,
  cards: cards,
  results: results,
  segments: message.segments,
  packVersion: message.packVersion,
  worklineIds: worklineIds,
  attachments: attachments,
  kind: message.isProcess
      ? PartnerMessageKind.process
      : PartnerMessageKind.finalReply,
  createdAt: createdAt,
  contextAnchor: contextAnchor,
  desktopSeq: desktopSeq,
  seq: message.seq,
);

/// 回合回写完成后，将真实的 `userSeq` / `processSeqs` / `replySeq` 实时回填到屏上最近一轮气泡。
List<PartnerMessage> backfillTurnMessageSeqs(
  List<PartnerMessage> current, {
  int? userSeq,
  List<int> processSeqs = const <int>[],
  int? replySeq,
}) {
  if (current.isEmpty ||
      (userSeq == null && processSeqs.isEmpty && replySeq == null)) {
    return current;
  }
  final List<PartnerMessage> updated = List<PartnerMessage>.of(current);
  bool changed = false;
  if (userSeq != null && userSeq > 0) {
    for (int i = updated.length - 1; i >= 0; i -= 1) {
      if (!updated[i].fromPartner && updated[i].seq == null) {
        updated[i] = updated[i].withSeq(userSeq);
        changed = true;
        break;
      }
    }
  }
  if (processSeqs.isNotEmpty) {
    int cursor = processSeqs.length - 1;
    for (int i = updated.length - 1; i >= 0 && cursor >= 0; i -= 1) {
      if (updated[i].fromPartner &&
          updated[i].isProcess &&
          updated[i].seq == null) {
        final int seq = processSeqs[cursor--];
        if (seq > 0) {
          updated[i] = updated[i].withSeq(seq);
          changed = true;
        }
      }
    }
  }
  if (replySeq != null && replySeq > 0) {
    for (int i = updated.length - 1; i >= 0; i -= 1) {
      if (updated[i].fromPartner &&
          !updated[i].isProcess &&
          updated[i].seq == null) {
        updated[i] = updated[i].withSeq(replySeq);
        changed = true;
        break;
      }
    }
  }
  return changed ? updated : current;
}

/// 一条气泡是否来自电脑侧的下一次读数。
///
/// 电脑消息的稳定键带 `desktop:` 或 `delivery-` 前缀（见
/// `partner_desktop_messages.dart` 与 `partner_delivery_message.dart`），
/// 手机原记录不带。只认这两个稳定前缀，不按正文、时间或序号猜来源。
bool isDesktopPartnerMessage(PartnerMessage message) {
  final String key = message.stableTimestampKey;
  return key.startsWith('desktop:') || key.startsWith('delivery-');
}

/// 同一伙伴用本机原文的顺序，按来源和序号把实时卡片放回原位。
/// 不凭相似的正文判断重复，真实的重复发言也要保留。
List<PartnerMessage> partnerChatVisibleMessages({
  required List<PartnerMessage>? desktopMessages,
  required List<PartnerMessage> phoneMessages,
  bool sameMainChat = false,
}) {
  final List<PartnerMessage> desktop =
      desktopMessages ?? const <PartnerMessage>[];
  if (!sameMainChat) {
    return desktop.isEmpty ? phoneMessages : desktop;
  }
  if (desktop.isEmpty) return phoneMessages;
  if (phoneMessages.isEmpty) return desktop;
  final byKey = <String, PartnerMessage>{};
  final sources = <String, PartnerMessage>{};
  for (final message in desktop) {
    byKey[message.stableTimestampKey] = message;
    for (final source in message.sourceMessages) {
      byKey[source.stableTimestampKey] = message;
      sources[source.stableTimestampKey] = source;
    }
  }
  final result = <PartnerMessage>[];
  final placed = <PartnerMessage>{};
  for (final local in phoneMessages) {
    final key = local.desktopSeq == null
        ? local.stableTimestampKey
        : 'desktop:chat_${local.desktopSeq}';
    final rich = byKey[key];
    final source = sources[key];
    if (rich == null ||
        (local.desktopSeq != null &&
            (source == null ||
                source.fromPartner != local.fromPartner ||
                source.createdAt?.millisecondsSinceEpoch !=
                    local.createdAt?.millisecondsSinceEpoch))) {
      result.add(local);
    } else if (placed.add(rich)) {
      result.add(rich);
    }
  }
  for (final message in desktop) {
    if (!placed.contains(message)) result.add(message);
  }
  return List.unmodifiable(result);
}

/// 对话页呈现形态（V1.6-W1 路线 B 唯一真源：完整页与快聊悬浮卡共用本页）。
enum PartnerChatPresentationMode {
  /// 主壳导航下的完整对话页。
  fullPage,

  /// 居顶悬浮圆角快聊卡片（外应用透明窗 / 应用内毛玻璃遮罩共用）。
  quickOverlay,
}

/// 席位徽标要画的几件事（状态、档位、pack 与已加载 pack 收成一个值对象）。
///
/// 为什么收成一个对象：这几件事必须同时取自同一份协调器快照——分开传参时
/// 只要有一处忘记同步，顶栏画的是旧 pack、投递解析表情用的是新 pack，
/// 行内表情就会指向别的动作。
@immutable
class PartnerSeatVm {
  const PartnerSeatVm({
    required this.state,
    required this.tier,
    required this.pack,
    required this.loadedPack,
    required this.hidden,
    required this.statusLabel,
    required this.seatSize,
    this.streaming = false,
  });

  final PresentationState state;
  final PresentationTier tier;
  final PartnerPackManifest? pack;
  final LoadedPack? loadedPack;
  final bool hidden;
  final String? statusLabel;
  final PartnerSeatSize seatSize;

  /// 是否正在吐出可见流式正文（驱动 `SlotMapping.slotFor` 切换至 `ArtSlot.speaking`）。
  final bool streaming;
}

/// 按当前活跃轮次实时推导席位展示态（严守 `PresentationState` 8 态闭集）。
PresentationState deriveSeatPresentationState({
  required PresentationState fallbackState,
  required bool sending,
  required bool streaming,
  required String? phaseStatus,
}) {
  if (streaming) return PresentationState.thinking;
  if (!sending) return fallbackState;
  final String? phase = phaseStatus?.trim();
  final bool isGenericThinking =
      phase == null ||
      phase.isEmpty ||
      phase == '想一下' ||
      phase == '连线中' ||
      phase == '重试中' ||
      phase == '组织回复';
  return isGenericThinking
      ? PresentationState.thinking
      : PresentationState.working;
}

/// 消息列表的滚动状态（贴底判定与回底浮钮共用一份数字）。
@immutable
class PartnerScrollVm {
  const PartnerScrollVm({
    required this.showScrollToBottom,
    required this.composerHeight,
    required this.pinnedToBottom,
  });

  final bool showScrollToBottom;
  final double composerHeight;
  final bool pinnedToBottom;
}

/// 工作线状态条的输入（当前挂载点仍在气泡内，本对象只为后续笔定型）。
@immutable
class PartnerWorklineVm {
  const PartnerWorklineVm({required this.assignmentIds, this.onSized});

  final List<String> assignmentIds;
  final VoidCallback? onSized;
}

/// 输入区量高之后，消息列表底部要让出的高度（纯函数，唯一一份口径）。
///
/// 输入区与列表必须用同一个函数算这个数：各写一份时，改了一边忘了另一边，
/// 表现就是「最后一条气泡被输入框压住」或「底部凭空多出一段空白」。
double bottomComposerClearance({required double composerHeight}) =>
    composerHeight + kPinnedToBottomSlack;

/// 壳向控制器提供的界面能力。
///
/// **为什么不含 BuildContext**：控制器一旦能拿 context，就等于能弹窗、能导航、
/// 能读 MediaQuery，视图与状态的边界立刻消失。壳在自己的作用域里实现这些
/// 能力，控制器只认「要一个文件」「弹一句话」这种意图。
abstract class PartnerChatHost {
  /// 读一次模型配置（多模态校验要用）；读不到返回 null。
  Future<RouterModelConfig?> readModelConfig();

  /// 弹一条轻提示。
  void showToast(String message, {bool warning = false});

  /// 打开「等你确认的事」收件箱。
  void openHostAskInbox();

  /// 打开伙伴主页。
  void openPartnerHome();

  /// 打开远程工作台。
  void openRemoteWorkbench();

  /// 打开开发主页（仅调试构建可达）。
  void openDevHome();

  /// 跳完整对话页并把草稿带过去。
  void navigateToFullPage(String draft);

  /// 让用户挑一个文档；取消返回 null。
  Future<PickedDocument?> pickDocument();

  /// 让用户挑一张图；取消返回 null。
  Future<PickedDocument?> pickCameraImage();
}

/// 控制器要视图去做、但又不该由宿主能力承接的事。
///
/// 会话面板与几个确认弹窗都在视图层（partner_sessions_panel.dart 等），
/// 而薄壳已经不再 import 任何视图文件（裁-10），所以只能由控制器发意图、
/// 壳帧去弹。
sealed class PartnerChatUiCommand {
  const PartnerChatUiCommand();
}

/// 把列表滚到底。
class PartnerChatScrollToBottom extends PartnerChatUiCommand {
  const PartnerChatScrollToBottom();
}

/// 弹会话面板。
class PartnerChatShowSessionsPanel extends PartnerChatUiCommand {
  const PartnerChatShowSessionsPanel();
}

/// 弹会话重命名框（带当前标题）。
class PartnerChatShowRenameDialog extends PartnerChatUiCommand {
  const PartnerChatShowRenameDialog(this.sessionId, this.currentTitle);

  final String sessionId;
  final String currentTitle;
}

/// 弹归档确认。
class PartnerChatShowArchiveConfirm extends PartnerChatUiCommand {
  const PartnerChatShowArchiveConfirm(this.sessionId);

  final String sessionId;
}

/// 弹已归档会话面板。
class PartnerChatShowArchivedPanel extends PartnerChatUiCommand {
  const PartnerChatShowArchivedPanel();
}

/// 弹永久删除确认。
class PartnerChatShowDeleteConfirm extends PartnerChatUiCommand {
  const PartnerChatShowDeleteConfirm(this.sessionId);

  final String sessionId;
}

/// 引用原文到「被引原消息」稳定键：划词引用按前 `24` 字前缀做包含匹配（空白归一），
/// 从尾部取第一条命中；[excludeKey] 排除发起引用的那条消息本身，未命中返回 null。
String? quotedSourceMessageKey(
  List<PartnerMessage> messages,
  String quote, {
  required String excludeKey,
}) {
  final String probe = quote
      .replaceAll(RegExp(r'\s+'), ' ')
      .padRight(24)
      .substring(0, 24)
      .trimRight();
  if (probe.isEmpty) return null;
  final Iterable<PartnerMessage> hits = messages.reversed.where(
    (PartnerMessage c) =>
        c.stableTimestampKey != excludeKey &&
        c.text.replaceAll(RegExp(r'\s+'), ' ').contains(probe),
  );
  return hits.isEmpty ? null : hits.first.stableTimestampKey;
}

/// 列表避障滚回并高亮定位指定原消息（入参是稳定消息键，不再走引用锚点）。
class PartnerChatLocateQuotedMessage extends PartnerChatUiCommand {
  const PartnerChatLocateQuotedMessage(this.messageKey);

  /// 目标消息的稳定键（[PartnerMessage.stableTimestampKey]）。
  final String messageKey;
}
