/// 记忆巡检的补跑实现与校验上下文（W5-1 第 3 笔 3d 从 lib/main.dart 下沉）。
///
/// ## 职责边界
///
/// 两件只被巡检装配用到的件：
///
/// 1. `InspectorPortraitBackfill`：补跑某一天的画像阶段（空证据 → 走结转，不调模型）；
/// 2. `inspectorContext`：把「库里真实存在的 id」交给校验器，避免把指向真实任务的
///    记忆误判成孤儿（审核 F1 的安全边界）。
///
/// ## 与 main 的关系（3d 段口径）
///
/// 巡检装配仍在 `lib/main.dart` 的启动块里（复用同作用域的 store / personTable /
/// portraitStore / portraitGenerator），本文件只提供这两个可注入件，**不反向 import
/// 入口**，也不持有任何进程级状态。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../data/memory/memory_store.dart';
import '../../data/memory/portrait_store.dart';
import '../../data/partner_data_layer.dart';
import '../../present/memory_inspector.dart';
import '../../router/consolidation.dart';
import '../../worker/portrait_generator.dart';
import '../../worker/portrait_stage.dart';

/// 巡检补跑一天的实现（复用画像阶段的结转路径）。
///
/// 只做三件事：把 clock 勾到那一天、跑一次**空证据**的画像阶段、把结果折成
/// `PortraitBackfillOutcome`。证据为空必然走结转，**不调模型**——巡检补的是
/// 「断档的那一天」，不是重新生成一次画像。
class InspectorPortraitBackfill implements PortraitBackfillRunner {
  InspectorPortraitBackfill({
    required this.personaKey,
    required this.store,
    required this.portraitStore,
    required this.generator,
  });

  final String personaKey;
  final MemoryStore store;
  final PortraitStore portraitStore;
  final PortraitGenerator generator;

  @override
  Future<PortraitBackfillOutcome> backfillDay(DateTime day) async {
    final PortraitStage stage = PortraitStage(
      personaKey: personaKey,
      store: store,
      portraitStore: portraitStore,
      generator: generator,
      clock: () => day,
    );
    final PortraitStageResult result = await stage.run(
      evidence: const <ConsolidationEvidenceItem>[],
    );
    return PortraitBackfillOutcome(written: result.written, code: result.reason);
  }
}

/// 巡检第 1 项的校验上下文：把「库里真实存在的 id」交给校验器。
///
/// ## 为什么必须给（审核 F1，本波最重要的安全边界）
///
/// 判定孤儿的规则是「对象的 sources 解析不出来」，而 sources 指向的真实任务、
/// 记录、会话**都不在 personas 目录里**。不把它们的 id 给出来，校验器会把指向
/// 真实任务的 episode 一律判成孤儿，巡检就会把好记忆标成 stale——那不是少报
/// 一条，是改坏用户记忆。原则：**宁可少报一条孤儿，也不能误标**。
///
/// 只读：三张表各一次全表 select、journal 一次读、persona 目录一次列名。
/// 取集失败**不在这里吞**：由第 1 项折成 unjudgeable（context_unavailable）。
Future<MemoryValidationContextExtra> inspectorContext({
  required PartnerDataLayer layer,
  required MemoryStore store,
  required String personaKey,
  required Directory personaDir,
}) async {
  final Set<String> sessionIds = (await layer.partnerDatabase
          .select(layer.partnerDatabase.partnerSessions)
          .get())
      .map((session) => session.id)
      .toSet();
  final Set<String> taskIds = (await layer.taskDatabase
          .select(layer.taskDatabase.tasks)
          .get())
      .map((task) => task.id.toString())
      .toSet();
  final Set<String> recordIds = (await layer.recordsDatabase
          .select(layer.recordsDatabase.recordsV2)
          .get())
      .map((record) => record.id)
      .toSet();
  // journal 里的 id 是「历史上出现过的心智对象」：已删对象的旧引用仍可解析，
  // 这样第 1 项不会被历史账本本身拖出成批假孤儿。
  final Set<String> objectIds = <String>{};
  for (final JournalEvent event in await store.readJournal(personaKey)) {
    if (event.objectId.isNotEmpty) objectIds.add(event.objectId);
  }
  // `file:` 类引用的形状没有统一真源（有的是相对路径、有的是资源路径）：
  // 把 persona 目录里的相对路径与文件名都登记进去。**偏保守**——宁可让一条
  // 坏引用被放过（由第 6 项与人工兜住），也不让一条好引用被误判成孤儿。
  final Set<String> filePaths = <String>{'rollups.json'};
  try {
    for (final File file in personaDir
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()) {
      filePaths.add(p.relative(file.path, from: personaDir.path));
      filePaths.add(p.basename(file.path));
    }
  } on Object {
    // 目录还不存在（首启前的空 persona）时列不出名字是正常状态。
  }
  return MemoryValidationContextExtra(
    knownObjectIds: objectIds,
    knownSessionIds: sessionIds,
    knownTaskIds: taskIds,
    knownRecordIds: recordIds,
    knownFilePaths: filePaths,
  );
}
