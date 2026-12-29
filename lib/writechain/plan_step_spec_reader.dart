/// 步骤行读取器：把 `plan_steps_v2` 的行投影成 [StepSpec]（契约 `06` §6.1.3）。
///
/// ## 为什么在 `lib/writechain/` 而不是 `lib/ui/`
///
/// 本类**只依赖** `ProposalStore`（读库）与 `StepSpec`（写链的窄类型），
/// 不依赖任何 UI 类型。它原先放在 `lib/ui/partner_write_flow.dart`，那是
/// 「第一个调用方恰好在对话页」的历史位置，不是它该在的位置。
///
/// 两个具体代价促成了迁移（2026-11-08）：
///
/// 1. **分层反向依赖**：装配点 `lib/router/router_assembler.dart` 需要给
///    `WriteChain` 注入 `stepSpecReader`（否则 `execute` 会在「步骤行读不到」
///    处停止，见 `write_chain.dart` 的注释）。若本类留在 `lib/ui/`，
///    `lib/router/` 就得引 `lib/ui/`——那是反向依赖，且会撞
///    `test/router/router_loop_test.dart` 的分层断言。
/// 2. **它本来就是写链的适配层**：`WriteChain` 刻意不依赖 Drift 行类型
///    （否则单测要开库），所以需要一个「有库环境」的适配器把行投影成
///    `StepSpec`。这个适配器的归属是写链包，不是某个页面。
library;

import 'package:drift/drift.dart';
import 'package:dshpartner/writechain/proposal_store.dart';
import 'package:dshpartner/writechain/write_chain.dart';

import '../data/db/databases.dart';

/// 步骤行读取器：`plan_steps_v2` 行 → [StepSpec]。
///
/// [WriteChain.execute] 每认领一步就调一次 [read] 取该步的
/// `domain` / `module` / `operation` / `baseVersion`——它们**不是** payload
/// 的一部分（payload 只存 `payloadJson` 列的内容），所以必须从步骤行读。
///
/// **返回 null 表示「这一行不存在」**：`execute` 会据此停止并报
/// `步骤行读不到 step=N`，而不是猜一个 domain 继续执行。那是「不猜」的
/// 设计，不是缺陷。
class PlanStepSpecReader implements StepSpecReader {
  PlanStepSpecReader(this.store);

  final ProposalStore store;

  @override
  Future<StepSpec?> read(String planId, int stepIndex) async {
    final PlanStepV2Row? row =
        await (store.db.select(store.db.planStepsV2)..where(
              (t) => t.planId.equals(planId) & t.stepIndex.equals(stepIndex),
            ))
            .getSingleOrNull();
    if (row == null) return null;
    return StepSpec(
      domain: row.domain,
      module: row.module,
      operation: row.operation,
      baseVersion: row.baseVersion,
    );
  }
}
