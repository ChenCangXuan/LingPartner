part of 'report_inbox_feed.dart';

extension _ReportInboxHelpers on ReportInboxFeed {
  /// 判人是否正盯着这条会话。注入缺失或读抛异常一律当「没盯着」（照投）。
  bool _isUserForeground(String? ownerSessionId) {
    if (ownerSessionId == null || ownerSessionId.isEmpty) return false;
    final bool Function(String ownerSessionId)? reader = isUserForeground;
    if (reader == null) return false;
    try {
      return reader(ownerSessionId);
    } catch (error) {
      AppLogger.instance.w(
        '直控前台判定失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.router,
      );
      return false;
    }
  }

  /// 取一条报告来源的短语。任何拿不到的情况都返回 null。
  Future<String?> _sourceLabel(String? ownerSessionId) async {
    if (ownerSessionId == null || ownerSessionId.isEmpty) return null;
    final Future<String?> Function(String)? reader = sourceLabelOf;
    if (reader == null) return null;
    try {
      final String? label = await reader(ownerSessionId);
      if (label == null || label.isEmpty) return null;
      return label;
    } catch (error) {
      AppLogger.instance.w(
        '报告来源读取失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.router,
      );
      return null;
    }
  }
}
