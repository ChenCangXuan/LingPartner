library;

import '../../remote/host_ask_bridge.dart'
    show
        HostAskEntry,
        HostAskKind,
        HostAskOption,
        HostAskQuestion,
        HostAskRequest,
        HostAskStatus;
import '../../writechain/approval_layers.dart' show ApprovalLayer;
import 'partner_context_anchor.dart';
import '../partner_write_flow.dart' show ConfirmCardState;

/// 卡片状态（与桥的 `HostAskStatus` 一一对应，但这里只关心怎么画）。
enum HostAskCardPhase {
  /// 还等着用户回答。
  pending('pending'),

  /// 已经答过了（宿主确认收到）。
  answered('answered'),

  /// 已提交，但还缺宿主的最终确认。
  submitted('submitted'),

  /// 这条已经失效：宿主撤回了，或者连接断了以后它不再等待。
  expired('expired');

  const HostAskCardPhase(this.wire);

  final String wire;
}

/// 一个问题里的一个选项。
class HostAskCardOption {
  const HostAskCardOption({required this.label, this.description});

  final String label;
  final String? description;
}

/// 待答的一个问题。
class HostAskCardQuestion {
  const HostAskCardQuestion({
    required this.id,
    required this.question,
    this.header,
    this.detail,
    this.options = const <HostAskCardOption>[],
    this.multiSelect = false,
  });

  final String id;
  final String question;
  final String? header;
  final String? detail;
  final List<HostAskCardOption> options;
  final bool multiSelect;
}

/// 一张待答卡的全部输入（**中立模型**，页面从桥的条目映射过来）。
class HostAskCardModel {
  const HostAskCardModel({
    required this.eventId,
    required this.kind,
    required this.layerLabel,
    required this.summary,
    this.toolName,
    this.questions = const <HostAskCardQuestion>[],
    this.phase = HostAskCardPhase.pending,
    this.answeredLabel,
  });

  /// 幂等键：宿主重投同一个事件时它是同一个值，卡片靠它定位。
  final String eventId;

  /// `approval` / `question`（宿主事件的两类，不是审批层）。
  final String kind;

  /// 给人看的层名：「执行审批」/「澄清提问」。
  final String layerLabel;

  /// 伙伴口吻的一句话（不是宿主原文）。
  final String summary;

  final String? toolName;
  final List<HostAskCardQuestion> questions;
  final HostAskCardPhase phase;

  /// 用户答了什么（`answered` 态显示）。
  final String? answeredLabel;

  bool get isPending => phase == HostAskCardPhase.pending;
  bool get isApproval => kind == 'approval';
}

/// 已知宿主工具名到用户动作名的映射；未列出的工具不猜细节。
const Map<String, String> _knownToolActionLabels = <String, String>{
  'shell_run': '运行命令',
  'run_shell': '运行命令',
  'run_cmd': '运行命令',
  'bash': '运行命令',
  'shell': '运行命令',
  'terminal': '运行命令',
  'exec_command': '运行命令',
  'android_shell': '运行命令',
  'run_code': '运行代码',
  'write_file': '写入文件',
  'file_write': '写入文件',
  'create_file': '新建文件',
  'edit': '修改文件',
  'edit_file': '修改文件',
  'apply_patch': '修改文件',
  'delete_file': '删除文件',
  'remove_file': '删除文件',
  'read_file': '读取文件',
  'file_read': '读取文件',
  'view_file': '读取文件',
};

/// 审批请求首屏的真实动作名。
///
/// 已知工具用动作名；没有对应动作时，用已知说明或「电脑请求执行操作」，
/// 不把 `shell_run` 一类工程名当成用户要做的动作，也不猜命令细节。
String hostAskActionLabel(HostAskRequest ask) {
  if (ask.kind != HostAskKind.approval) return ask.summary;
  final String? tool = ask.toolName?.trim().toLowerCase();
  final String reason = ask.reason?.trim() ?? '';
  if (tool != null && tool.isNotEmpty) {
    final String? mapped = _knownToolActionLabels[tool];
    if (mapped != null) return mapped;
  }
  if (reason.isNotEmpty) return reason;
  final String summary = ask.summary.trim();
  if (summary.isNotEmpty &&
      (tool == null || tool.isEmpty || !summary.toLowerCase().contains(tool))) {
    return summary;
  }
  return '电脑请求执行操作';
}

/// 审批动作的后果说明：允许什么、不允许什么，按已知动作名说清。
String hostAskApprovalConsequence(HostAskRequest ask) {
  final String action = hostAskActionLabel(ask);
  final String effect = switch (action) {
    '运行命令' => '运行这条命令',
    '运行代码' => '运行这段代码',
    '写入文件' || '新建文件' || '修改文件' => '改动这个文件',
    '删除文件' => '删除这个文件',
    '读取文件' => '读取这个文件',
    _ => '执行这次操作',
  };
  return '允许这一次，电脑会$effect；不允许则不会执行。';
}

/// 只留待答条目、按 eventId 去重、按收到时间倒序（顶层纯函数，便于单测）。
List<HostAskEntry> pendingHostAsks(List<HostAskEntry> entries) {
  final Map<String, HostAskEntry> byId = <String, HostAskEntry>{};
  for (final HostAskEntry entry in entries) {
    if (!entry.isPending) continue;
    final String eventId = entry.request.eventId;
    if (eventId.isEmpty || byId.containsKey(eventId)) continue;
    byId[eventId] = entry;
  }
  final List<HostAskEntry> out = byId.values.toList()
    ..sort(
      (HostAskEntry a, HostAskEntry b) =>
          b.request.receivedAt.compareTo(a.request.receivedAt),
    );
  return List<HostAskEntry>.unmodifiable(out);
}

/// 待处理页展示仍需留意的条目：待答，以及已提交但还没收到电脑确认的条目。
List<HostAskEntry> visibleHostAsks(List<HostAskEntry> entries) {
  final Map<String, HostAskEntry> byId = <String, HostAskEntry>{};
  for (final HostAskEntry entry in entries) {
    final String eventId = entry.request.eventId;
    if (eventId.isEmpty) continue;
    if (entry.status != HostAskStatus.pending &&
        entry.status != HostAskStatus.submitted) {
      continue;
    }
    final HostAskEntry? previous = byId[eventId];
    if (previous == null || (previous.isPending && !entry.isPending)) {
      byId[eventId] = entry;
    }
  }
  final List<HostAskEntry> out = byId.values.toList()
    ..sort(
      (HostAskEntry a, HostAskEntry b) =>
          b.request.receivedAt.compareTo(a.request.receivedAt),
    );
  return List<HostAskEntry>.unmodifiable(out);
}

/// 桥条目 → 卡片中立模型（字段映射与对话页一致，只读不改那一页）。
HostAskCardModel hostAskCardModelOf(HostAskEntry entry) {
  final HostAskRequest ask = entry.request;
  return HostAskCardModel(
    eventId: ask.eventId,
    kind: ask.kind.wire,
    layerLabel: ask.layer == ApprovalLayer.executionApproval ? '执行审批' : '澄清提问',
    summary: ask.summary,
    toolName: ask.toolName,
    phase: switch (entry.status) {
      HostAskStatus.pending => HostAskCardPhase.pending,
      HostAskStatus.answered => HostAskCardPhase.answered,
      HostAskStatus.submitted => HostAskCardPhase.submitted,
      HostAskStatus.expired => HostAskCardPhase.expired,
    },
    answeredLabel: entry.answeredLabel,
    questions: <HostAskCardQuestion>[
      for (final HostAskQuestion q in ask.questions)
        HostAskCardQuestion(
          id: q.id,
          question: q.question,
          header: q.header,
          detail: q.detail,
          multiSelect: q.multiSelect,
          options: <HostAskCardOption>[
            for (final HostAskOption option in q.options)
              HostAskCardOption(
                label: option.label,
                description: option.description,
              ),
          ],
        ),
    ],
  );
}

/// 为一条待处理提问/审批构造「问伙伴」纯引用锚点。
PartnerContextAnchor hostAskContextAnchorOf(HostAskEntry entry) {
  final HostAskRequest ask = entry.request;
  final bool isApproval = ask.kind == HostAskKind.approval;
  final String? fallback = isApproval
      ? (ask.reason?.trim().isNotEmpty == true
            ? ask.reason!.trim()
            : (ask.toolName != null ? '等待放行工具：${ask.toolName}' : null))
      : (ask.questions.isNotEmpty
            ? ask.questions.map((HostAskQuestion q) => q.question).join('\n')
            : null);
  return PartnerContextAnchor(
    kind: PartnerContextAnchorKind.hostAsk,
    targetId: ask.eventId,
    badgeLabel: isApproval ? '执行审批' : '澄清提问',
    title: ask.summary,
    subtitle: isApproval
        ? ask.toolName
        : (ask.questions.isNotEmpty ? ask.questions.first.header : null),
    fallbackSnapshot: fallback,
  );
}

/// 为一条写链业务变更提案构造「问伙伴」纯引用锚点。
PartnerContextAnchor proposalContextAnchorOf(ConfirmCardState card) {
  final StringBuffer fallback = StringBuffer();
  if (card.summary.folderOrList != null &&
      card.summary.folderOrList!.trim().isNotEmpty) {
    fallback.write('位置：${card.summary.folderOrList!.trim()}');
  }
  if (card.summary.keyDifference != null &&
      card.summary.keyDifference!.trim().isNotEmpty) {
    if (fallback.isNotEmpty) fallback.write('\n');
    fallback.write('变更：${card.summary.keyDifference!.trim()}');
  }
  return PartnerContextAnchor(
    kind: PartnerContextAnchorKind.proposal,
    targetId: card.planId,
    badgeLabel: '业务变更',
    title: card.summary.title,
    subtitle: '${card.summary.stepCount} 步待确认',
    fallbackSnapshot: fallback.isEmpty ? null : fallback.toString(),
  );
}
