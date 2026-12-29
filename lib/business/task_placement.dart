/// 单条任务改父级前的检查。只读直接父级的删除状态，沿祖先链检查是否回到自己。
/// 已存在的无关环或断链只终止遍历。提交时仍由事务重新检查父级。
Future<String?> checkTaskParent(
  int taskId,
  int parentId,
  Future<({int? parentId, bool deleted})?> Function(int id) read,
) async {
  if (parentId == taskId) return 'hierarchy-cycle';
  final parent = await read(parentId);
  if (parent == null) return 'task_parent_missing';
  if (parent.deleted) return 'task_parent_deleted';

  final seen = <int>{parentId};
  int? cursor = parent.parentId;
  while (cursor != null) {
    if (cursor == taskId) return 'hierarchy-cycle';
    if (!seen.add(cursor)) break;
    cursor = (await read(cursor))?.parentId;
  }
  return null;
}
