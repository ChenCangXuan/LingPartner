/// 运行期面包屑：最近几步操作的环形缓冲（契约 `13` 的诊断前置步骤）。
///
/// 单独成文件的原因不只是行数：这段代码有一条容易被破坏的不变量——
/// 面包屑会被拼进卡顿诊断消息，而错误消息又会回存为面包屑。
/// 一旦回存的是「带线索的完整消息」，连续卡顿就会逐拍翻倍直到堆耗尽。
/// 把边界收在一处，守护测试才盯得住。
library;

import 'dart:collection';

/// 供 [AppLogger] 混入的面包屑能力。
mixin LogBreadcrumbs {
  /// 单条面包屑的字符上限。
  ///
  /// 面包屑会被拼进卡顿诊断消息，而错误消息又会回存为面包屑。没有这个上限，
  /// 连续卡顿会让每条新面包屑都吞下前几条的全文，逐拍翻倍直到堆耗尽。
  static const int maxBreadcrumbChars = 160;

  /// 环形缓冲容量。
  static const int maxBreadcrumbs = 40;

  /// 由宿主提供的时间戳格式（与日志行保持一致）。
  String formatBreadcrumbStamp(DateTime t);

  final Queue<String> _breadcrumbs = Queue<String>();

  /// 记录一条低开销的非隐私运行期面包屑（供卡顿哨兵和日志上传定位前置步骤）。
  void recordBreadcrumb(String category, String detail) {
    final String stamp = formatBreadcrumbStamp(DateTime.now());
    final String safeCat = category.replaceAll(RegExp(r'\s+'), '_');
    final String safeDetail = _clipBreadcrumb(
      detail.replaceAll(RegExp(r'[\r\n]+'), ' ').trim(),
    );
    if (safeCat.isEmpty || safeDetail.isEmpty) return;
    _breadcrumbs.addLast('$stamp $safeCat:$safeDetail');
    while (_breadcrumbs.length > maxBreadcrumbs) {
      _breadcrumbs.removeFirst();
    }
  }

  /// 面包屑正文压到 [maxBreadcrumbChars] 以内。
  static String _clipBreadcrumb(String text) {
    if (text.length <= maxBreadcrumbChars) return text;
    return '${text.substring(0, maxBreadcrumbChars - 1)}…';
  }

  /// 从错误消息里剥掉已经内嵌的线索段。
  ///
  /// 卡顿诊断消息自带 `crumbs=[...]`。把这条消息整条回存为面包屑，下一拍就会
  /// 把「含线索的线索」再拼一次，形成自我扩张。存面包屑前先去掉这一段，
  /// 只留本轮真正新增的事实（如 lagMs）。
  static final RegExp _embeddedCrumbsRe = RegExp(r'\s*crumbs=\[[^\]]*\]');

  static String stripEmbeddedCrumbs(String message) =>
      message.replaceAll(_embeddedCrumbsRe, '').trim();

  /// 最近 N 条运行期面包屑快照（由旧到新）。
  List<String> recentBreadcrumbs({int limit = 20}) {
    if (_breadcrumbs.isEmpty || limit <= 0) return const <String>[];
    final List<String> all = _breadcrumbs.toList(growable: false);
    if (all.length <= limit) return all;
    return all.sublist(all.length - limit);
  }

  /// 清空（测试与重置用）。
  void clearBreadcrumbs() => _breadcrumbs.clear();
}