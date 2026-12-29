/// 屏幕族的「先读」账本（契约 `06` §6.3.8 的四条先读约束）。
///
/// 四条约束原文：
///
/// 1. `elementId` 必须出现在**最近一次** `screen_read` 的元素清单里；
/// 2. 坐标模式必须来自**最近一次** `includeImage: true` 的截图；
/// 3. 屏幕编号只在本屏有效；
/// 4. 每张截图只供**一次**坐标手势。
///
/// ## 为什么这四条要单独记账
///
/// 屏幕是**有状态**的：模型上一轮看到的界面可能已经被它自己的点击改掉了。
/// 没有账本时，模型拿着三轮前的 `elementId` 点下去，点了另一个按钮，而工具
/// 会返回成功——这是最难查的一类错，因为每一步看起来都对。
///
/// 账本只回答「这个 id 还能不能用」，不参与实际点击；点击由原生 `A11yDriver`
/// 或后台虚拟屏幕定向注入通道执行。
library;

/// 一次 `screen_read` 留下的可用凭据。
class ScreenSnapshot {
  ScreenSnapshot({
    required this.screenId,
    required this.elementIds,
    required this.imageAvailable,
    required this.at,
    this.background = false,
    this.displayId,
    this.packageName,
    Map<String, String>? elementLabels,
  }) : elementLabels = Map<String, String>.unmodifiable(
         elementLabels ?? const <String, String>{},
       );

  final String screenId;

  /// 本屏可点的元素 ID 集合。
  final Set<String> elementIds;

  /// 本屏元素 ID 到可读标签的映射（供安全护栏识别敏感删除/发送按钮）。
  final Map<String, String> elementLabels;

  /// 这次读取是否带了截图（`includeImage: true` 或后台虚拟屏抓帧）。
  final bool imageAvailable;

  /// 是否来自后台虚拟屏幕。
  final bool background;

  /// 后台虚拟屏幕对应的 `displayId`（前台屏通常为 0 或 null）。
  final int? displayId;

  /// 本屏归属应用包名（供安全护栏判定金融黑名单与社交应用）。
  final String? packageName;

  /// 截图是否已被一次坐标手势用掉（§6.3.8 第 4 条）。
  bool imageConsumed = false;

  final String at;

  bool get usable => !imageConsumed;
}

/// 先读约束的判定结果。
class ScreenCheck {
  const ScreenCheck.ok() : code = null, detail = null;

  const ScreenCheck.fail(String this.code, this.detail);

  final String? code;
  final String? detail;

  bool get allowed => code == null;
}

/// 屏幕凭据账本。
class ScreenSessionTracker {
  ScreenSessionTracker();

  ScreenSnapshot? _current;

  ScreenSnapshot? get current => _current;

  /// 记一次 `screen_read`。**覆盖**旧凭据（第 1、3 条：只认最近一次）。
  void recordRead({
    required String screenId,
    required Iterable<String> elementIds,
    required bool imageAvailable,
    required String at,
    bool background = false,
    int? displayId,
    String? packageName,
    Map<String, String>? elementLabels,
  }) {
    _current = ScreenSnapshot(
      screenId: screenId,
      elementIds: elementIds.toSet(),
      imageAvailable: imageAvailable,
      at: at,
      background: background,
      displayId: displayId,
      packageName: packageName,
      elementLabels: elementLabels,
    );
  }

  /// 校验「按元素点」。
  ScreenCheck checkElement({required String screenId, required String elementId}) {
    final ScreenCheck screen = _checkScreen(screenId);
    if (!screen.allowed) return screen;
    if (!_current!.elementIds.contains(elementId)) {
      return ScreenCheck.fail(
        'screen_stale',
        'elementId $elementId 不在最近一次 screen_read 的元素清单里，请重新 screen_read',
      );
    }
    return const ScreenCheck.ok();
  }

  /// 校验「按坐标点」。成功即**消耗**这张截图（第 4 条）。
  ScreenCheck consumeCoordinates({required String screenId}) {
    final ScreenCheck screen = _checkScreen(screenId);
    if (!screen.allowed) return screen;
    final ScreenSnapshot snapshot = _current!;
    if (!snapshot.imageAvailable) {
      return const ScreenCheck.fail(
        'screen_stale',
        '坐标手势必须来自最近一次 includeImage:true 的截图，请重新 screen_read',
      );
    }
    if (snapshot.imageConsumed) {
      return const ScreenCheck.fail(
        'screen_stale',
        '这张截图已经用掉一次坐标手势，再点请重新 screen_read',
      );
    }
    snapshot.imageConsumed = true;
    return const ScreenCheck.ok();
  }

  /// 校验「按元素滚」。滚动不消耗截图，只要求元素在本屏。
  ScreenCheck checkScroll({required String screenId, String? elementId}) {
    final ScreenCheck screen = _checkScreen(screenId);
    if (!screen.allowed) return screen;
    if (elementId == null || elementId.isEmpty) return const ScreenCheck.ok();
    if (!_current!.elementIds.contains(elementId)) {
      return ScreenCheck.fail(
        'screen_stale',
        'elementId $elementId 不在最近一次 screen_read 的元素清单里',
      );
    }
    return const ScreenCheck.ok();
  }

  ScreenCheck _checkScreen(String screenId) {
    final ScreenSnapshot? snapshot = _current;
    if (snapshot == null) {
      return const ScreenCheck.fail(
        'screen_stale',
        '还没有 screen_read 过，请先读屏',
      );
    }
    if (snapshot.screenId != screenId) {
      return ScreenCheck.fail(
        'screen_stale',
        'screenId $screenId 不是最近一次读取的屏幕（当前 ${snapshot.screenId}）',
      );
    }
    return const ScreenCheck.ok();
  }

  /// 测试用：清空。
  void clear() => _current = null;
}
