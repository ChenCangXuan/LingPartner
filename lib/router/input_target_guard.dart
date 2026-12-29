/// 对工具请求只作额外拒绝，不替代各工具原有授权和本人确认。
library;

import '../ui/partner/partner_context_anchor.dart';
import 'input_ref.dart';
import 'tools/assignment_tools.dart' show AssignmentToolNames;
import 'tools/host_question_tools.dart' show HostQuestionToolNames;
import 'tools/record_tools.dart' show RecordToolNames;
import 'tools/routine_tools.dart' show RoutineToolNames;
import 'tools/session_tools.dart' show SessionToolNames;
import 'tools/task_tools.dart' show TaskToolNames;

class InputTargetGuard {
  final Set<InputTarget> _exact = {};
  final Set<InputTarget> _ambiguous = {};

  /// 只加入已送入此次推理的消息，排队中途不能改变正在执行的请求。
  void admit(Iterable<InputRef?> inputs) {
    for (final ref in inputs) {
      if (ref == null) continue;
      final exact = ref.exactTarget;
      if (exact != null) {
        _exact.add(exact);
      } else {
        _ambiguous.addAll(ref.targetRefs);
      }
    }
  }

  /// 工具实际使用的唯一目标。不能拿备注、任务标题或另一种对象的同号键匹配。
  static InputTarget? fileTarget(String name, Map<String, Object?> args) {
    if (name == AssignmentToolNames.sendRequest ||
        name == AssignmentToolNames.review) {
      final id = args['assignmentId'] ?? args['assignment_id'];
      return id is String && id.isNotEmpty && id.trim() == id
          ? (kind: PartnerContextAnchorKind.mission, targetId: id)
          : null;
    }
    if (name != AssignmentToolNames.create) return null;
    final task = args['linkedTaskId'];
    final note = args['noteId'];
    if (task is String && task.trim().isNotEmpty && note == null) {
      return (kind: PartnerContextAnchorKind.task, targetId: task.trim());
    }
    if (note is String &&
        note.trim().isNotEmpty &&
        task == null &&
        args['kind'] == 'local') {
      return (kind: PartnerContextAnchorKind.record, targetId: note.trim());
    }
    return null;
  }

  /// 有歧义的种类只允许针对另一条明确、无冲突的目标操作。
  /// 不根据标题、正文、工具给出的别名或其他种类的同名键消除歧义。
  bool blocks(String name, Map<Object?, Object?> args) {
    if (_ambiguous.isEmpty) return false;
    bool uncertain(PartnerContextAnchorKind kind, Object? id) {
      if (!_ambiguous.any((t) => t.kind == kind)) return false;
      if (id is! String || id.trim().isEmpty) return true;
      final target = (kind: kind, targetId: id.trim());
      return !_exact.contains(target) || _ambiguous.contains(target);
    }

    bool ambiguousParent(Object? fields) {
      if (fields is! Map) return false;
      final parent = fields['parentTaskId'];
      return parent != null &&
          parent.toString().trim().isNotEmpty &&
          uncertain(PartnerContextAnchorKind.task, parent);
    }

    const mission = PartnerContextAnchorKind.mission;
    const task = PartnerContextAnchorKind.task;
    const record = PartnerContextAnchorKind.record;
    return switch (name) {
      AssignmentToolNames.stopAll ||
      SessionToolNames.archive => uncertain(mission, null),
      AssignmentToolNames.create =>
        uncertain(mission, null) ||
            (args['linkedTaskId'] != null &&
                uncertain(task, args['linkedTaskId'])) ||
            (args['noteId'] != null && uncertain(record, args['noteId'])),
      AssignmentToolNames.stop ||
      AssignmentToolNames.promote ||
      AssignmentToolNames.archive ||
      AssignmentToolNames.sendRequest ||
      AssignmentToolNames.review => uncertain(
        mission,
        args['assignmentId'] ?? args['assignment_id'],
      ),
      HostQuestionToolNames.answer => uncertain(
        PartnerContextAnchorKind.hostAsk,
        args['eventId'],
      ),
      TaskToolNames.create => ambiguousParent(args['fields']),
      TaskToolNames.update =>
        uncertain(task, args['id']) || ambiguousParent(args['patch']),
      TaskToolNames.setParent =>
        uncertain(task, args['id']) || ambiguousParent(args),
      TaskToolNames.delete || TaskToolNames.move => uncertain(task, args['id']),
      TaskToolNames.reorder =>
        args['ids'] is List &&
            (args['ids'] as List).any((id) => uncertain(task, id)),
      RecordToolNames.update ||
      RecordToolNames.delete => uncertain(record, args['id']),
      RoutineToolNames.cancel || RoutineToolNames.runNow => uncertain(
        PartnerContextAnchorKind.automationRule,
        args['routineId'],
      ),
      _ => false,
    };
  }
}
