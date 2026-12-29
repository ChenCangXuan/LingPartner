/// 本机调试文本的显示范围。社区版默认仅保留摘要。
/// 配对诊断和公开附件另按固定字段生成，不转发原始日志。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../config/app_edition.dart';

enum AppLogCapturePolicy {
  /// 完整原文，个人开发版的本机默认值。
  full,

  /// 元数据与截断预览。
  content,

  /// 仅长度与指纹，无任何原文。
  sensitive,
}

/// 全局捕获策略状态。进程内单例，静态可配。
abstract final class AppLogCapturePolicyState {
  static const defaultPolicy = AppEdition.personal
      ? AppLogCapturePolicy.full
      : AppLogCapturePolicy.sensitive;
  static AppLogCapturePolicy current = defaultPolicy;

  /// `content` 档的预览长度上限。
  static int previewMaxLen = 200;

  static bool get captureFull => current == AppLogCapturePolicy.full;

  /// 按当前策略决定 [text] 的落盘/上传形式。
  /// 按当前档位渲染日志片段（content 档若显式传入 maxLen 则尊重之，未传时取 [previewMaxLen]）。
  static String render(String? text, {int? maxLen}) {
    if (text == null || text.isEmpty) return '';
    return switch (current) {
      AppLogCapturePolicy.full => text,
      AppLogCapturePolicy.content => _truncate(text, maxLen ?? previewMaxLen),
      AppLogCapturePolicy.sensitive => summarize(text),
    };
  }

  /// 摘要形式：`len=<长度> hash=<sha1 前 12>`。不含任何原文。
  static String summarize(String text) {
    if (text.isEmpty) return 'len=0';
    final String hash =
        sha1.convert(utf8.encode(text)).toString().substring(0, 12);
    return 'len=${text.length} hash=$hash';
  }

  static String _truncate(String text, int maxLen) {
    if (text.length <= maxLen) return text;
    final String suffix = '…(+${text.length - maxLen})';
    // 减去后缀长度，避免截断后总长超过上限（后缀本身也是长度的一部分）。
    final int keep = (maxLen - suffix.length).clamp(0, maxLen);
    return '${text.substring(0, keep)}$suffix';
  }
}
