/// 会话详情页标签控制器（V1.1-W4 会话详情整体重做）。
///
/// 标签集合固定为「基础五项在前、条件项在后」：
/// - 基础项：轨迹、改动、文件、进度、上下文；
/// - 条件项：子代理（出现派发记录时出现）、插件（出现插件计划时出现）。
///
/// 契约依据：docs/spec/08-界面与在场.md §8.17.6（五个基础标签 + 条件标签动态出现）。
/// 实施依据：AgentTasks/2026/1128_2311_远控工作台对标重构/计划_W4_详情与工具箱.md §2。
library;

import 'package:flutter/foundation.dart';

/// 会话详情页标签种类。
enum RemoteDetailTabKind {
  /// 轨迹：每轮模型请求与工具调用的耗时与用量。
  trace,

  /// 改动：本会话涉改文件与行级差异。
  changes,

  /// 文件：电脑端工作区目录浏览与预览。
  files,

  /// 进度：长程目标推进状态与目标动作。
  progress,

  /// 上下文：最近若干轮的用量与缓存命中情况。
  context,

  /// 子代理：派生子智能体与协作任务板（条件标签）。
  subagents,

  /// 插件：本会话插件计划（条件标签）。
  plugins,
}

/// 会话详情页标签控制器。
///
/// 页面与抽屉两种形态共用同一实例，形态切换不丢当前标签。
class RemoteDetailTabController extends ChangeNotifier {
  RemoteDetailTabController({RemoteDetailTabKind initial = RemoteDetailTabKind.trace})
      : _current = initial;

  RemoteDetailTabKind _current;

  /// 当前选中的标签。
  RemoteDetailTabKind get current => _current;

  bool _hasDispatch = false;
  bool _hasPluginPlan = false;
  bool _hasSubagents = false;

  List<RemoteDetailTabKind> get _ordered => <RemoteDetailTabKind>[
        RemoteDetailTabKind.trace,
        RemoteDetailTabKind.changes,
        RemoteDetailTabKind.files,
        RemoteDetailTabKind.progress,
        RemoteDetailTabKind.context,
        if (_hasSubagents || _hasDispatch) RemoteDetailTabKind.subagents,
        if (_hasPluginPlan) RemoteDetailTabKind.plugins,
      ];

  /// 按当前能力返回可见标签（固定顺序）。
  ///
  /// 调用即刷新能力缓存；能力变化导致当前标签不可见时回退到轨迹并通知。
  List<RemoteDetailTabKind> visibleTabs({
    bool hasDispatch = false,
    bool hasPluginPlan = false,
    bool hasSubagents = false,
  }) {
    final bool changed = hasDispatch != _hasDispatch ||
        hasPluginPlan != _hasPluginPlan ||
        hasSubagents != _hasSubagents;
    if (changed) {
      _hasDispatch = hasDispatch;
      _hasPluginPlan = hasPluginPlan;
      _hasSubagents = hasSubagents;
      if (!_ordered.contains(_current)) _current = RemoteDetailTabKind.trace;
      notifyListeners();
    }
    return List<RemoteDetailTabKind>.unmodifiable(_ordered);
  }

  /// 只选可见标签；返回当前标签是否真的发生变化。
  bool select(RemoteDetailTabKind tab) {
    if (!_ordered.contains(tab) || tab == _current) return false;
    _current = tab;
    notifyListeners();
    return true;
  }
}
