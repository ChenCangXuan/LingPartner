/// 远控会话行摘要、流式七态、错误回执与显示格式化辅助。
library;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show immutable;

import '../../../remote/host_link.dart';

/// 会话行右侧的单一状态标记（闭集，优先级 待确认 > 运行中 > 未读 > 无）。
enum RemoteSessionRowMark { pending, running, unread, none }

/// 抽屉里的一行会话（由 [SessionSummary] 加上本机派生信息投影而来）。
///
/// **为什么不直接扩展上游 SessionSummary**：packages/dsh_client 是 vendored
/// 上游副本（契约 01 的 vendored 纪律），不能改；而抽屉需要的待确认数、未读水位、
/// 置顶/归档归属、所属工作区都不在 session/list 的字段里，只能在本工程侧派生。
@immutable
class RemoteSessionSummary {
  const RemoteSessionSummary({
    required this.sessionId,
    required this.title,
    required this.updatedAt,
    required this.running,
    required this.blank,
    this.pendingRequests = 0,
    this.latestSeq,
    this.lastSeenSeq,
    this.lastSeenAt,
    this.workspaceId,
    this.isPinned = false,
    this.isArchived = false,
    this.hasAttachments = false,
    this.readOnly = false,
    this.snippet,
    this.dispatchedParentId,
    this.parentTitle,
  });

  final String sessionId;

  /// 会话标题（上游投影里的 title；为空时由 [project] 回退成「会话 xxxx」。
  final String title;
  final DateTime updatedAt;
  final bool running;
  final bool blank;

  /// 这台电脑上等用户拍板的审批/提问条数（按会话归并 DshMux.pendingRequests）。
  final int pendingRequests;

  /// 该会话已知的最新事件序号（取 SessionProjections.asOfSeq，未知为 null）。
  final int? latestSeq;

  /// 本机记住的已读水位（事件序号）。
  final int? lastSeenSeq;

  /// 本机记住水位的时刻（用户最后一次读到该会话的时间）。
  final DateTime? lastSeenAt;

  /// 所属工作区 id（session/list 不给，由 workspace/follow 的 sessionIds 反查）。
  final String? workspaceId;
  final bool isPinned;
  final bool isArchived;
  final bool hasAttachments;

  /// 只读会话：电脑端离线、只能看不能发时为 true。
  final bool readOnly;

  /// 搜索命中片段。**仅搜索页使用**；抽屉会话行严格三段、不显示摘要。
  final String? snippet;

  /// 派发父会话 id（仅嵌套子会话非空，供抽屉家庭组折叠与搜索态副标题）。
  final String? dispatchedParentId;

  /// 派发父会话标题（跨区孤立子会话与筛选/搜索态用于展示来源）。
  final String? parentTitle;

  /// 是否为父会话派发出的嵌套子会话。
  bool get isDispatchedChild =>
      dispatchedParentId != null && dispatchedParentId!.trim().isNotEmpty;

  /// 未读标记：仅当「已知最新序号 > 已读水位」时为真。
  ///
  /// 上游 session/list 不提供逐条未读数，这里只表达「有未读」而不虚构条数；
  /// 拿不到序号或没写过水位时一律为 false——宁可少亮一个点，也不假装有未读。
  bool get hasUnread {
    final int? latest = latestSeq;
    final int? seen = lastSeenSeq;
    if (latest == null || seen == null) return false;
    return latest > seen;
  }

  /// 未读条数：上游无逐条未读数据，只能给出 0/1（见 [hasUnread]）。
  int get unreadCount => hasUnread ? 1 : 0;

  /// 行内单一状态标记的优先级：待确认 > 运行中 > 未读 > 无。
  RemoteSessionRowMark get mark {
    if (pendingRequests > 0) return RemoteSessionRowMark.pending;
    if (running) return RemoteSessionRowMark.running;
    if (hasUnread) return RemoteSessionRowMark.unread;
    return RemoteSessionRowMark.none;
  }

  /// 从上游会话行投影。其余参数都是「本机已知的旁路信息」。
  static RemoteSessionSummary project(
    SessionSummary s, {
    Set<String> pinnedSessionIds = const <String>{},
    Set<String> archivedSessionIds = const <String>{},
    Map<String, int> pendingBySession = const <String, int>{},
    Map<String, String> workspaceBySession = const <String, String>{},
    Map<String, int> lastSeenSeqBySession = const <String, int>{},
    Map<String, DateTime> lastSeenAtBySession = const <String, DateTime>{},
    String? dispatchedParentId,
    String? parentTitle,
    bool readOnly = false,
  }) {
    final String rawTitle = (s.title ?? '').trim();
    final int len = s.sessionId.length < 8 ? s.sessionId.length : 8;
    final int asOf = s.projections.asOfSeq;
    final String? cleanParent = (dispatchedParentId ?? s.parentSessionId)
        ?.trim();
    final String? effectiveParent =
        (cleanParent != null &&
            cleanParent.isNotEmpty &&
            cleanParent != s.sessionId)
        ? cleanParent
        : null;
    return RemoteSessionSummary(
      sessionId: s.sessionId,
      title: rawTitle.isEmpty
          ? '会话 ${s.sessionId.substring(0, len)}'
          : rawTitle,
      updatedAt: s.updatedAt,
      running: s.running,
      blank: s.blank,
      pendingRequests: pendingBySession[s.sessionId] ?? 0,
      latestSeq: asOf >= 0 ? asOf : null,
      lastSeenSeq: lastSeenSeqBySession[s.sessionId],
      lastSeenAt: lastSeenAtBySession[s.sessionId],
      workspaceId: workspaceBySession[s.sessionId],
      isPinned: pinnedSessionIds.contains(s.sessionId),
      isArchived: archivedSessionIds.contains(s.sessionId),
      readOnly: readOnly,
      dispatchedParentId: effectiveParent,
      parentTitle: (parentTitle ?? '').trim().isEmpty
          ? null
          : parentTitle!.trim(),
    );
  }

  RemoteSessionSummary copyWith({
    String? title,
    bool? running,
    bool? isPinned,
    bool? isArchived,
    int? pendingRequests,
    int? latestSeq,
    int? lastSeenSeq,
    DateTime? lastSeenAt,
    bool? hasAttachments,
    bool? readOnly,
    String? snippet,
    String? dispatchedParentId,
    String? parentTitle,
  }) {
    return RemoteSessionSummary(
      sessionId: sessionId,
      title: title ?? this.title,
      updatedAt: updatedAt,
      running: running ?? this.running,
      blank: blank,
      pendingRequests: pendingRequests ?? this.pendingRequests,
      latestSeq: latestSeq ?? this.latestSeq,
      lastSeenSeq: lastSeenSeq ?? this.lastSeenSeq,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      workspaceId: workspaceId,
      isPinned: isPinned ?? this.isPinned,
      isArchived: isArchived ?? this.isArchived,
      hasAttachments: hasAttachments ?? this.hasAttachments,
      readOnly: readOnly ?? this.readOnly,
      snippet: snippet ?? this.snippet,
      dispatchedParentId: dispatchedParentId ?? this.dispatchedParentId,
      parentTitle: parentTitle ?? this.parentTitle,
    );
  }
}

/// 顶栏与输入框模型胶囊的短名：只留模型末段，剥掉 `(effort).model` 尾巴。
///
/// 宿主回传的 `model` 可能是上游全名（如
/// `twa-trae/deepseek-v4.1-flash-max (xhigh).model`）：带 provider 前缀与
/// `(思考档).model` 后缀。胶囊空间只有几十 dp，直接拼会把整串塞进顶栏。
String formatRemoteModelName(String? rawModel) {
  final String raw = (rawModel ?? '').trim();
  if (raw.isEmpty) return '';
  String name = raw;
  final int slash = name.lastIndexOf('/');
  if (slash >= 0 && slash < name.length - 1) {
    name = name.substring(slash + 1);
  }
  name = name.replaceFirst(RegExp(r'\s*\([^()]*\)\s*\.model$'), '');
  if (name.toLowerCase().endsWith('.model')) {
    name = name.substring(0, name.length - '.model'.length);
  }
  return name.trim();
}

/// 模型胶囊的完整标签：短名 + 思考档（无思考档只给短名）。
String formatRemoteModelPillLabel(ModelSelection selection) {
  final String name = formatRemoteModelName(selection.model);
  final String effort = (selection.reasoningEffort ?? '').trim();
  if (name.isEmpty) return effort.isEmpty ? '默认模型' : effort;
  return effort.isEmpty ? name : '$name · $effort';
}

/// 将底层传输路径转换为面向用户的简洁标签（未测量时不虚构）。
String formatRemotePathBadge(String? rawPath) {
  final String normalized = (rawPath ?? '').trim().toLowerCase();
  return switch (normalized) {
    'lan' => 'LAN',
    'p2p' || 'direct' => 'P2P',
    'turn' => 'TURN',
    'relay' => 'Relay',
    _ => '未测量',
  };
}

/// 将底层传输路径转换为面向用户的通俗中文说明。
/// 协议短名由 formatRemotePathBadge 单独给出，这里不再重复，避免同屏出现两次。
String formatRemotePathDescription(String? rawPath) {
  final String normalized = (rawPath ?? '').trim().toLowerCase();
  return switch (normalized) {
    'lan' => '局域网直连',
    'p2p' || 'direct' => '点对点直连',
    'turn' => '中继转发',
    'relay' => '云端中继',
    _ => '未测量',
  };
}

/// 将回落原因翻译为人话。
String formatRemoteFallbackReason(String? reason) {
  return switch (reason) {
    'webrtcUnavailable' => '当前环境暂不支持点对点直连',
    'directFailed' => '点对点直连未通，已自动切至备用链路',
    'directTimeout' => '点对点直连超时，已自动切换',
    'directRecentlyFailed' => '近期直连不稳定，暂用备用链路',
    'turnUnavailable' => '未配置中继转发节点，已走云端中继',
    'turnFailed' => '中继转发建连失败，已走云端中继',
    'turnTimeout' => '中继转发超时，已走云端中继',
    'pathUnverified' => '直连路径校验未通过，已切至稳定链路',
    null || '' => '无回落',
    _ => reason,
  };
}

/// 将智能体预设 ID / 名称补充人话简介（突出 PTC 程序化工具调用等模式）。
String describeAgentPreset(AgentPresetInfo preset) {
  final String? explicit = preset.description?.trim();
  if (explicit != null && explicit.isNotEmpty) return explicit;
  final String lower = '${preset.id} ${preset.name ?? ''}'.toLowerCase();
  if (lower.contains('ptc') || lower.contains('programmatic')) {
    return '程序化工具调用模式（PTC）：支持在脚本里批量编排工具，适合复杂工程与数据分析';
  }
  if (lower.contains('lite') ||
      lower.contains('minimal') ||
      lower.contains('fast')) {
    return '精简模式：轻量上下文、响应更快，适合日常问答与小改动';
  }
  if (lower.contains('default') || lower.contains('standard')) {
    return '标准模式：通用对话与文件读写工具均衡配置';
  }
  return '电脑端预设配置（${preset.id}）';
}

/// 将智能体预设显示名整理成清晰中文/标题。
String labelAgentPreset(AgentPresetInfo preset) {
  final String? name = preset.name?.trim();
  if (name != null && name.isNotEmpty) return name;
  final String lower = preset.id.toLowerCase();
  if (lower.contains('ptc')) return 'PTC 模式 (${preset.id})';
  if (lower == 'default' || lower == 'standard') return '标准模式';
  if (lower.contains('lite') || lower.contains('minimal')) return '精简模式';
  return preset.id;
}

/// 会话内连接状态七态（方案 §3.5）。
enum RemoteStreamPhase {
  connecting,
  loading,
  streamBroken,
  reconnecting,
  stopping,
  offlineCache,
  backoff,
}

/// 前台流额度用尽时透传的错误码（端口与工作台共用同一个字符串）。
const String kForegroundBusyCode = 'FOREGROUND_STREAM_BUSY';

/// 前台流额度用尽时的一句人话：说的是「本机开太多」，不是「电脑坏了」。
const String kForegroundBusyText = '本机同时打开的会话太多，等一下再试';

/// 连接换代时端口收掉旧流的错误码（端口与工作台共用）。
const String kStreamRecycledCode = 'STREAM_RECYCLED';

/// 连接换代收流时的一句人话：说明会自动接上，不用用户动手。
const String kStreamRecycledText = '连接刚重建过，正在自动接回会话';

/// 状态词（顶部状态条左半）。
String formatRemoteStreamPhase(RemoteStreamPhase phase) {
  return switch (phase) {
    RemoteStreamPhase.connecting => '正在连接电脑…',
    RemoteStreamPhase.loading => '正在读取对话…',
    RemoteStreamPhase.streamBroken => '暂时收不到新消息',
    RemoteStreamPhase.reconnecting => '正在重新连接电脑…',
    RemoteStreamPhase.stopping => '正在停止当前会话…',
    RemoteStreamPhase.offlineCache => '当前离线',
    // 这一态同时覆盖「本机排不上号」与「链路断了待重试」两种情况，
    // 具体是哪种由右半句说明给出，别在这里写死成「电脑端正忙」。
    RemoteStreamPhase.backoff => '正在等待重试',
  };
}

/// 状态说明（顶部状态条右半，用户能看懂的一句话）。
String formatRemoteStreamPhaseDetail(RemoteStreamPhase phase) {
  return switch (phase) {
    RemoteStreamPhase.connecting => '首次建立隧道',
    RemoteStreamPhase.loading => '已连接，首屏还没有缓存',
    RemoteStreamPhase.streamBroken => '已显示最后读到的内容',
    RemoteStreamPhase.reconnecting => '连接被重建，正在恢复会话',
    RemoteStreamPhase.stopping => '停止请求已提交，等待电脑回执',
    RemoteStreamPhase.offlineCache => '下面是上次读过的内容',
    RemoteStreamPhase.backoff => '稍后自动继续',
  };
}

/// 状态条动作标签（返回 null 表示该态无动作）。
String? formatRemoteStreamPhaseAction(RemoteStreamPhase phase) {
  return switch (phase) {
    RemoteStreamPhase.connecting => '取消连接',
    RemoteStreamPhase.loading => null,
    RemoteStreamPhase.streamBroken => '重试',
    RemoteStreamPhase.reconnecting => null,
    RemoteStreamPhase.stopping => null,
    RemoteStreamPhase.offlineCache => '重试',
    RemoteStreamPhase.backoff => '立即重试',
  };
}

/// 当前流占用与上限。任一值缺失时返回「尚未获取」。
String formatStreamBudget({int? leased, int? ceiling}) {
  if (leased == null || ceiling == null) return '尚未获取';
  return '$leased / $ceiling';
}

/// 把连接失败翻译成用户能看懂的一句话，绝不拼接原始 message 或内部错误码。
String formatRemoteStreamFailure(Object error) {
  if (error is HostLinkError) {
    // 本机额度排不上号（不是链路坏）与连接换代收流，各说各的一句，
    // 别都塞进「电脑端正忙」里让用户分不清该等还是该查网络。
    if (error.code == kForegroundBusyCode) return kForegroundBusyText;
    if (error.code == kStreamRecycledCode) return kStreamRecycledText;
    return switch (error.kind) {
      HostLinkErrorKind.hostOffline => '电脑不在线',
      HostLinkErrorKind.authRequired => '需要重新登录电脑端账号',
      HostLinkErrorKind.identityMismatch => '电脑身份校验没通过',
      HostLinkErrorKind.incompatible => '电脑端版本过旧',
      HostLinkErrorKind.notConfigured => '还没有选定电脑',
      _ => '连接电脑失败，可稍后重试',
    };
  }
  return '连接电脑失败，可稍后重试';
}

/// 五处失败可见的位置（契约 08 §8.17.7）。
enum RemoteFailureSlot { send, page, stream, modelCatalog, upload }

class RemoteFailureReceipt {
  const RemoteFailureReceipt({
    required this.slot,
    required this.text,
    required this.retryable,
    this.actionId,
    this.actionLabel,
  });

  final RemoteFailureSlot slot;
  final String text;
  final bool retryable;

  /// 未决发送动作号：有值时回执按钮不是重发，而是核对这条发送结果。
  final String? actionId;

  /// 回执动作按钮文案（为空时沿用「重试」）。
  final String? actionLabel;
}

/// 仅用于模拟器视觉取证的七态快照，不参与产品逻辑。
@immutable
class RemoteWorkbenchDebugState {
  const RemoteWorkbenchDebugState({
    this.phase,
    this.detail,
    this.hasContent = false,
    this.readOnlyReason,
    this.gapNotice,
    this.receipt,
    this.sessionId,
  });

  final RemoteStreamPhase? phase;
  final String? detail;
  final bool hasContent;
  final String? readOnlyReason;
  final String? gapNotice;
  final RemoteFailureReceipt? receipt;
  final String? sessionId;
}
