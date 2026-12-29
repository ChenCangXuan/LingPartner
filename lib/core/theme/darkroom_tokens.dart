/// 看图器暗房配色令牌。
///
/// 媒体暗房不跟随主题：深浅两套主题统一用暖调深炭黑底 + 浅白前景，
/// 让照片自己说话，不被界面颜色抢戏。
library;

import 'package:flutter/material.dart';

/// 暗房配色。
abstract final class DarkroomTokens {
  /// 暗房底色（暖调深炭黑）。
  static const Color background = Color(0xFF2E2A27);

  /// 暗房前景（浅白）。
  static const Color foreground = Color(0xFFFAF8F5);
}
