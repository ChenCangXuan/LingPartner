import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/work/work_types.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../../../worker/work_query.dart';
import '../../../leads/domain/lead_models.dart';
import '../../../leads/presentation/lead_assignment_sheet.dart';

typedef WorkOwnerBinder = Future<Mutation> Function(
  WorkKey key, {
  required String actionId,
  required String leadId,
  required int expectedOwnerGeneration,
  required int acceptedRev,
  required int expectedRecordVersion,
  Iterable<String> itemRefs,
});

/// Shows the explicit recipient/scope picker, submits the authorized action,
/// reports its real result and refreshes the same work detail.
Future<void> chooseWorkOwner({
  required BuildContext context,
  required WorkKey workKey,
  required WorkDetailSnapshot detail,
  required List<Lead> leads,
  required WorkOwnerBinder onBindOwner,
  required Future<void> Function() refresh,
  required bool Function() stillCurrent,
}) async {
  final pending = detail.pendingTransfer;
  final choice = await showLeadAssignmentSheet(
    context: context,
    workId: workKey.workId,
    questions: detail.openQuestions,
    leads: leads,
    currentLeadId: detail.leadId,
    pendingTransfer: pending == null
        ? null
        : PendingLeadTransferView(
            toLeadId: pending.toLeadId,
            itemRefs: pending.itemRefs,
          ),
  );
  if (choice == null || !context.mounted || !stillCurrent()) return;
  final target = leads.where((Lead lead) => lead.id == choice.leadId);
  final targetName = target.isEmpty ? '所选负责人' : target.first.name;
  try {
    final result = await onBindOwner(
      workKey,
      actionId: const Uuid().v4(),
      leadId: choice.leadId,
      expectedOwnerGeneration: detail.ownerGeneration,
      acceptedRev: detail.currentRev,
      expectedRecordVersion: detail.recordVersion,
      itemRefs: choice.itemRefs,
    );
    if (!context.mounted || !stillCurrent()) return;
    final success =
        result.status == MutationStatus.applied ||
        result.status == MutationStatus.duplicate ||
        result.status == MutationStatus.pending;
    AppToast.show(
      context,
      message: assignmentMessage(result, targetName),
      type: success ? ToastType.success : ToastType.warning,
    );
    await refresh();
  } on Object {
    if (!context.mounted || !stillCurrent()) return;
    AppToast.show(context, message: '没有保存成功，请稍后再试。', type: ToastType.warning);
    await refresh();
  }
}

String assignmentMessage(Mutation result, String targetName) {
  switch (result.status) {
    case MutationStatus.applied:
      return '已交给$targetName';
    case MutationStatus.duplicate:
      return result.reason == 'same-owner' ? '负责人和转移范围没有变化' : '这次移交此前已经生效';
    case MutationStatus.pending:
      return '已记下接收人；旧任在途动作或材料核对完成后才移交';
    case MutationStatus.stale:
      return '这件工作刚刚有更新，请按最新状态重新选择';
    case MutationStatus.conflict:
      return '这次确认编号已用于别的内容，请重新提交';
    case MutationStatus.denied:
      return switch (result.reason) {
        'closed' => '这件工作已经结束，不能再更改负责人',
        'lead-invalid' => '这位负责人现在不在任，不能接手',
        'transfer-scope' => '所选移交范围已经变化，请重新核对',
        'local-scope-separate' => '本机负责人名册不能接管账号工作',
        'roster-unproven' => '当前连接还不能确认这件工作对应的负责人名册，没有修改负责人',
        'revoked' || 'scope' => '当前权限已经变化，没有修改负责人',
        _ => '这次没有改成负责人，请核对后再试',
      };
    case MutationStatus.unknown:
      return '没有确认这次移交是否生效，请核对当前负责人';
  }
}
