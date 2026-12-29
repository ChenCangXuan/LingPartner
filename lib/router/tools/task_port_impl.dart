/// T1 任务读写 + T3 查询端口的生产实现（契约 `02` §2.2.2B T1/T3；验收 RW-23）。
///
/// ## 这一层补的是什么
///
/// 到 2026-11-03 夜，`RouterService` 的工具面里 T1 与 T3 装的都是 `Absent*`
/// 端口：模型能说话，但问「今天有什么任务」会得到稳定码 `no_port:T3`。
/// 那是「能聊天」与「能替你办事」的分界线，也是本文件存在的唯一理由。
///
/// ## 三条纪律（每条都有可执行形式，不是注释）
///
/// 1. **写须先读**（`12` §12.15）。工具层已经查过一次已读集合；端口侧
///    **必须再查一次**——`must-read-first` 是领域纪律，不是某个调用方的礼貌。
///    实现方式是：每个写方法第一件事就是 `context.enforceReadFirst()`。
/// 2. **不绕读守卫**。所有落库都经 [TaskRepository]（它持有 `ReadGuard`），
///    本文件**不直接碰 drift**。绕过去就等于把 T17/T18 的判据本体拆了。
/// 3. **失败用稳定码**。`DomainFailure` 的码串里不得出现正文、路径、SQL
///    （`09` 证据纪律）——它直接进模型上下文。
///
/// ## 为什么 ID 是字符串而库是整数
///
/// 端口面是 JSON（`DomainRecord`），id 只能写成字符串；任务库主键是
/// `INTEGER AUTOINCREMENT`（§12.2.1 列类型表）。转换只在本文件做：
/// 解析失败就报 `not_found:<原样 id>`，**不猜一个 id 出来**。
///
/// ## 为什么读工具回「全文」
///
/// T1 的 `task_read` 契约语义就是「读全文」，它同时也是已读集合的唯一来源。
/// 摘要读属于 T3（`query_tasks` 默认摘要、`full:true` 才进已读集合）。
library;

import 'package:drift/drift.dart' show Value;

import '../../business/record_repository.dart';
import '../../business/task_field_spec.dart';
import '../../business/task_graph.dart';
import '../../business/task_repository.dart';
import '../../core/partner/persona_keys.dart';
import '../../business/task_time.dart';
import '../../data/db/databases.dart';
import '../../data/memory/local_day.dart';
import '../session_registry.dart' show PartnerSessionIds;
import 'domain_ports.dart';
import 'record_port_impl.dart';

/// 任务域端口的 JSON 投影：**只暴露契约字段闭集**（§12.2.7 的 24 列）。
///
/// 为什么不做「把行 toJson 全量倒出去」：`TaskRow` 带内部字段与类型名，
/// 全量倒会污染模型 transcript；而且一旦有人给表加列，模型就会自动看到
/// 一个契约里没有的字段——那等于字段真源失效。
Map<String, Object?> taskRowToRecord(TaskRow r) => <String, Object?>{
  'id': '${r.id}',
  'title': r.title,
  'content': r.content,
  'createdAt': _iso(r.createdAt),
  'updatedAt': _iso(r.updatedAt),
  'deletedAt': _isoOrNull(r.deletedAt),
  'source': r.source,
  'version': r.version,
  'status': r.status,
  'completedAt': _isoOrNull(r.completedAt),
  'priority': r.priority,
  'sortOrder': r.sortOrder,
  'plannedStart': _isoOrNull(r.plannedStart),
  'plannedEnd': _isoOrNull(r.plannedEnd),
  'listId': r.listId == null ? null : '${r.listId}',
  'listGroupId': r.listGroupId == null ? null : '${r.listGroupId}',
  'parentTaskId': r.parentTaskId == null ? null : '${r.parentTaskId}',
  'siblingOrder': r.siblingOrder,
  'checklist': r.checklist,
  'recurrence': r.recurrence,
  'focusSeconds': r.focusSeconds,
  'focusSessions': r.focusSessions,
  'lastFocusSessionId': r.lastFocusSessionId,
};

/// T3 的**摘要投影**（W3：摘要不算读过，所以它必须少一些字段）。
///
/// 少掉的正是「改的时候会踩坑」的那几个（§12.15.2 逐条列过：
/// `parentTaskId` / `listId` / `listGroupId` / `siblingOrder` / `recurrence` /
/// `plannedStart` / `plannedEnd` / `checklist` / `content`）。
/// 摘要里没有它们，模型就没法凭摘要改对——这不是省 token，是**让 W3 有牙**。
///
/// [now] **必须由调用方给**：逾期判定是「今天」的判定，而「今天」跟逻辑日
/// 开关走（`12` §12.4.1 末段）。用真实时钟兜底会让「同一批查询里的两个任务
/// 用不同时刻判逾期」——跨零点那一刻真实发生过（T5 记过的同形缺陷）。
Map<String, Object?> taskRowToSummary(TaskRow r, {required DateTime now}) =>
    <String, Object?>{
      'id': '${r.id}',
      'title': r.title,
      'status': r.status,
      'priority': r.priority,
      'plannedStart': _isoOrNull(r.plannedStart),
      'plannedEnd': _isoOrNull(r.plannedEnd),
      'overdue': isTaskDateOverdue(r.plannedStart, status: r.status, now: now),
    };

Map<String, Object?> taskListToRecord(TaskListRow r) => <String, Object?>{
  'id': '${r.id}',
  'name': r.name,
  'sortOrder': r.sortOrder,
  'color': r.color,
};

String? _iso(DateTime? value) =>
    value == null ? null : IsoTime.local(value.toLocal());

String? _isoOrNull(DateTime? value) =>
    value == null ? null : IsoTime.local(value.toLocal());

/// T1 任务读写端口的生产实现。
class TaskPortImpl implements TaskPort {
  TaskPortImpl({
    required this.repository,
    DateTime Function()? clock,
    String personaKey = PartnerPersonaKeys.dafeiyu,
    String sessionId = PartnerSessionIds.mainConversation,
  }) : _clock = clock ?? DateTime.now,
       _personaKey = personaKey,
       _sessionId = sessionId;

  /// 任务域唯一读写通道（**持有读守卫**，写路径全部经它）。
  final TaskRepository repository;

  /// 终态时间戳的取值时钟（注入是为了单测可复算）。
  final DateTime Function() _clock;

  /// 提案的**来源人格**（契约 §6.1.1：`MutationProposal` 必含来源会话/轮次）。
  ///
  /// 为什么要进提案：契约 §6.1.4 末段「未决计划只在来源 persona 的会话
  /// 展示、确认与取消」——来源不写清，未决提案就会在别人的会话里冒出来。
  final String _personaKey;

  /// 提案的**来源会话**。
  ///
  /// 默认值就是主对话会话（`PartnerSessionIds.mainConversation`）：
  /// 模型工具面只服务主对话，Worker 会话走 draft 文件那条路（§6.2.4），
  /// 不经过本类。
  final String _sessionId;

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord?> readTask(String taskId) async {
    final int? id = _parseId(taskId);
    if (id == null) return null;
    final TaskRow? row = await repository.readTask(id);
    // `readTask` 已经把 id 记进仓储的读守卫；端口侧不再重复记。
    return row == null ? null : taskRowToRecord(row);
  }

  @override
  Future<List<DomainRecord>> readTasks(List<String> taskIds) async {
    final List<DomainRecord> out = <DomainRecord>[];
    for (final String raw in taskIds) {
      final DomainRecord? row = await readTask(raw);
      if (row != null) out.add(row);
    }
    return out;
  }

  @override
  Future<List<DomainRecord>> readLists() async {
    final List<TaskListRow> lists = await repository.queryLists();
    return <DomainRecord>[
      for (final TaskListRow r in lists) taskListToRecord(r),
    ];
  }

  @override
  Future<DomainRecord?> readList(String listId) async {
    final int? id = _parseId(listId);
    if (id == null) return null;
    final List<TaskListRow> lists = await repository.queryLists();
    for (final TaskListRow r in lists) {
      if (r.id == id) return taskListToRecord(r);
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // 写（**端口侧再查一次读纪律**）
  //
  // ## 本段全部走**提案**，不落库（审计 A7-01 的落点；契约 `06:97`）
  //
  // 契约 `06:97` 按**来源**把写入分成两类：
  // > **用户**在工作台、任务板和资料库内直接提交的……**不再弹总确认卡**；
  // > **模型发起的写入生成总确认卡**。
  //
  // 本类的每一个写方法都只被**工具面**调用（`task_tools.dart` 的
  // `task_create` / `task_update` / `task_delete` / `task_move` /
  // `task_set_parent` / `task_reorder`），即全部是**模型发起**。
  // 所以它们全部改走 `TaskRepository.*ViaProposal`：
  // **产出待确认提案，业务行零行**。
  //
  // ## 回执形态（裁定：不含 `task` 字段）
  //
  // 返回 `{proposalId, status, requiresSeparateAuthorization, summary}`。
  // **不给 `task` 对象**：那时库里根本没有那行，给一个「待创建的任务对象」
  // 会让模型拿它去「验证创建成功」，然后在下一轮把不存在的 id 当真。
  // 没有行就不给对象，这是结构性的诚实。
  //
  // 用户直编（页面表单、导入）不走本类——它们调 `TaskRepository` 的直编
  // 方法，那条路径的行为一字未改。
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord> createTask(
    DomainRecord fields, {
    required WriteContext context,
  }) async {
    // W4：新增不校验读取，但**批量上限与形态校验仍要走同一条闸门**。
    context.enforceReadFirst();
    final TasksCompanion draft = _companionOf(fields, creating: true);
    final TaskProposalResult result = await repository.createTaskViaProposal(
      _stampTerminal(draft),
      personaKey: _personaKey,
      sessionId: _sessionId,
    );
    return _proposalRecord(result, 'create-failed');
  }

  @override
  Future<List<DomainRecord>> createTasks(
    List<DomainRecord> items, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    if (items.isEmpty) return const <DomainRecord>[];
    // **批内图校验必须先于提案**（契约 `12` §12.3；审计 A12-04/A12-05/A12-06，P0）。
    //
    // 修前：`TaskGraphValidator.check` 零生产调用点，六类错误码只出现在单测里。
    // 批量建任务的 `taskRef`/`parentTaskRef` 在 `_companionOf` 被当未知键直接拒，
    // 而「拦下」实际发生在落库阶段的 `_requireDepthOk`——那正是契约 §12.3
    // 明禁的旧路径形态：**先写再校验**。
    //
    // ## 2026-11-08 修正：**ref 是可选的，不是必需的**
    //
    // 首版把「没有 taskRef」判成 `task_ref_missing` 并整批拒绝——那是一个
    // 真实回归：工具 schema（`task_tools.dart`）从未要求 `creates`
    // 里带 `taskRef`，而带了的又会在 `_companionOf` 的 `default` 分支撞
    // `field_unknown`（`taskRef` 不是任务表字段，它只是**批内引用**）。
    //
    // 结果是：**批量建任务无论带不带 ref 都会失败**。这正是「为了修一条
    // 契约而破坏另一条」的典型形态。
    //
    // 正确语义（契约 §12.3）：
    // - `taskRef` **只在批内需要互相引用时才存在**（父任务与子任务同批建）。
    //   没有 ref 的任务就是「独立的一条」，不需要参与图校验。
    // - 有 ref 的才进图校验；一条都没有 ref 时整批跳过校验（不是失败）。
    // - `taskRef` / `parentTaskRef` 在 `_companionOf` 之前必须被剥掉——
    //   它们不是任务字段。
    //
    // 所以：**先剥 ref，再用剥下来的 ref 做图校验，最后把剥净的字段
    // 交给 `_companionOf`**。顺序反了就会重现上面那个回归。
    final List<BatchTaskRef> refs = <BatchTaskRef>[];
    final List<DomainRecord> stripped = <DomainRecord>[];
    for (int i = 0; i < items.length; i++) {
      final DomainRecord item = items[i];
      final Object? ref = item['taskRef'];
      final Object? parentRef = item['parentTaskRef'];
      // 剥掉两个**非表字段**（它们是批内引用，落库时不存在）。
      final DomainRecord clean = <String, Object?>{
        for (final MapEntry<String, Object?> e in item.entries)
          if (e.key != 'taskRef' && e.key != 'parentTaskRef') e.key: e.value,
      };
      stripped.add(clean);
      // 只有带 ref 的才进图。
      if (ref is String && ref.trim().isNotEmpty) {
        refs.add(
          BatchTaskRef(
            recordIndex: i,
            taskRef: ref,
            parentTaskRef: parentRef is String ? parentRef : null,
          ),
        );
      }
    }
    // **没有一条带 ref 时跳过图校验**：那是「一批独立任务」，不是错误。
    if (refs.isNotEmpty) {
      final TaskGraphCheck graph = TaskGraphValidator.check(tasks: refs);
      if (graph.blocksWholeBatch) {
        // **整批拒绝，不部分接受**（§12.3 处置规则 1）。
        // 抛 `DomainFailure` 让工具面回稳定码，而不是返回一条假成功的记录。
        throw DomainFailure(
          'task_graph_invalid:${graph.codes.join(",")}',
          'batch',
        );
      }
    }
    final List<TasksCompanion> drafts = <TasksCompanion>[
      for (final DomainRecord item in stripped)
        _companionOf(item, creating: true),
    ];
    final TaskProposalResult result = await repository.createTasksViaProposal(
      drafts,
      personaKey: _personaKey,
      sessionId: _sessionId,
    );
    // 批量也是**一个**提案（契约 `06:66`：不得拆分确认规避摘要），
    // 所以回执只有一条记录，`stepCount` 说明它含几步。
    return <DomainRecord>[_proposalRecord(result, 'create-failed')];
  }

  @override
  Future<DomainRecord> updateTask(
    String taskId,
    DomainRecord patch, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseId(taskId);
    if (id == null) throw DomainFailure('not_found:task', taskId);
    final TaskProposalResult result = await repository.updateTaskViaProposal(
      id,
      _stampTerminal(_companionOf(patch, creating: false)),
      personaKey: _personaKey,
      sessionId: _sessionId,
    );
    return _proposalRecord(result, 'update-failed', detail: taskId);
  }

  @override
  Future<List<DomainRecord>> updateTasks(
    List<DomainRecord> patches, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    // **聚成一个提案**（契约 `06:66`）：批 5 条 = 一张卡 5 步。
    final Map<int, TasksCompanion> byId = <int, TasksCompanion>{};
    for (final DomainRecord entry in patches) {
      final String id = '${entry['id']}';
      final int? parsed = _parseId(id);
      if (parsed == null) throw DomainFailure('not_found:task', id);
      final Map<String, Object?> patch = <String, Object?>{
        for (final MapEntry<Object?, Object?> e in entry.entries)
          if ('${e.key}' != 'id') '${e.key}': e.value,
      };
      byId[parsed] = _stampTerminal(_companionOf(patch, creating: false));
    }
    final TaskProposalResult result = await repository.updateTasksViaProposal(
      byId,
      personaKey: _personaKey,
      sessionId: _sessionId,
    );
    return <DomainRecord>[_proposalRecord(result, 'update-failed')];
  }

  @override
  Future<DomainRecord> deleteTask(
    String taskId, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseId(taskId);
    if (id == null) throw DomainFailure('not_found:task', taskId);
    final TaskProposalResult result = await repository.deleteTaskViaProposal(
      id,
      personaKey: _personaKey,
      sessionId: _sessionId,
    );
    return _proposalRecord(result, 'delete-failed', detail: taskId);
  }

  @override
  Future<DomainRecord> moveTask(
    String taskId, {
    String? toListId,
    String? toGroupId,
    int? sortOrder,
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseId(taskId);
    if (id == null) throw DomainFailure('not_found:task', taskId);
    final TaskProposalResult result = await repository.moveTaskViaProposal(
      id,
      toListId: _parseId(toListId),
      toGroupId: _parseId(toGroupId),
      sortOrder: sortOrder,
      personaKey: _personaKey,
      sessionId: _sessionId,
    );
    return _proposalRecord(result, 'move-failed', detail: taskId);
  }

  @override
  Future<DomainRecord> setTaskParent(
    String taskId,
    String? parentTaskId, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseId(taskId);
    if (id == null) throw DomainFailure('not_found:task', taskId);
    // 空串/纯空白 = 解除父子（工具层就是这么传的，见 `task_tools.dart` 描述）。
    final String? parentRaw =
        (parentTaskId == null || parentTaskId.trim().isEmpty)
            ? null
            : parentTaskId.trim();
    final int? parent = parentRaw == null ? null : _parseId(parentRaw);
    if (parentRaw != null && parent == null) {
      throw DomainFailure('bad_argument:parentTaskId', parentRaw);
    }
    final TaskProposalResult result =
        await repository.setTaskParentViaProposal(
          id,
          parent,
          personaKey: _personaKey,
          sessionId: _sessionId,
        );
    return _proposalRecord(result, 'update-failed', detail: taskId);
  }

  @override
  Future<DomainRecord> reorderTasks(
    String listId,
    List<String> orderedTaskIds, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseId(listId);
    if (id == null) throw DomainFailure('not_found:list', listId);
    final List<int> ordered = <int>[];
    for (final String raw in orderedTaskIds) {
      final int? taskId = _parseId(raw);
      if (taskId == null) throw DomainFailure('not_found:task', raw);
      ordered.add(taskId);
    }
    final TaskProposalResult result =
        await repository.reorderTasksViaProposal(
          id,
          ordered,
          personaKey: _personaKey,
          sessionId: _sessionId,
        );
    return _proposalRecord(result, 'reorder-failed', detail: listId);
  }

  /// 提案回执的 JSON 投影（**全类唯一的形态定义**）。
  ///
  /// ## 为什么不含 `task` 字段（裁定 1）
  ///
  /// 确认前库里没有那一行。给一个「待创建的任务对象」会让模型拿它去
  /// 「验证创建成功」，然后在下一轮把不存在的 id 当真——它会开始幻觉，
  /// 或者用一个假 id 去改别的行。**没有行就不给对象。**
  ///
  /// ## 为什么 `summary` 由壳生成而不是模型
  ///
  /// 契约 `06:93`：摘要「由壳从冻结步骤**确定性生成**，不由模型自由生成
  /// 承诺」。这里的 `summary` 取自 `ConfirmCardBuilder`（纯函数），
  /// 让模型能向用户如实转述「要做什么」，但不能改措辞。
  ///
  /// [failurePrefix] 是失败时的码前缀（`create-failed` 等），保持与旧回执
  /// 的稳定码族一致——调用方与测试按它判断失败类别。
  DomainRecord _proposalRecord(
    TaskProposalResult result,
    String failurePrefix, {
    String? detail,
  }) {
    if (!result.ok) {
      // **失败用稳定码**（`09` 证据纪律：不出现正文、路径、SQL）。
      // `_writeCode` 把仓储的码翻成端口码（`not-found` → `not_found:task`），
      // 保持与旧回执的稳定码族一致——调用方与测试按它判断失败类别。
      throw DomainFailure(
        '$failurePrefix:${_writeCode(result.code)}',
        detail,
      );
    }
    return <String, Object?>{
      'proposalId': result.proposalId,
      'status': 'pending_confirmation',
      'stepCount': result.stepCount,
      'requiresSeparateAuthorization': result.requiresSeparateAuthorization,
    };
  }

  // ---------------------------------------------------------------------------
  // 映射
  // ---------------------------------------------------------------------------

  /// 把端口面的 `DomainRecord` 转成 drift 的 `TasksCompanion`。
  ///
  /// **未知键一律拒绝，不静默丢弃**（§12.7 fail-closed 的同一条纪律）：
  /// 模型多传一个 `tags` 或 `reminder_time`，静默丢掉会让它以为写成功了，
  /// 而用户会发现「我说了要加标签，加完就没了」。拒绝时给出键名——
  /// 键名是 schema 面的事实，不含用户正文。
  ///
  /// [creating] 为真时 `title` 必填（库 `requiredDuringInsert: true`）。
  TasksCompanion _companionOf(DomainRecord fields, {required bool creating}) {
    Value<String> title = const Value<String>.absent();
    Value<String> content = const Value<String>.absent();
    Value<String> status = const Value<String>.absent();
    Value<String> priority = const Value<String>.absent();
    Value<String> source = const Value<String>.absent();
    Value<int> sortOrder = const Value<int>.absent();
    Value<double> siblingOrder = const Value<double>.absent();
    Value<DateTime?> plannedStart = const Value<DateTime?>.absent();
    Value<DateTime?> plannedEnd = const Value<DateTime?>.absent();
    Value<int?> listId = const Value<int?>.absent();
    Value<int?> listGroupId = const Value<int?>.absent();
    Value<int?> parentTaskId = const Value<int?>.absent();
    Value<String?> checklist = const Value<String?>.absent();
    Value<String?> recurrence = const Value<String?>.absent();

    for (final MapEntry<String, Object?> entry in fields.entries) {
      final String key = entry.key;
      final Object? value = entry.value;
      switch (key) {
        case 'id':
        case 'createdAt':
        case 'updatedAt':
        case 'deletedAt':
        case 'completedAt':
        case 'droppedAt':
        case 'version':
        case 'focusSeconds':
        case 'focusSessions':
        case 'lastFocusSessionId':
          // 这些列**不接受模型写**：`id`/时间戳/版本由壳铸造，
          // 专注累计只由专注结算写（§12.5）。静默收下会让模型能伪造
          // 「已完成」或把专注时长改大。
          if (creating) break;
          throw DomainFailure('field_not_writable', key);
        case 'title':
          title = Value<String>(_asString(value, key));
        case 'content':
          content = Value<String>(_asString(value, key));
        case 'note':
          if (!content.present) {
            content = Value<String>(_asString(value, 'content'));
          }
        case 'status':
          final String s = _asString(value, key);
          if (!TaskFieldSpec.statusValues.contains(s)) {
            throw DomainFailure('bad_argument:status', s);
          }
          status = Value<String>(s);
        case 'priority':
          final String p = _asString(value, key);
          if (!kTaskPriorityValues.contains(p)) {
            throw DomainFailure('bad_argument:priority', p);
          }
          priority = Value<String>(p);
        case 'source':
          source = Value<String>(_asString(value, key));
        case 'sortOrder':
          sortOrder = Value<int>(_asInt(value, key));
        case 'siblingOrder':
          siblingOrder = Value<double>(_asDouble(value, key));
        case 'plannedStart':
          plannedStart = Value<DateTime?>(_asDate(value, key));
        case 'dueAt':
          if (!plannedStart.present) {
            plannedStart = Value<DateTime?>(_asDate(value, 'plannedStart'));
          }
        case 'plannedEnd':
          plannedEnd = Value<DateTime?>(_asDate(value, key));
        case 'listId':
          listId = Value<int?>(_asRef(value, key));
        case 'listGroupId':
          listGroupId = Value<int?>(_asRef(value, key));
        case 'parentTaskId':
          parentTaskId = Value<int?>(_asRef(value, key));
        case 'checklist':
          checklist = Value<String?>(_asNullableString(value, key));
        case 'recurrence':
          recurrence = Value<String?>(_asNullableString(value, key));
        default:
          // **未知键拒绝**（见方法注释）。`listName`/`groupName` 是 §12.2.6
          // 的按名解析形态，它属于**提案冻结**阶段，不是端口面——
          // 端口只收已解析的 id，否则「解析」这件事就跑到写路径里了。
          throw DomainFailure('field_unknown', key);
      }
    }

    if (creating) {
      final Value<String> t = title;
      if (!t.present || t.value.trim().isEmpty) {
        throw const DomainFailure('missing_argument', 'title');
      }
    }

    return TasksCompanion(
      title: title,
      content: content,
      status: status,
      priority: priority,
      source: source,
      sortOrder: sortOrder,
      siblingOrder: siblingOrder,
      plannedStart: plannedStart,
      plannedEnd: plannedEnd,
      listId: listId,
      listGroupId: listGroupId,
      parentTaskId: parentTaskId,
      checklist: checklist,
      recurrence: recurrence,
    );
  }

  /// 终态时间戳补齐（**库 CHECK 强制，不是便利**）。
  ///
  /// `task_tables_v2.dart` 的两条约束：
  /// `CHECK (status <> 'completed' OR completed_at IS NOT NULL)`、
  /// `CHECK (status <> 'dropped' OR dropped_at IS NOT NULL)`。
  ///
  /// 少了这一步，任何「新建时就已完成」或「直接把状态改成 dropped」的写入
  /// 都会在 INSERT/UPDATE 撞 CHECK，而回执只会说 `unexpected`——
  /// 根因只是少写了一个赋值。这个坑在 `TaskBatchCommitter` 已经
  /// 踩过一次，这里在端口层同样补上。
  ///
  /// **非终态要把两个时间戳显式清空**：从 `completed` 改回 `pending` 时
  /// 只改状态会把 `completed_at` 留在行上，于是「已完成时间」和
  /// 「当前状态」自相矛盾——任务板标红与否、导出与对账都读那一列。
  TasksCompanion _stampTerminal(TasksCompanion c) {
    final Value<String> status = c.status;
    if (!status.present) {
      // 状态没改：时间戳也不该动（改标题不该顺手清空完成时间）。
      return c;
    }
    // **二值闭集**（2026-11-05 修订）：`pending` / `completed`。
    // 「放弃」不是状态，是删除（软删 `deletedAt`），所以没有 dropped 分支，
    // 也没有 droppedAt 列——状态与时间戳一一对应，不留第二种终态。
    return switch (status.value) {
      'completed' => c.copyWith(
        completedAt: Value<DateTime?>(_clock()),
      ),
      _ => c.copyWith(
        completedAt: const Value<DateTime?>(null),
      ),
    };
  }

  ///
  /// 两套码不是重复：仓储说的是「写这件事怎么了」（`not-found`），
  /// 端口要的是「哪个域、哪条」（`not_found:task`）。带域号是因为
  /// 模型一次可能同时拿到任务与记录的失败，没有域号它分不清该改哪边。
  static String _writeCode(String? code) => switch (code) {
    null => 'write-failed',
    'must-read-first' => 'must-read-first',
    'not-found' => 'not_found:task',
    'hierarchy-cycle' => 'hierarchy-cycle',
    'task_parent_missing' => 'task_parent_missing',
    'task_parent_deleted' => 'task_parent_deleted',
    _ => code,
  };

  static int? _parseId(String? raw) {
    if (raw == null) return null;
    return int.tryParse(raw.trim());
  }

  static String _asString(Object? value, String key) {
    if (value is String) return value;
    throw DomainFailure('bad_argument', key);
  }

  static String? _asNullableString(Object? value, String key) {
    if (value == null) return null;
    if (value is String) return value;
    throw DomainFailure('bad_argument', key);
  }

  static int _asInt(Object? value, String key) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    throw DomainFailure('bad_argument', key);
  }

  static double _asDouble(Object? value, String key) {
    if (value is num) return value.toDouble();
    throw DomainFailure('bad_argument', key);
  }

  /// 引用列（`listId`/`listGroupId`/`parentTaskId`）：**整数 id 的字符串形态**。
  static int? _asRef(Object? value, String key) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is String) {
      if (value.trim().isEmpty) return null;
      final int? parsed = int.tryParse(value.trim());
      if (parsed == null) throw DomainFailure('bad_argument', key);
      return parsed;
    }
    throw DomainFailure('bad_argument', key);
  }

  static DateTime? _asDate(Object? value, String key) {
    if (value == null) return null;
    if (value is DateTime) return value;
    if (value is String) {
      if (value.trim().isEmpty) return null;
      final DateTime? parsed = DateTime.tryParse(value.trim());
      if (parsed == null) throw DomainFailure('bad_argument', key);
      return parsed;
    }
    throw DomainFailure('bad_argument', key);
  }
}

/// 优先级闭集（**文本三档**，`task_tables_v2.dart` + 库 CHECK）。
///
/// 为什么不复用 `TaskFieldSpec`：那个类型里只有列名与归一键，
/// 值集是「库 CHECK 的事实」；放在这里让「端口收什么」与「库收什么」
/// 在同一处可见。两边不一致时库 CHECK 会拒（那是最后一道闸）。
const List<String> kTaskPriorityValues = <String>['low', 'medium', 'high'];

/// T3 查询端口的生产实现（**只读**）。
///
/// 只读是类型约束：`QueryPort` 没有任何写方法，本类也没有写库句柄。
class QueryPortImpl implements QueryPort {
  QueryPortImpl({
    required this.repository,
    this.records,
    this.workspaceActivity,
  });

  final TaskRepository repository;

  /// 工作区当日活动的执行器（方案 P2-c）。
  ///
  /// **可为 null**：为 null 时 [queryWorkspaceActivity] 返回 `unknown` 且带
  /// `reason: 'no_runner'`——**不返回空报告**（那等于把「没接」说成「今天没干活」）。
  ///
  /// 为什么执行器由外部注入：Router 侧不碰进程（`lib/core/compute/compute_sandbox.dart` 的
  /// `deniedProcessRun`/`deniedProcessStart`），也不该知道宿主怎么连。
  final WorkspaceActivityRunner? workspaceActivity;

  /// 记录域仓储（T3 的记录半边）。
  ///
  /// **可为 null**：任务域的单测不需要记录库。为 null 时
  /// [queryRecords] 报 `no_port:T3-records`（**不返回空集合**——
  /// 空集合是假成功，模型会当成「没有笔记」汇报给用户）。
  final RecordRepository? records;

  /// `full` 为真时返回全文并**计入已读集合**（W1/W3：摘要不进已读集）。
  ///
  /// 这条分界是本类最容易写错的地方：`full: true` 必须真的把 id 记进
  /// 读守卫，否则模型「查了全文再改」会拿到 `must-read-first`，
  /// 而它明明刚刚看过——那种挫败感会让它转而尝试别的手段。
  @override
  Future<List<DomainRecord>> queryTasks({
    List<String>? status,
    String? dueFrom,
    String? dueTo,
    String? listId,
    String? groupId,
    String? keyword,
    bool full = false,
    int limit = 50,
    DateTime? now,
  }) async {
    final List<String>? statuses = _validStatuses(status);
    final TaskQuery query = TaskQuery(
      listId: _parseId(listId),
      statuses: statuses,
      listGroupId: _parseId(groupId),
      dueFrom: _parseDate(dueFrom),
      dueTo: _parseDate(dueTo),
      keyword: keyword,
      limit: limit <= 0 ? null : limit,
    );
    final List<TaskRow> rows = await repository.queryTasks(query);
    if (full) {
      // **全文查询才记已读**，逐条记（仓储的 `readTask` 记的是单条全文读）。
      for (final TaskRow row in rows) {
        repository.readGuard.recordFullRead('${row.id}');
      }
    }
    return <DomainRecord>[
      for (final TaskRow row in rows)
        // 逾期判定用**同一个 now** 判全批：用真实时钟会让跨零点那一批
        // 里一半任务按昨天判、一半按今天判。
        full
            ? taskRowToRecord(row)
            : taskRowToSummary(row, now: now ?? DateTime.now()),
    ];
  }

  @override
  Future<List<DomainRecord>> queryRecords({
    String? typeKey,
    String? folder,
    String? keyword,
    bool full = false,
    int limit = 50,
    DateTime? createdFrom,
    DateTime? createdTo,
  }) async {
    final RecordRepository? repo = records;
    if (repo == null) {
      // **如实报未接**，不返回空集合——空集合是假成功
      // （模型会当成「没有笔记」汇报给用户）。
      throw const DomainFailure('no_port:T3-records');
    }

    // 类型与文件夹**走仓储的 where**（不是取全量再过滤）：
    // 记录可能上万条，全量取回再筛会让一次查询吃掉几百毫秒并撑爆内存。
    final List<RecordV2Row> rows = await repo.listRecords(
      typeKey: typeKey,
      folderPath: folder,
    );

    // 关键词与时间窗**在内存里筛**：跨库全文检索（FTS）尚未迁移，
    // 而记录域的正文不是 FTS 索引。这条边界必须写进描述里，
    // 否则模型会以为 `keyword` 是全文检索（它只匹配标题与正文的子串）。
    final String kw = (keyword ?? '').trim().toLowerCase();
    final List<RecordV2Row> filtered = <RecordV2Row>[
      for (final RecordV2Row r in rows)
        if (_recordMatches(r, kw, createdFrom, createdTo)) r,
    ];

    // 按更新时间倒序（最新的在前）：用户问「我上次写的」时看的是这个顺序。
    filtered.sort(
      (RecordV2Row a, RecordV2Row b) => b.updatedAt.compareTo(a.updatedAt),
    );
    final int take = limit <= 0 ? filtered.length : limit;
    final List<RecordV2Row> page = filtered.take(take).toList();

    if (full) {
      // **全文查询才记已读**（W1/W3：摘要不进已读集合）。
      // 逐条记（仓储的 `readRecord` 记的是单条全文读）。
      for (final RecordV2Row row in page) {
        repo.readGuard.recordFullRead(row.id);
      }
    }
    return <DomainRecord>[
      for (final RecordV2Row row in page)
        full ? recordRowToRecord(row) : recordRowToSummary(row),
    ];
  }

  static bool _recordMatches(
    RecordV2Row r,
    String keyword,
    DateTime? createdFrom,
    DateTime? createdTo,
  ) {
    if (createdFrom != null && r.createdAt.isBefore(createdFrom)) return false;
    if (createdTo != null && r.createdAt.isAfter(createdTo)) return false;
    if (keyword.isEmpty) return true;
    // 只匹配标题与正文子串。**不匹配 fieldsJson**：那里是结构化字段，
    // 命中它会让「搜 Flutter」搜出所有 `{"framework":"Flutter"}` 的记录，
    // 用户无法理解为什么这些会被算作「写了 Flutter」。
    return r.title.toLowerCase().contains(keyword) ||
        r.content.toLowerCase().contains(keyword);
  }

  @override
  Future<DomainRecord> aggregateListProgress({
    String? rootListId,
    DateTime? now,
    int depth = 3,
  }) async =>
      repository.aggregateListProgress(
        rootListId: _parseId(rootListId),
        now: now,
        depth: depth,
      );

  /// 查工作区当日活动（方案 P2-c；契约 `05` §5.1.6）。
  ///
  /// ## 三态怎么来的
  ///
  /// 由注入的 [workspaceActivity] 执行器决定，执行器负责跑宿主侧脚本并映射退出码：
  /// `0` → [WorkspaceActivityState.has]，`20` → `none`，其余 → `unknown`。
  ///
  /// ## 为什么端口不自己跑脚本
  ///
  /// Router 侧不碰进程（`compute` 沙箱禁 `Process.run`/`Process.start`，
  /// 见 `lib/core/compute/compute_sandbox.dart` 的 `deniedProcessRun`）。执行器由装配层注入，
  /// 这样 Router 本体仍然"不知道引擎/宿主怎么连"（`router_loop_test.dart` 的
  /// 反向断言也依赖这一点）。
  ///
  /// ## 未注入执行器时返回 unknown
  ///
  /// 不能返回空报告：那等于把「没接」说成「今天没干活」。
  @override
  Future<WorkspaceActivityReport> queryWorkspaceActivity({
    String? workspaceKey,
    String? date,
  }) async {
    final WorkspaceActivityRunner? runner = workspaceActivity;
    if (runner == null) {
      return WorkspaceActivityReport(
        state: WorkspaceActivityState.unknown,
        workspaceKey: workspaceKey ?? '',
        date: date ?? '',
        reason: 'no_runner',
      );
    }
    return runner(workspaceKey: workspaceKey, date: date);
  }

  /// 状态过滤：**闭集外的值一律拒**，不静默忽略。
  ///
  /// 静默忽略的后果很具体：模型传 `['todo']`（旧工程的看板词），
  /// 过滤被吞掉后它拿到全部任务，于是向用户汇报「今天有 5 件事」——
  /// 而那是全部任务的条数。拒绝会让它立刻改口。
  static List<String>? _validStatuses(List<String>? status) {
    if (status == null || status.isEmpty) return null;
    for (final String s in status) {
      if (!TaskFieldSpec.statusValues.contains(s)) {
        throw DomainFailure('bad_argument:status', s);
      }
    }
    return status;
  }

  static DateTime? _parseDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final DateTime? parsed = DateTime.tryParse(raw.trim());
    if (parsed == null) throw DomainFailure('bad_argument', raw);
    return parsed;
  }

  static int? _parseId(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final int? parsed = int.tryParse(raw.trim());
    if (parsed == null) throw DomainFailure('bad_argument', raw);
    return parsed;
  }
}
