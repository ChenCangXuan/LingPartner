import 'package:flutter/foundation.dart' show ValueChanged;

import '../../core/partner/todo_batch.dart';

/// 由上层绑定本会话、原批次及其版本。断开时可暂时撤掉 edit，禁止提交。
/// 回调只认可已核实的回执。错误提示只返回适合直接展示的短句。
final class PartnerTodoEdit {
  const PartnerTodoEdit({
    required this.revision,
    required this.onPause,
    required this.onRepreview,
    this.errorMessage,
    this.onEditingChanged,
  });

  /// 同一份清单在暂停、忙碌、刷新期间保持相等。新预告必须换版本。
  final Object revision;

  /// 核实当前批次尚未提交、原计时已失效，手动确认路径也需核实。
  final Future<bool> Function() onPause;

  /// 只有电脑接受整批新草稿才返回 true。上层另行传入新预告，不能调用确认。
  final Future<bool> Function(TodoBatch batch) onRepreview;
  final String? Function()? errorMessage;

  /// true 从请求暂停开始，外层应立即停用本地倒数和决定按钮。
  /// false 表示离开编辑，是否可计时须依据新版本的状态判断。
  final ValueChanged<bool>? onEditingChanged;

  String failure(String fallback) {
    final message = errorMessage?.call()?.trim();
    return message == null || message.isEmpty ? fallback : message;
  }
}
