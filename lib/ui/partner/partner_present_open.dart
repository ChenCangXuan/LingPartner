import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/notes_editor_route.dart';
import '../../business/record_repository.dart';
import '../../business/task_repository.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/partner/present_result.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../data/partner_data_layer.dart';
import '../../features/task/presentation/task_sheet/task_sheet.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import 'partner_chat_view_models.dart';
import 'partner_desktop_source.dart';
import 'partner_present_note.dart';

/// Push over the existing route. Never switch tabs, recreate the conversation,
/// consume its draft or resolve a paired receipt against the phone's database.
Future<void> openPartnerResult(
  BuildContext context,
  PresentResult item, {
  required PartnerMessage message,
  required PartnerDataLayer? layer,
  required DesktopConversation? desktop,
  required bool Function() current,
}) async {
  bool active() =>
      context.mounted && current() && ModalRoute.isCurrentOf(context) != false;
  if (!active()) return;
  if (desktop != null) {
    if (item.source != PresentSource.pairedDesktop) return;
    await desktop.whileReading((access) async {
      bool permitted() => access.value && current();
      await AppCenterDialog.showWithTitle<void>(
        context,
        title: item.kind == PresentKind.note ? '电脑上的笔记' : '电脑上的待办',
        maxHeightFraction: AppCenterDialog.heightTall,
        child: ValueListenableBuilder<bool>(
          valueListenable: access,
          builder: (context, allowed, content) =>
              allowed ? content! : const Text('电脑连接或授权已变更，请返回后重新打开。'),
          child: item.kind == PresentKind.note
              ? PartnerPresentNote(
                  current: permitted,
                  readBody: () => desktop.readResult(message, item),
                  canReadOriginals: () => desktop.canReadNoteOriginals,
                  readNote: () => desktop.readNoteOriginals(message, item),
                  readAsset: (note, asset) =>
                      desktop.readNoteOriginal(message, item, note, asset),
                )
              : _PairedDetail(
                  current: permitted,
                  read: () => desktop.readResult(message, item),
                ),
        ),
      );
    });
    return;
  }
  if (item.source != PresentSource.phone) return;
  void notice(String text, {bool retry = false}) {
    if (!active()) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          action: retry
              ? SnackBarAction(
                  label: '重试',
                  onPressed: () => unawaited(
                    openPartnerResult(
                      context,
                      item,
                      message: message,
                      layer: layer,
                      desktop: null,
                      current: current,
                    ),
                  ),
                )
              : null,
        ),
      );
  }

  if (layer == null) {
    notice('当前资料尚未就绪，请稍后重新打开对话。');
    return;
  }
  try {
    switch (item.kind) {
      case PresentKind.note:
        final repository = RecordRepository(database: layer.recordsDatabase);
        final note = await repository.readRecord(item.id);
        if (!context.mounted || !active()) return;
        if (note == null || note.typeKey != 'note' || note.source == 'seed') {
          notice('笔记已删除或无权查看。');
          return;
        }
        await openNotesEditor(context, repository, recordId: note.id);
      case PresentKind.task:
        final id = int.tryParse(item.id);
        if (id == null || id <= 0 || id.toString() != item.id) {
          notice('无法核对这条待办，请重新打开对话。');
          return;
        }
        final task = await TaskRepository(database: layer.taskDatabase)
            .readTask(id);
        if (!context.mounted || !active()) return;
        if (task == null || task.deletedAt != null) {
          notice('这条待办已删除。');
          return;
        }
        await showTaskSheet(context, null, task.id);
    }
  } on Object {
    notice('暂时打不开这项内容，请稍后重试。', retry: true);
  }
}

class _PairedDetail extends StatefulWidget {
  const _PairedDetail({required this.read, required this.current});
  final Future<PresentDetail?> Function() read;
  final bool Function() current;

  @override
  State<_PairedDetail> createState() => _PairedDetailState();
}

class _PairedDetailState extends State<_PairedDetail> {
  late Future<PresentDetail?> _request = widget.read();

  @override
  Widget build(BuildContext context) => FutureBuilder<PresentDetail?>(
    future: _request,
    builder: (context, snapshot) {
      if (!widget.current()) return const Text('当前对话已更换，请返回后重新打开。');
      if (snapshot.connectionState != ConnectionState.done) {
        return const Text('正在从电脑读取…');
      }
      if (snapshot.hasError) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('暂时无法读取，请检查电脑连接和配对授权。'),
            AppButton(
              label: '重试',
              variant: AppButtonVariant.secondary,
              onPressed: () {
                final retry = widget.read();
                setState(() {
                  _request = retry;
                });
              },
            ),
          ],
        );
      }
      final detail = snapshot.data;
      if (detail == null) return const Text('这项内容已删除或无权查看。');
      final date = detail.start?.toLocal();
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            detail.title,
            style: PartnerTypography.cardTitle(context.tokenColors),
          ),
          if (detail.done != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              [
                detail.done! ? '已完成' : '未完成',
                date == null ? '未安排时间' : date.toString().substring(0, 16),
                if (detail.parent != null) '所属任务 · ${detail.parent}',
              ].join(' · '),
            ),
          ],
          if (detail.body.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.md),
            SelectableText(detail.body),
          ],
        ],
      );
    },
  );
}
