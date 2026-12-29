/// 抽屉的工作区布局控制器（波次 B）：折叠记忆 + 用户顺序 + 总览态拖拽。
///
/// 为什么再拆一层：`remote_sessions_drawer.dart` 自己就顶在 700 行棘轮上，把
/// 「内存态 + 拖拽编排 + 视图接线」三件事塞回去会立刻顶破。这里只做装配，
/// 真正的持久化在 `lib/remote/remote_drawer_layout_store.dart`，几何与状态机在
/// `remote_drawer_workspace_drag.dart`。
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../remote/remote_drawer_layout_store.dart';
import '../models/remote_session_models.dart';
import 'remote_drawer_family_logic.dart';
import 'remote_drawer_workspace_drag.dart';

/// 抽屉持有的布局控制器。
class RemoteDrawerWorkspaceLayoutController {
  RemoteDrawerWorkspaceLayoutController({
    required RemoteDrawerLayoutStore store,
    required ScrollController scrollController,
    required GlobalKey stackKey,
    required void Function(VoidCallback fn) onSetState,
    required void Function(bool locked) onPanelVerticalLock,
  }) {
    _memory = RemoteDrawerWorkspaceLayoutMemory(
      store: store,
      onChanged: () => onSetState(() {}),
    );
    _overview = RemoteDrawerWorkspaceOverviewController(
      scrollController: scrollController,
      headerKeys: headerKeys,
      stackKey: stackKey,
      onSetState: onSetState,
      onPanelVerticalLock: onPanelVerticalLock,
      onOrderDropped: _memory.saveOrder,
    );
  }

  /// 每个工作区头一份 GlobalKey：滚动补偿与长按命中都按 workspaceId 锚定。
  final Map<String, GlobalKey> headerKeys = <String, GlobalKey>{};

  /// 最近一次渲染的工作区块：长按进态时用它冻结排序输入（不读 build 局部变量）。
  List<RemoteDrawerWorkspaceBucket> lastBuckets =
      const <RemoteDrawerWorkspaceBucket>[];

  late final RemoteDrawerWorkspaceLayoutMemory _memory;
  late final RemoteDrawerWorkspaceOverviewController _overview;

  /// 用户顺序（工作区原始 id）。
  List<String> get order => _memory.order;

  /// 持久收起集合（真源）：交接链可见根会话与呼吸名额按它算。
  Set<String> get persistedCollapsedKeys => _memory.persistedCollapsedKeys;

  /// 总览态是否在飞。
  bool get overview => _overview.active;

  /// 冻结的工作区块（总览态期间用）。
  List<RemoteDrawerWorkspaceBucket> get frozenBuckets =>
      _overview.frozenBuckets;

  /// 冻结期间排队的新快照。
  RemoteDrawerSnapshot? get pendingSnapshot => _overview.takePending();

  void stashSnapshot(RemoteDrawerSnapshot snapshot) => _overview.stash(snapshot);

  void cancelDrag() => _overview.cancel();

  void dispose() => _overview.dispose();

  /// 渲染用的收起集合：总览态 = 每个工作区都收起；否则 = 持久集合减活跃自动展开。
  Set<String> renderCollapsedGroups(List<RemoteDrawerWorkspaceBucket> buckets) {
    return _memory.renderCollapsedGroups(
      overview: _overview.active,
      presentIds: <String>[
        for (final RemoteDrawerWorkspaceBucket b in buckets) b.workspaceId,
      ],
    );
  }

  /// 同步一次：换电脑重读、活跃跃迁自动展开、清单里删掉的工作区惰性清理。
  ///
  /// 总览态期间不换排序输入。
  void sync(RemoteDrawerSnapshot snapshot, {required String? hostId}) {
    if (_overview.active) return;
    final Set<String> ids = existingRemoteWorkspaceIds(
      snapshot.workspacePreferences,
    );
    unawaited(
      _memory.sync(
        hostId: hostId,
        workspaceIds: ids,
        activeWorkspaceIds: activeRemoteWorkspaceIds(snapshot.entries, ids),
      ),
    );
  }

  /// 折叠/展开点击（总览态里由控制器吞掉）。
  void toggle(String wsKey) {
    if (_overview.active) return;
    unawaited(_memory.toggle(wsKey));
  }

  /// 长按进总览态：筛选态或可拖工作区不足两个都不进。
  void beginDrag(
    String workspaceId,
    Offset pointerDown,
    Offset pointerNow, {
    required bool treeMode,
    required bool hasActiveFilter,
  }) {
    final List<String> draggable = draggableRemoteWorkspaceIds(lastBuckets);
    if (!_overview.canEnter(
      treeMode: treeMode,
      hasActiveFilter: hasActiveFilter,
      draggableCount: draggable.length,
    )) {
      return;
    }
    _overview.enter(
      workspaceId: workspaceId,
      pointerDown: pointerDown,
      pointerNow: pointerNow,
      buckets: lastBuckets,
      draggableIds: draggable,
    );
  }

  /// 视图侧拖拽接线。
  RemoteDrawerWorkspaceDragBinding binding({
    required List<RemoteDrawerWorkspaceBucket> buckets,
    required void Function(String workspaceId, Offset down, Offset now) onStart,
  }) {
    return remoteDrawerWorkspaceDragBinding(
      overview: _overview,
      headerKeys: headerKeys,
      buckets: buckets,
      onStart: onStart,
    );
  }
}
