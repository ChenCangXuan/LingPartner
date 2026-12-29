part of 'chat_attachment_service.dart';

/// 进程级待上传附件暂存区：按发起派活的主/分支对话 sessionId 归集。
///
/// 同轮共享纪律：对话轮运行期间（[beginTurn] 至 [endTurn]），[takeForSession]
/// 与 [peekForSession] 均返回当轮共享附件副本而不提前抽空，避免同轮拆派多单时第二单丢图；
/// 轮次结束由 [endTurn] 统一清理。轮外调用 [takeForSession] 保持历史弹出语义兼容单测。
class PendingWorkspaceAttachments {
  PendingWorkspaceAttachments._();

  static final PendingWorkspaceAttachments shared =
      PendingWorkspaceAttachments._();

  final Map<String, List<PendingWorkspaceFile>> _bySession =
      <String, List<PendingWorkspaceFile>>{};
  final Map<String, List<PendingWorkspaceFile>> _byWorkerSession =
      <String, List<PendingWorkspaceFile>>{};
  final Map<String, int> _activeTurnDepth = <String, int>{};

  void stageForSession(
    String sessionId,
    Iterable<PendingWorkspaceFile> files,
  ) {
    final List<PendingWorkspaceFile> list = files.toList(growable: false);
    if (list.isEmpty) return;
    _bySession.putIfAbsent(sessionId, () => <PendingWorkspaceFile>[]).addAll(
      list,
    );
  }

  /// 标记指定会话进入活跃对话轮：轮内多次取附件共享同一批文件，不因首单抽空。
  void beginTurn(String sessionId) {
    if (sessionId.isEmpty) return;
    _activeTurnDepth[sessionId] = (_activeTurnDepth[sessionId] ?? 0) + 1;
  }

  /// 结束指定会话的活跃对话轮，并在最外层轮次结束时清空当轮附件缓存。
  void endTurn(String sessionId) {
    if (sessionId.isEmpty) return;
    final int current = _activeTurnDepth[sessionId] ?? 0;
    if (current <= 1) {
      _activeTurnDepth.remove(sessionId);
      _bySession.remove(sessionId);
    } else {
      _activeTurnDepth[sessionId] = current - 1;
    }
  }

  /// 只读查看指定会话当前暂存的附件（绝不抽空）。
  List<PendingWorkspaceFile> peekForSession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) {
      return const <PendingWorkspaceFile>[];
    }
    final List<PendingWorkspaceFile>? hits = _bySession[sessionId];
    if (hits == null || hits.isEmpty) {
      return const <PendingWorkspaceFile>[];
    }
    return List<PendingWorkspaceFile>.unmodifiable(hits);
  }

  /// 将当前轮已暂存的附件快照绑定到指定异步派活会话，防止 `endTurn` 先于后台上传清空。
  List<PendingWorkspaceFile> bindForWorkerSession({required String workerSessionId, required String? sourceSessionId}) {
    final List<PendingWorkspaceFile> files = peekForSession(sourceSessionId);
    if (files.isEmpty || workerSessionId.trim().isEmpty) return const <PendingWorkspaceFile>[];
    return _byWorkerSession[workerSessionId.trim()] = List<PendingWorkspaceFile>.unmodifiable(files);
  }

  /// 优先按已绑定的异步派活会话取附件快照，否则回退到发起会话当前暂存区。
  List<PendingWorkspaceFile> takeForWorkerOrSession({required String workerSessionId, required String? sourceSessionId}) {
    final List<PendingWorkspaceFile>? bound = workerSessionId.trim().isEmpty ? null : _byWorkerSession.remove(workerSessionId.trim());
    return (bound != null && bound.isNotEmpty) ? bound : takeForSession(sourceSessionId);
  }

  List<PendingWorkspaceFile> takeForSession(String? sessionId) {
    if (sessionId != null && sessionId.isNotEmpty) {
      if ((_activeTurnDepth[sessionId] ?? 0) > 0) {
        return peekForSession(sessionId);
      }
      final List<PendingWorkspaceFile>? hits = _bySession.remove(sessionId);
      if (hits != null && hits.isNotEmpty) return hits;
    }
    return const <PendingWorkspaceFile>[];
  }

  void clearForSession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return;
    _bySession.remove(sessionId);
    _activeTurnDepth.remove(sessionId);
  }

  void clearAll() {
    _bySession.clear();
    _byWorkerSession.clear();
    _activeTurnDepth.clear();
  }
}
