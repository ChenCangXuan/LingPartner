part of 'assignment_create_flow.dart';

/// 本机执行的绑定与落账（`02` §2.3、§2.4.2）。
///
/// ## 为什么单独一个 part
///
/// `assignment_create_flow.dart` 已经到 700 行上限（`scripts/check_file_size_ratchet.py`
/// 的「已拆模块」档）。这两块是**本机专属**的收尾工作：把本批附件与目标笔记绑给
/// 这条任务、把本机报告写进宿主报告总账。它们与远程派活没有交集，搬出来不改变
/// 任何调用点。
extension AssignmentLocalBinding on AssignmentCreateFlow {
  /// 把本批附件与目标笔记绑定给这条本机任务。
  ///
  /// 只绑**这一条**：附件取自用户这次真实提交的批次，笔记是壳侧核实过的那一篇。
  /// 没指定笔记时 [noteRecordId] 为空，`note_attach_material` 会如实回
  /// 「这轮没有指定笔记」，由伙伴回去问清，而不是自己挑一篇。
  Future<void> bindMaterialBatch({
    required String assignmentId,
    required List<PendingWorkspaceFile> files,
    String? noteRecordId,
    int? noteVersion,
  }) async {
    if (files.isEmpty && (noteRecordId == null || noteRecordId.isEmpty)) {
      return;
    }
    final List<MaterialAttachment> attachments = <MaterialAttachment>[];
    for (final PendingWorkspaceFile file in files) {
      attachments.add(
        MaterialAttachment(
          name: file.name,
          bytes: await file.readBytes(),
          mime: file.mime,
          collectionAuthorized: file.collectionAuthorized,
        ),
      );
    }
    BoundMaterialAttachments.shared.bind(
      binding: LocalMaterialBinding(
        assignmentId: assignmentId,
        noteRecordId: noteRecordId,
        noteVersion: noteVersion,
      ),
      attachments: attachments,
    );
  }

  /// 把本机报告写进宿主报告总账，让掌控板与详情页与电脑端读到同一份。
  ///
  /// **为什么本机也要落这张表**（裁定「本机报告工具补齐三项」）：`plan` /
  /// `next` / `blocker` 只有进 `host_session_reports` 才会被看板与详情页读到；
  /// 只写 `worker_assignments` 的话，同一份报告在电脑端有计划、在手机端没有。
  /// 落点复用宿主侧同类形状，不新建表、不加列。
  ///
  /// 会话 id 用本机行的壳侧身份（`worker_assignments.session_id`），与派活行
  /// 一一对应；`call_id` 加 `local:` 前缀，绝不与宿主 `tool/call` 的 id 撞车。
  /// 写库失败只记日志：进度是附加信息，不该把已经跑完的报告判成失败。
  Future<void> persistLocalReportRow({
    required String assignmentId,
    required String sessionId,
    required agent.Report report,
  }) async {
    try {
      final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(
        db: store.db,
      );
      final HostSessionReportRow? previous = await mirrorStore
          .latestReportForSession(sessionId);
      final int nextSeq = (previous?.seq ?? 0) + 1;
      final DateTime at = clock();
      await mirrorStore.insertReport(
        callId: 'local:$assignmentId@$nextSeq',
        sessionId: sessionId,
        personaKey: personaKeyOf(),
        assignmentId: assignmentId,
        state: report.state.wire,
        summary: report.summary.trim(),
        expectsReply: report.expectsReply,
        planJson: HostSessionMirrorStore.encodePlanAndWorkpadJson(
          plan: report.plan,
        ),
        nextText: report.next,
        blocker: report.blocker,
        seq: nextSeq,
        reportedAt: at.toIso8601String(),
        ingestedAt: at.toIso8601String(),
      );
    } on Object catch (error) {
      AppLogger.instance.w(
        '本机报告落账失败 assignment=$assignmentId kind=${error.runtimeType}',
        tag: 'Worker',
      );
    }
  }
}
