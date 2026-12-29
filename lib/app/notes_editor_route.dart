import 'package:flutter/material.dart';

import '../business/record_repository.dart';
import 'note_cover_session.dart';
import 'notes_editor_page.dart';

/// 对话结果和笔记列表共用编辑入口。已有笔记必须传稳定编号，仅新建可省略。
/// 返回时只有确实保存或删除才通知来源刷新，普通返回保留原来的阅读位置。
Future<void> openNotesEditor(
  BuildContext context,
  RecordRepository recordRepository, {
  String? recordId,
  NoteCoverSession? noteCoverSession,
  Future<void> Function()? onChanged,
}) async {
  final result = await Navigator.of(context).push<NotesEditorResult>(
    MaterialPageRoute<NotesEditorResult>(
      builder: (BuildContext ctx) => NotesEditorPage(
        repository: recordRepository,
        recordId: recordId,
        noteCoverSession: noteCoverSession,
      ),
    ),
  );
  if (result != null && context.mounted) await onChanged?.call();
}
