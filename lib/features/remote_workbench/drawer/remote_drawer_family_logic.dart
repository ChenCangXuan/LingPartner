/// 远控工作台会话抽屉的纯逻辑模块：时间分桶、状态文案、父子家庭组构建与交接链提取。
library;

import 'dart:math' as math;

import '../../../core/theme/app_spacing.dart';
import '../models/remote_session_models.dart';
import '../models/remote_session_summary.dart';

/// 抽屉刷新节拍：打开期间每 15 秒拉一次会话列表（任务书 §4.1.6）。
const Duration kRemoteDrawerRefreshInterval = Duration(seconds: 15);

/// 抽屉会话行高只有两档（契约 §8.17.2「行高」）：单行档直接沿用全站字段行高令牌
/// [AppSpacing.dateFieldRowHeight]（44dp）——整行本身是 InkWell 热区，不需要再撑到 48dp；
/// 工作区文件夹行、分组头行、会话行（含选中态与缩进子项）与「展开其余 N 个」控制行
/// 一律取这同一个令牌，列表节奏逐行等高。两行档只留给行内有第二行文字的选择器。
/// 仓内禁止出现第三个行高值。
const double kRemoteDrawerRowHeightSingleLine = AppSpacing.dateFieldRowHeight;
const double kRemoteDrawerRowHeightTwoLine = 62.0;

/// 左侧槽道几何（契约 §8.17.2「左侧槽道」「状态点」）：状态点直径 6dp，
/// 圆心距行卡左内缘 8dp；工作区文件夹图标 16dp 与状态点圆心同一竖线（16 = 2 × 8）。
const double kRemoteDrawerStatusDotDiameter = AppSpacing.s1_5;
const double kRemoteDrawerStatusDotCenterInset = AppSpacing.sm;
const double kRemoteDrawerFolderIconSize = AppSpacing.lg;
const double kRemoteDrawerLeftChannelSlotWidth = kRemoteDrawerFolderIconSize;

/// 子会话相对一级行的右退避量（28dp）：使父子竖实线精确落在父标题左缘（32dp），
/// 与最外侧 16dp 会话接续虚线槽形成清晰的两级缩进。
const double kRemoteDrawerChildIndent =
    AppSpacing.sm + kRemoteDrawerLeftChannelSlotWidth + AppSpacing.xs;

/// 空心状态点描边宽度（1dp 令牌，非魔法数字）。
const double kRemoteDrawerStatusHollowStroke = AppSpacing.hairline;

/// 单个父会话下默认展示的子会话上限（与原生会话 5 条水位一致）。
const int kRemoteDrawerDefaultVisibleChildCount = 5;

/// 子会话水位「全部展开」哨兵值（语义等价于无上限）。
const int kRemoteDrawerChildLimitAll = 0x3fffffff;

/// 单个父会话的子会话折叠切片结果。
class RemoteFamilyChildSlice {
  const RemoteFamilyChildSlice({
    required this.visible,
    required this.hiddenCount,
    required this.baselineCount,
    required this.effectiveLimit,
    required this.canCollapse,
  });

  final List<RemoteSessionSummary> visible;
  final int hiddenCount;
  final int baselineCount;
  final int effectiveLimit;
  final bool canCollapse;

  bool get hasToggle => hiddenCount > 0 || canCollapse;
}

bool _remoteChildNeedsAttention(
  RemoteSessionSummary child,
  String? activeSessionId,
) {
  return child.running ||
      child.pendingRequests > 0 ||
      (activeSessionId != null && child.sessionId == activeSessionId);
}

/// 需要自动保底展露的子会话水位：若后方存在运行中、待处理或当前打开的子会话，
/// 水位至少托举到该条位置，确保不隐藏用户正在关注的子会话。
int requiredRemoteChildWatermark(
  List<RemoteSessionSummary> children, {
  String? activeSessionId,
}) {
  int required = 0;
  for (int i = 0; i < children.length; i += 1) {
    if (_remoteChildNeedsAttention(children[i], activeSessionId)) {
      required = i + 1;
    }
  }
  return required;
}

/// 计算父会话下当前应展示的子会话切片、剩余隐藏条数与可收起状态。
RemoteFamilyChildSlice sliceRemoteFamilyChildren(
  List<RemoteSessionSummary> children, {
  int? storedLimit,
  String? activeSessionId,
}) {
  final int baseline = math.max(
    kRemoteDrawerDefaultVisibleChildCount,
    requiredRemoteChildWatermark(children, activeSessionId: activeSessionId),
  );
  final int stored =
      (storedLimit != null &&
          storedLimit >= kRemoteDrawerDefaultVisibleChildCount)
      ? storedLimit
      : kRemoteDrawerDefaultVisibleChildCount;
  final int effective = math.max(baseline, stored);
  final int collapsedVisibleCount = math.min(children.length, baseline);
  final int visibleCount = math.min(children.length, effective);
  final int collapsedHidden = children.length - collapsedVisibleCount;
  final int hidden = children.length - visibleCount;
  final bool canCollapse =
      collapsedHidden > 0 && visibleCount > collapsedVisibleCount;
  return RemoteFamilyChildSlice(
    visible: visibleCount == children.length
        ? children
        : children.sublist(0, visibleCount),
    hiddenCount: hidden,
    baselineCount: baseline,
    effectiveLimit: effective,
    canCollapse: canCollapse,
  );
}

/// 点击「展开其余 N 个子会话」后的下一档水位：剩余不超过 5 条直达全展开，否则 +5。
int nextRemoteFamilyChildLimit({
  required int effectiveLimit,
  required int hiddenCount,
}) {
  return hiddenCount <= kRemoteDrawerDefaultVisibleChildCount
      ? kRemoteDrawerChildLimitAll
      : effectiveLimit + kRemoteDrawerDefaultVisibleChildCount;
}

/// 所有运行中会话均获得呼吸名额（不再受同屏数量上限截断）。
Set<String> remoteDrawerBreathingSessionIds(
  Iterable<RemoteSessionSummary> orderedRows,
) {
  final Set<String> ids = <String>{};
  for (final RemoteSessionSummary s in orderedRows) {
    if (s.mark != RemoteSessionRowMark.running) continue;
    ids.add(s.sessionId);
  }
  return ids;
}

/// 会话行时间：与电脑端同一套相对时间文案（刚刚 / N 分钟前 / N 小时前 / N 天前）。
///
/// 入口先 `.toLocal()`：`updatedAt` 可能被写成 UTC，不转会整体偏一个时区差。
/// 时间戳缺失（epoch 0）返回空串，调用方不渲染时间节点；未来时间按「刚刚」处理；
/// 天数不设上限。
String formatRemoteSessionRowTime(DateTime updatedAt, {DateTime? now}) {
  if (updatedAt.millisecondsSinceEpoch == 0) return '';
  final DateTime at = updatedAt.toLocal();
  final DateTime current = (now ?? DateTime.now()).toLocal();
  final Duration elapsed = current.difference(at);
  if (elapsed.isNegative) return '刚刚';
  if (elapsed.inMinutes < 1) return '刚刚';
  if (elapsed.inHours < 1) return '${elapsed.inMinutes} 分钟前';
  if (elapsed.inDays < 1) return '${elapsed.inHours} 小时前';
  return '${elapsed.inDays} 天前';
}

/// 会话行状态标记的文案（闭集）。
String formatRemoteSessionMark(RemoteSessionRowMark mark) {
  return switch (mark) {
    RemoteSessionRowMark.pending => '待处理',
    RemoteSessionRowMark.running => '运行中',
    RemoteSessionRowMark.unread => '未读',
    RemoteSessionRowMark.none => '',
  };
}

/// 父子家庭组（Family Group）：抽屉与顶栏切换器共用同一套分组排序模型。
class RemoteSessionFamilyGroup {
  const RemoteSessionFamilyGroup({
    required this.parent,
    required this.children,
  });

  final RemoteSessionSummary parent;
  final List<RemoteSessionSummary> children;

  /// 父会话或任一子会话置顶时，整个家族一并置顶，避免子置顶破坏父子归属。
  bool get isPinned =>
      parent.isPinned ||
      children.any((RemoteSessionSummary c) => c.isPinned);

  bool get isActive =>
      parent.running ||
      parent.pendingRequests > 0 ||
      children.any(
        (RemoteSessionSummary c) => c.running || c.pendingRequests > 0,
      );

  int get activeChildCount => children
      .where((RemoteSessionSummary c) => c.running || c.pendingRequests > 0)
      .length;

  DateTime get latestUpdatedAt {
    DateTime best = parent.updatedAt;
    for (final RemoteSessionSummary c in children) {
      if (c.updatedAt.isAfter(best)) best = c.updatedAt;
    }
    return best;
  }
}

/// 将平铺会话列表按「父子成组、组内按时间倒序、家族间置顶优先与最新活跃倒序」组织为家庭组。
///
/// 防护二跳及以上祖先链（`A -> B -> C`）：沿父链向上解析至最远可见祖先（防环最多 16 跳），
/// 确保孙节点归并到根家族 `A` 下而不被跳过的中间节点吞没。
List<RemoteSessionFamilyGroup> buildRemoteSessionFamilies(
  List<RemoteSessionSummary> allEntries, {
  Set<String> subagentSessionIds = const <String>{},
}) {
  // 兜底守卫（契约 08 §8.17.2）：网关已滤子代理，归组层再滤一次，防旁路直调漏网。
  final List<RemoteSessionSummary> entries = <RemoteSessionSummary>[
    for (final RemoteSessionSummary s in allEntries)
      if (!subagentSessionIds.contains(s.sessionId)) s,
  ];
  final Map<String, RemoteSessionSummary> byId =
      <String, RemoteSessionSummary>{
        for (final RemoteSessionSummary s in entries) s.sessionId: s,
      };
  final Map<String, List<RemoteSessionSummary>> childrenByRoot =
      <String, List<RemoteSessionSummary>>{};
  final Set<String> attachedChildIds = <String>{};

  String? resolveUltimateVisibleRoot(RemoteSessionSummary s) {
    String? cur = s.dispatchedParentId?.trim();
    if (cur == null || cur.isEmpty || cur == s.sessionId) return null;
    final Set<String> visited = <String>{s.sessionId};
    String? lastVisible;
    for (int hop = 0; hop < 16; hop++) {
      if (cur == null || cur.isEmpty || visited.contains(cur)) break;
      visited.add(cur);
      final RemoteSessionSummary? target = byId[cur];
      if (target == null) break;
      lastVisible = target.sessionId;
      cur = target.dispatchedParentId?.trim();
    }
    return lastVisible;
  }

  for (final RemoteSessionSummary s in entries) {
    final String? rootId = resolveUltimateVisibleRoot(s);
    if (rootId == null || rootId == s.sessionId) continue;
    childrenByRoot
        .putIfAbsent(rootId, () => <RemoteSessionSummary>[])
        .add(s);
    attachedChildIds.add(s.sessionId);
  }

  final List<RemoteSessionFamilyGroup> groups = <RemoteSessionFamilyGroup>[];
  for (final RemoteSessionSummary s in entries) {
    if (attachedChildIds.contains(s.sessionId)) continue;
    final List<RemoteSessionSummary> kids = <RemoteSessionSummary>[
      ...?childrenByRoot[s.sessionId],
    ]..sort((RemoteSessionSummary a, RemoteSessionSummary b) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        final int byTime = b.updatedAt.compareTo(a.updatedAt);
        if (byTime != 0) return byTime;
        return a.sessionId.compareTo(b.sessionId);
      });
    groups.add(
      RemoteSessionFamilyGroup(
        parent: s,
        children: List<RemoteSessionSummary>.unmodifiable(kids),
      ),
    );
  }

  groups.sort((RemoteSessionFamilyGroup a, RemoteSessionFamilyGroup b) {
    if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
    final int byTime = b.latestUpdatedAt.compareTo(a.latestUpdatedAt);
    if (byTime != 0) return byTime;
    return a.parent.sessionId.compareTo(b.parent.sessionId);
  });
  return groups;
}

/// 提取与当前激活会话同工作区、且在列表中可见的主控交接链（因果顺序：旧 -> 新）。
///
/// 跨工作区派发与普通无交接会话不纳入，常态返回空列表，保持左侧零标记。
List<String> extractActiveRemoteHandoffChain({
  required String? activeSessionId,
  required List<RemoteSessionSummary> visibleRootSessions,
  required Map<String, String> handoffForward,
}) {
  final String focus = (activeSessionId ?? '').trim();
  if (focus.isEmpty || handoffForward.isEmpty || visibleRootSessions.isEmpty) {
    return const <String>[];
  }
  final Map<String, RemoteSessionSummary> byId = <String, RemoteSessionSummary>{
    for (final RemoteSessionSummary s in visibleRootSessions) s.sessionId: s,
  };
  final RemoteSessionSummary? focusSummary = byId[focus];
  if (focusSummary == null) return const <String>[];
  final String focusWs = (focusSummary.workspaceId ?? '').trim();

  final Map<String, String> handoffBackward = <String, String>{};
  for (final MapEntry<String, String> e in handoffForward.entries) {
    final String from = e.key.trim();
    final String to = e.value.trim();
    if (from.isNotEmpty && to.isNotEmpty && from != to) {
      handoffBackward[to] = from;
    }
  }

  final List<String> older = <String>[];
  final Set<String> visitedBack = <String>{focus};
  String? cur = handoffBackward[focus];
  for (int hop = 0; hop < 32 && cur != null && !visitedBack.contains(cur); hop++) {
    visitedBack.add(cur);
    older.add(cur);
    cur = handoffBackward[cur];
  }
  final List<String> newer = <String>[];
  final Set<String> visitedFwd = <String>{...visitedBack};
  cur = handoffForward[focus]?.trim();
  for (int hop = 0;
      hop < 32 && cur != null && cur.isNotEmpty && !visitedFwd.contains(cur);
      hop++) {
    visitedFwd.add(cur);
    newer.add(cur);
    cur = handoffForward[cur]?.trim();
  }

  final List<String> fullChain = <String>[...older.reversed, focus, ...newer];
  final List<String> visibleSameWs = <String>[
    for (final String id in fullChain)
      if (byId.containsKey(id) &&
          (focusWs.isEmpty || (byId[id]!.workspaceId ?? '').trim() == focusWs))
        id,
  ];
  return visibleSameWs.length >= 2 ? visibleSameWs : const <String>[];
}

/// 当前工作区 + 归档开关下可见的会话行。
List<RemoteSessionSummary> scopeRemoteDrawerEntries(
  List<RemoteSessionSummary> allEntries, {
  required String? workspaceId,
  required bool showArchived,
  Set<String> subagentSessionIds = const <String>{},
}) {
  // 兜底守卫（契约 08 §8.17.2）：与归组层同源，行级作用域也剔掉子代理。
  return <RemoteSessionSummary>[
    for (final RemoteSessionSummary s in allEntries)
      if (!subagentSessionIds.contains(s.sessionId) &&
          (workspaceId == null ||
              workspaceId.isEmpty ||
              s.workspaceId == workspaceId) &&
          (showArchived || !s.isArchived))
        s,
  ];
}

/// 四筛选各自带条数：在当前工作区上下文里统计。
List<({String label, int index, int count})> countRemoteDrawerFilters(
  List<RemoteSessionSummary> scoped,
) {
  return <({String label, int index, int count})>[
    (label: '全部', index: 0, count: scoped.length),
    (
      label: '运行中',
      index: 1,
      count: scoped.where((RemoteSessionSummary s) => s.running).length,
    ),
    (
      label: '待处理',
      index: 2,
      count: scoped
          .where((RemoteSessionSummary s) => s.pendingRequests > 0)
          .length,
    ),
    (
      label: '未读',
      index: 3,
      count: scoped.where((RemoteSessionSummary s) => s.hasUnread).length,
    ),
  ];
}

/// 通过筛选的会话，置顶在前、其余按最近活动倒序。
List<RemoteSessionSummary> sortVisibleRemoteDrawerEntries(
  List<RemoteSessionSummary> scoped,
  RemoteDrawerFilterSet filter,
) {
  final List<RemoteSessionSummary> out =
      <RemoteSessionSummary>[
        for (final RemoteSessionSummary s in scoped)
          if (filter.matches(s)) s,
      ]..sort((RemoteSessionSummary a, RemoteSessionSummary b) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        return b.updatedAt.compareTo(a.updatedAt);
      });
  return out;
}

/// 搜索或单状态扁平态下的父来源展示名。
String remoteDrawerParentDisplayTitle(RemoteSessionSummary s) {
  final String? title = s.parentTitle?.trim();
  if (title != null && title.isNotEmpty) return title;
  final String? id = s.dispatchedParentId?.trim();
  if (id == null || id.isEmpty) return '';
  return id.length <= 8 ? id : id.substring(0, 8);
}

/// 工作区简称：沿用切换器同一份偏好数据，找不到归属时只显示时间。
String remoteDrawerWorkspaceDisplayTitle(
  RemoteSessionSummary s,
  List<RemoteWorkspacePreference> workspacePreferences,
) {
  final String? id = s.workspaceId;
  if (id == null || id.isEmpty) return '';
  for (final RemoteWorkspacePreference pref in workspacePreferences) {
    if (pref.isAll || pref.workspaceId != id) continue;
    return pref.displayTitle;
  }
  return '';
}

/// 副标题口径：工作区简称 + 时间；没有工作区归属时只有时间。
///
/// [now] 供拖拽总览态传入冻结的时间基准：拖拽期间行时间文案不随真实时钟变字，
/// 退出后回到实时重算。
String remoteDrawerWorkspaceSubtitle(
  RemoteSessionSummary s,
  List<RemoteWorkspacePreference> workspacePreferences, {
  DateTime? now,
}) {
  final String workspace = remoteDrawerWorkspaceDisplayTitle(
    s,
    workspacePreferences,
  );
  final String time = formatRemoteSessionRowTime(s.updatedAt, now: now);
  if (workspace.isEmpty) return time;
  if (time.isEmpty) return workspace;
  return '$workspace · $time';
}

/// 远控抽屉常驻工作区文件夹分区（对齐电脑端侧栏：工作区文件夹常驻展示，不再按天分桶）。
class RemoteDrawerWorkspaceBucket {
  const RemoteDrawerWorkspaceBucket({
    required this.workspaceId,
    required this.rawWorkspaceId,
    required this.label,
    required this.hasActive,
    required this.families,
    required this.flatRows,
  });

  /// 塌缩后的分组键：查得到工作区清单时等于真实 id，否则是空串兜底桶。
  final String workspaceId;

  /// 原始工作区 id：排序、落点与次级稳定键都读它，不读塌缩键。
  ///
  /// 兜底桶（会话的工作区不在当前清单里）为空串，它恒垫底、不参与拖拽与记忆写入。
  final String rawWorkspaceId;

  final String label;
  final bool hasActive;
  final List<RemoteSessionFamilyGroup> families;
  final List<RemoteSessionSummary> flatRows;

  int get totalCount => families.isNotEmpty
      ? families.fold<int>(
          0,
          (int sum, RemoteSessionFamilyGroup g) => sum + 1 + g.children.length,
        )
      : flatRows.length;

  /// 桶内最新活动时间：排序「最近活动倒序」的口径。
  ///
  /// 取桶内最大值而不是 `families.first`：家族先按置顶与时间排过序，首个家族可能是
  /// 一个很早的置顶家族，拿它比会让同桶顺序随置顶翻转。
  DateTime get latestActivityAt {
    DateTime best = DateTime.fromMillisecondsSinceEpoch(0);
    for (final RemoteSessionFamilyGroup g in families) {
      final DateTime at = g.latestUpdatedAt;
      if (at.isAfter(best)) best = at;
    }
    for (final RemoteSessionSummary s in flatRows) {
      if (s.updatedAt.isAfter(best)) best = s.updatedAt;
    }
    return best;
  }
}

/// 工作区渲染顺序的三段判据（方案 §4.2），三处共用同一份投影：
/// 抽屉树、顶部工作区选择器、工作区管理页都走它。
///
/// 段位：0 活跃置顶 / 1 用户顺序 / 2 未排序 / 3 无归属兜底桶。
class RemoteWorkspaceOrderProjection {
  const RemoteWorkspaceOrderProjection({
    this.order = const <String>[],
    this.activeIds = const <String>{},
  });

  /// 没有用户顺序、也没有活跃态时的空投影。
  static const RemoteWorkspaceOrderProjection empty =
      RemoteWorkspaceOrderProjection();

  /// 用户拖过的显式顺序（工作区原始 id 数组）。
  final List<String> order;

  /// 当前活跃（有进行中或待处理会话）的工作区 id。
  final Set<String> activeIds;

  int tierOf(String rawWorkspaceId, {bool hasActive = false}) {
    if (rawWorkspaceId.isEmpty) return 3;
    if (hasActive || activeIds.contains(rawWorkspaceId)) return 0;
    return indexOf(rawWorkspaceId) >= 0 ? 1 : 2;
  }

  /// 用户顺序里的下标；没排过返回 -1。
  int indexOf(String rawWorkspaceId) => order.indexOf(rawWorkspaceId);
}

/// 工作区块比较器：活跃置顶 → 用户顺序 → 未排序，无归属兜底桶恒垫底。
///
/// 抽成一份而不是两次 `sort`（活跃段一次、用户顺序一次），否则 15 秒刷新时活跃态
/// 翻转会让同一工作区在两段之间来回跳。`List.sort` 不稳定，因此补一个稳定的次级
/// 键（`rawWorkspaceId` 字典序），同时间值的工作区才不会随重建抖动。
int Function(RemoteDrawerWorkspaceBucket, RemoteDrawerWorkspaceBucket)
workspaceComparator({
  required List<String> order,
  DateTime Function(RemoteDrawerWorkspaceBucket bucket)? timeOf,
  String Function(RemoteDrawerWorkspaceBucket bucket)? rawId,
}) {
  final DateTime Function(RemoteDrawerWorkspaceBucket) at =
      timeOf ?? (RemoteDrawerWorkspaceBucket b) => b.latestActivityAt;
  final String Function(RemoteDrawerWorkspaceBucket) idOf =
      rawId ?? (RemoteDrawerWorkspaceBucket b) => b.rawWorkspaceId;
  final RemoteWorkspaceOrderProjection projection =
      RemoteWorkspaceOrderProjection(order: order);
  return (RemoteDrawerWorkspaceBucket a, RemoteDrawerWorkspaceBucket b) {
    final String ra = idOf(a);
    final String rb = idOf(b);
    final int ta = projection.tierOf(ra, hasActive: a.hasActive);
    final int tb = projection.tierOf(rb, hasActive: b.hasActive);
    if (ta != tb) return ta.compareTo(tb);
    if (ta == 0 || ta == 1) {
      // 活跃段与用户顺序段都取用户顺序投影：order 里有的按数组顺序，没有的排其后。
      final int ia = projection.indexOf(ra);
      final int ib = projection.indexOf(rb);
      if (ia != ib) {
        if (ia < 0) return 1;
        if (ib < 0) return -1;
        return ia.compareTo(ib);
      }
    }
    final int byTime = at(b).compareTo(at(a));
    if (byTime != 0) return byTime;
    return ra.compareTo(rb);
  };
}

/// 工作区清单（含「全部对话」虚拟项）按同一份三段投影排序；虚拟项恒在首位。
///
/// 选择器与管理页拿不到实时活跃态时把 [activeIds] 留空，活跃段退化为
/// 「用户顺序 → 未排序 / 条数倒序」，与抽屉的顺序口径同源。
List<RemoteWorkspacePreference> sortRemoteWorkspacePreferences(
  List<RemoteWorkspacePreference> preferences, {
  List<String> order = const <String>[],
  Set<String> activeIds = const <String>{},
}) {
  final RemoteWorkspaceOrderProjection projection =
      RemoteWorkspaceOrderProjection(order: order, activeIds: activeIds);
  final List<RemoteWorkspacePreference> virtual = <RemoteWorkspacePreference>[
    for (final RemoteWorkspacePreference p in preferences)
      if (p.isAll) p,
  ];
  final List<RemoteWorkspacePreference> real = <RemoteWorkspacePreference>[
    for (final RemoteWorkspacePreference p in preferences)
      if (!p.isAll) p,
  ];
  // 稳定排序：未排序段的先后完全沿用入参（清单本身已按未归档条数 → 标题排好）。
  // `List.sort` 不稳定，所以用原始下标兜底，否则没拖过的用户会看到顺序莫名跳动。
  final Map<String, int> indexById = <String, int>{
    for (int i = 0; i < real.length; i += 1) real[i].workspaceId: i,
  };
  real.sort((RemoteWorkspacePreference a, RemoteWorkspacePreference b) {
    final int ta = projection.tierOf(a.workspaceId);
    final int tb = projection.tierOf(b.workspaceId);
    if (ta != tb) return ta.compareTo(tb);
    final int ia = projection.indexOf(a.workspaceId);
    final int ib = projection.indexOf(b.workspaceId);
    if (ia != ib) {
      if (ia < 0) return 1;
      if (ib < 0) return -1;
      return ia.compareTo(ib);
    }
    return (indexById[a.workspaceId] ?? 0).compareTo(
      indexById[b.workspaceId] ?? 0,
    );
  });
  return <RemoteWorkspacePreference>[...virtual, ...real];
}

/// 按常驻工作区分组家族树：活跃置顶 → 用户顺序 → 未排序，无归属兜底桶恒垫底。
List<RemoteDrawerWorkspaceBucket> groupRemoteDrawerFamiliesByWorkspace(
  List<RemoteSessionFamilyGroup> families,
  List<RemoteWorkspacePreference> workspacePreferences, {
  List<String> order = const <String>[],
}) {
  if (families.isEmpty) return const <RemoteDrawerWorkspaceBucket>[];
  final Map<String, String> titleById = <String, String>{
    for (final RemoteWorkspacePreference w in workspacePreferences)
      if (!w.isAll && w.workspaceId.isNotEmpty) w.workspaceId: w.displayTitle,
  };
  final Map<String, List<RemoteSessionFamilyGroup>> byWs =
      <String, List<RemoteSessionFamilyGroup>>{};
  for (final RemoteSessionFamilyGroup g in families) {
    final String rawId = (g.parent.workspaceId ?? '').trim();
    final String key = titleById.containsKey(rawId) ? rawId : '';
    byWs.putIfAbsent(key, () => <RemoteSessionFamilyGroup>[]).add(g);
  }
  final List<RemoteDrawerWorkspaceBucket> out = <RemoteDrawerWorkspaceBucket>[];
  for (final MapEntry<String, List<RemoteSessionFamilyGroup>> e in byWs.entries) {
    final String label = e.key.isEmpty
        ? (titleById.isEmpty ? '全部会话' : '其他会话')
        : (titleById[e.key] ?? '未命名工作区');
    final bool hasActive = e.value.any((RemoteSessionFamilyGroup g) => g.isActive);
    out.add(
      RemoteDrawerWorkspaceBucket(
        workspaceId: e.key,
        rawWorkspaceId: e.key,
        label: label,
        hasActive: hasActive,
        families: e.value,
        flatRows: const <RemoteSessionSummary>[],
      ),
    );
  }
  out.sort(workspaceComparator(order: order));
  return out;
}

/// 单状态筛选下同样按工作区分组展示，让用户始终明确归属工作区。
List<RemoteDrawerWorkspaceBucket> groupRemoteDrawerFlatByWorkspace(
  List<RemoteSessionSummary> rows,
  List<RemoteWorkspacePreference> workspacePreferences, {
  List<String> order = const <String>[],
}) {
  if (rows.isEmpty) return const <RemoteDrawerWorkspaceBucket>[];
  final Map<String, String> titleById = <String, String>{
    for (final RemoteWorkspacePreference w in workspacePreferences)
      if (!w.isAll && w.workspaceId.isNotEmpty) w.workspaceId: w.displayTitle,
  };
  final Map<String, List<RemoteSessionSummary>> byWs =
      <String, List<RemoteSessionSummary>>{};
  for (final RemoteSessionSummary s in rows) {
    final String rawId = (s.workspaceId ?? '').trim();
    final String key = titleById.containsKey(rawId) ? rawId : '';
    byWs.putIfAbsent(key, () => <RemoteSessionSummary>[]).add(s);
  }
  final List<RemoteDrawerWorkspaceBucket> out = <RemoteDrawerWorkspaceBucket>[];
  for (final MapEntry<String, List<RemoteSessionSummary>> e in byWs.entries) {
    final String label = e.key.isEmpty
        ? (titleById.isEmpty ? '全部会话' : '其他会话')
        : (titleById[e.key] ?? '未命名工作区');
    final bool hasActive = e.value.any(
      (RemoteSessionSummary s) => s.running || s.pendingRequests > 0,
    );
    out.add(
      RemoteDrawerWorkspaceBucket(
        workspaceId: e.key,
        rawWorkspaceId: e.key,
        label: label,
        hasActive: hasActive,
        families: const <RemoteSessionFamilyGroup>[],
        flatRows: e.value,
      ),
    );
  }
  out.sort(workspaceComparator(order: order));
  return out;
}
/// 当前清单里的真实工作区 id（跳过「全部对话」虚拟项与空 id）。
Set<String> existingRemoteWorkspaceIds(
  Iterable<RemoteWorkspacePreference> preferences,
) {
  return <String>{
    for (final RemoteWorkspacePreference w in preferences)
      if (!w.isAll && w.workspaceId.isNotEmpty) w.workspaceId,
  };
}

/// 有进行中或待处理会话的工作区 id（只认当前清单里存在的真实工作区）。
Set<String> activeRemoteWorkspaceIds(
  Iterable<RemoteSessionSummary> entries,
  Set<String> existingWorkspaceIds,
) {
  final Set<String> out = <String>{};
  for (final RemoteSessionSummary s in entries) {
    if (!s.running && s.pendingRequests <= 0) continue;
    final String id = (s.workspaceId ?? '').trim();
    if (id.isEmpty || !existingWorkspaceIds.contains(id)) continue;
    out.add(id);
  }
  return out;
}