import 'package:flutter/widgets.dart';

/// 在当前账号和伙伴的页面内提供。使用者核实授权，空 rootId 表示尚未选区。
class SessionDirectoryActions extends InheritedWidget {
  const SessionDirectoryActions({
    super.key,
    required super.child,
    this.openLead,
    this.assignLead,
    this.workspaceLeadPage,
    this.createGroup,
    this.openGroup,
    this.manageTools,
    this.groups = const [],
    this.leads = const [],
    this.error,
    this.retry,
  });
  final void Function(String id, String? rootId)? openLead;
  final VoidCallback? assignLead, createGroup, manageTools, retry;

  /// 选定目录并核对成功后，原地进入指定负责人的页面。
  final Widget Function(String rootId)? workspaceLeadPage;
  final ValueChanged<String>? openGroup;
  final List<({String id, String name})> groups;
  final List<({String id, String name, String avatarKey})> leads;
  final String? error;
  static SessionDirectoryActions? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SessionDirectoryActions>();
  @override
  bool updateShouldNotify(SessionDirectoryActions oldWidget) => true;
}
