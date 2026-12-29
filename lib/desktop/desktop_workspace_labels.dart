import 'desktop_lead_registry.dart';
import 'local_rpc_types.dart';

/// 一个已登记本机目录的展示信息。编号只用于绑定，界面只显示名称。
final class DesktopWorkspaceRootLabel {
  const DesktopWorkspaceRootLabel({
    required this.ref,
    required this.name,
    required this.state,
    this.baselineCount,
    this.baselineComplete,
  });

  final String ref;
  final String name;
  final String state;
  final int? baselineCount;
  final bool? baselineComplete;

  bool get connected => state != 'unconnected' && state != 'revoked';
  bool get revoked => state == 'revoked';

  String get stateText => switch (state) {
    'observing' => '正在观察',
    'saving' => '正在确认保存',
    'connecting' => '正在连接',
    'unconnected' => '未连接',
    'revoked' => '已撤权',
    _ => '已授权',
  };

  String get detailText {
    final int? count = baselineComplete == true ? baselineCount : null;
    return count == null ? stateText : '$stateText · 已有清单 $count 个文件';
  }
}

/// 工作区引用的显示名称。
///
/// 已登记本机目录按编号对应名称，同名目录各自保留，不按名称合并。
/// 纯文字分工原样显示；已撤权或已移除的目录编号不外露，并且不能用于新增绑定。
final class DesktopWorkspaceLabels {
  const DesktopWorkspaceLabels()
    : _roots = const <String, DesktopWorkspaceRootLabel>{},
      _ordered = const <DesktopWorkspaceRootLabel>[],
      complete = true;

  const DesktopWorkspaceLabels._(
    this._roots,
    this._ordered, {
    this.complete = true,
  });

  /// 读取失败时的保底：不把未知编号当作已撤权，也不允许新增目录绑定。
  static const DesktopWorkspaceLabels unavailable = DesktopWorkspaceLabels._(
    <String, DesktopWorkspaceRootLabel>{},
    <DesktopWorkspaceRootLabel>[],
    complete: false,
  );

  static final RegExp _workspaceId = RegExp(r'^w_[0-9a-fA-F]{24,}$');

  final Map<String, DesktopWorkspaceRootLabel> _roots;
  final List<DesktopWorkspaceRootLabel> _ordered;
  final bool complete;

  /// 与 `workspace.read` 的 roots 同序。重复名称的目录仍是不同条目。
  List<DesktopWorkspaceRootLabel> get roots => _ordered;

  /// 可以出现在新增分工选择里的已登记目录。未连接仍属于已授权登记，可以选。
  List<DesktopWorkspaceRootLabel> get availableRoots => _ordered
      .where((DesktopWorkspaceRootLabel root) => !root.revoked)
      .toList(growable: false);

  /// 只接受已经读过的 `workspace.read` 结果，不再发起请求。
  static DesktopWorkspaceLabels fromRoots(Object? raw) {
    if (raw is! List || raw.length > 32) {
      throw LocalRpcError.invalidResult;
    }
    final Map<String, DesktopWorkspaceRootLabel> roots =
        <String, DesktopWorkspaceRootLabel>{};
    final List<DesktopWorkspaceRootLabel> ordered =
        <DesktopWorkspaceRootLabel>[];
    for (final Object? item in raw) {
      if (item is! Map) throw LocalRpcError.invalidResult;
      final Object? ref = item['rootId'];
      final Object? name = item['name'];
      final Object? state = item['state'];
      if (ref is! String ||
          ref.trim().isEmpty ||
          name is! String ||
          name.trim().isEmpty ||
          name.length > 512 ||
          state is! String ||
          state.trim().isEmpty) {
        throw LocalRpcError.invalidResult;
      }
      if (roots.containsKey(ref)) continue;
      final Object? baselineCount = item['baselineCount'];
      final Object? baselineComplete = item['baselineComplete'];
      final DesktopWorkspaceRootLabel root = DesktopWorkspaceRootLabel(
        ref: ref,
        name: name,
        state: state,
        baselineCount: baselineCount is int && baselineCount >= 0
            ? baselineCount
            : null,
        baselineComplete: baselineComplete is bool ? baselineComplete : null,
      );
      roots[ref] = root;
      ordered.add(root);
    }
    return DesktopWorkspaceLabels._(
      Map<String, DesktopWorkspaceRootLabel>.unmodifiable(roots),
      List<DesktopWorkspaceRootLabel>.unmodifiable(ordered),
    );
  }

  /// 每次只读取一次现有的 `workspace.read`，不另设全局请求。
  static Future<DesktopWorkspaceLabels> load(DesktopRpcRequest request) async {
    try {
      final result = await request('workspace.read', const {});
      return fromRoots(result['roots']);
    } on Object {
      return unavailable;
    }
  }

  DesktopWorkspaceRootLabel? rootOf(String ref) => _roots[ref];

  /// 是否属于目录编号（已登记编号或形如 w_ 加至少 24 位十六进制的编号）。
  bool isInternalRef(String ref) =>
      _roots.containsKey(ref) || looksLikeWorkspaceId(ref);

  static bool looksLikeWorkspaceId(String ref) =>
      _workspaceId.hasMatch(ref.trim());

  /// 已登记目录显示名称；纯文字原样返回；未知编号不显示原始值。
  String label(String ref) {
    final DesktopWorkspaceRootLabel? root = _roots[ref];
    if (root != null) {
      return root.revoked ? '${root.name}（已撤权）' : root.name;
    }
    if (looksLikeWorkspaceId(ref)) {
      return complete ? '已撤权的目录' : '目录暂不可用';
    }
    return ref;
  }

  /// 未授权、已移除或无法核实的目录编号不可用于新增绑定；纯文字分工不受影响。
  bool available(String ref) {
    if (ref.trim().isEmpty) return false;
    final DesktopWorkspaceRootLabel? root = _roots[ref];
    if (root != null) return !root.revoked;
    if (looksLikeWorkspaceId(ref)) return false;
    return true;
  }
}
