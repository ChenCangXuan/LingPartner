import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../remote/partner_link/partner_link_base.dart';
import '../remote/partner_link/partner_link_identity.dart' show PartnerLinkCredential;
import '../remote/partner_link/partner_work_preview.dart';
import 'local_rpc_types.dart';

// 仅从桌面 work.read 的摘要取值。既不透传整行，也不读取会话、目录或材料。
WorkPreviewDetail projectDesktopWork(
  PartnerLinkCredential credential,
  RpcValues row,
) {
  String? reference(String kind, Object? id) {
    if (id is! String || id.trim().isEmpty || id.length > 128) {
      return null;
    }
    final input = jsonEncode([
      'lingpartner.work',
      credential.channel,
      credential.sessionId,
      kind,
      id,
    ]);
    return sha256.convert(utf8.encode(input)).toString().substring(0, 32);
  }

  final workId = reference('work', row['workId']);
  if (workId == null ||
      !const {'open', 'done', 'cancelled'}.contains(row['stage']) ||
      !const {
        'active',
        'waiting',
        'paused',
        'stopping',
        'stopped',
        'cancelling',
        'cancelled',
      }.contains(row['phase']) ||
      !const {
        'decisions',
        'risk',
        'active',
        'waiting',
      }.contains(row['group'])) {
    partnerLinkInvalid();
  }
  final blocked = row['blocked'] as bool;
  final status = desktopWorkSummary(row);
  // 电脑若另给可公开的标题，显式留空时也不得退回本地首行。
  final title = row.containsKey('shareTitle')
      ? row['shareTitle']
      : row['title'];
  final name = title == row['workId'] || title == row['text']
      ? null
      : workDisplayLabel(title, max: 120);
  return WorkPreviewDetail(
    item: WorkPreviewItem(
      workId: workId,
      title: name ?? '电脑交办',
      status: blocked ? '$status · 受阻' : status,
      projectId: reference('project', row['projectId']),
      projectName: workDisplayLabel(row['projectName'], max: 32),
      leadId: reference('lead', row['leadId']),
      leadName: workDisplayLabel(row['leadName'], max: 24),
    ),
    version: row['version'] as int,
    rev: row['rev'] as int,
    updatedAt: row['updatedAt'] as int,
    dueAt: row['dueAt'] as int?,
    blocked: blocked,
    questions: row['questions'] as int,
    pendingOperations: row['pendingOperations'] as int,
    requirements: row['requirements'] as int,
    missing: row['missing'] as int,
    checking: row['checking'] as int,
    rejected: row['rejected'] as int,
  );
}

String desktopWorkSummary(RpcValues item) {
  final questions = item['questions'] as int? ?? 0;
  final missing = item['missing'] as int? ?? 0;
  final checking = item['checking'] as int? ?? 0;
  final rejected = item['rejected'] as int? ?? 0;
  final pending = item['pendingOperations'] as int? ?? 0;
  return [
    _statusLabel(item),
    if (questions > 0) '$questions 个问题待答',
    if (pending > 0) '$pending 项操作待确认',
    if (item['stage'] == 'open' && questions + pending == 0)
      if (rejected > 0)
        '$rejected 项未通过'
      else if (checking > 0)
        '$checking 项待核对'
      else if (missing > 0)
        '还缺 $missing 项材料',
  ].join(' · ');
}

String _statusLabel(RpcValues item) {
  final String stage = item['stage'] as String? ?? 'open';
  final String phase = item['phase'] as String? ?? 'active';
  final String group = item['group'] as String? ?? 'active';
  if (stage == 'done') {
    return '已完成';
  }
  if (stage == 'cancelled' || phase == 'cancelled') {
    return '已取消';
  }
  if (phase == 'paused') {
    return '已暂停';
  }
  if (phase == 'stopped') {
    return '已停止';
  }
  if (phase == 'stopping') {
    return '正在停止';
  }
  if (phase == 'cancelling') {
    return '正在取消';
  }
  if (group == 'decisions') {
    return '等你决定';
  }
  if (group == 'risk') {
    return '需要留意';
  }
  if (group == 'waiting') {
    return '等待中';
  }
  return '进行中';
}
