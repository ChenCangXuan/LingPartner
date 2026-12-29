/// 草稿只在对话写入事务内创建。失败时回滚提案，另行清理本轮暂存。
/// 不把原件或完整提案正文写入聊天记录。
final class DesktopDeliveryDraft {
  const DesktopDeliveryDraft({
    required this.freeze,
    required this.discard,
    this.separateWork = false,
  });

  final Future<List<String>> Function(String operation) freeze;
  final bool separateWork;
  final Future<void> Function() discard;
}
