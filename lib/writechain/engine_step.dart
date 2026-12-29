/// engine 步骤在写链侧的窄接口（契约点名文件；§0.27.2 薄封装先例）。
///
/// **主体在哪**：
/// - 产物引用的 jail 判定与壳侧读取/hash 在 `artifact_ref.dart`（`ArtifactFiles`）；
/// - 「engine 步产物必须已存在且可读」的预校验主体在 `precheck.dart`（`Precheck.run`，
///   其 engine 分支即 §6.1.2 v2 修订的落点）；
/// - engine 步并入写链的执行编排主体在 `write_chain.dart`（`WriteChain.execute`）。
///
/// **本文件不做什么**：不重复实现任何校验逻辑、不自建第二套产物解析、
/// 不给 engine 步另开执行路径（契约 `06:56`：不设第二条写入路径）。
/// 这里只有三件薄事：识别 engine 步、拿预校验结果、表达「没有 jail 根」
/// 这一种预校验无法发生的情形——它不是「跳过校验」，是稳定拒绝码
/// （口径来自 W1 任务书：含 engine 步的提案拿不到 jailRoot 时必须拒绝确认）。
library;

import 'payload_hash.dart';
import 'precheck.dart';

/// engine 步的识别与预校验入口（纯静态，无状态）。
abstract final class EngineSteps {
  /// engine 步的域键（与 `Precheck` / `WriteChain` 用的同一字面量）。
  static const String domainKey = 'engine';

  /// 没有工作区 jail 根时，含 engine 步的提案不得进入确认——稳定码。
  ///
  /// **为什么不复用 `PrecheckCode`**：`Precheck.run` 的 `jailRoot` 是必填参数，
  /// 「拿不到 jailRoot」这件事根本走不到它面前。这个码表达的是闸门在
  /// 预校验**之前**就拒绝了，语义不同，不该混进那个闭集。
  static const String jailRootRequiredCode = 'jail_root_required';

  /// 步骤里是否含 engine 步（判据是 `domain`，不靠 operation 猜——同 `Precheck`）。
  static bool any(List<FrozenStep> steps) =>
      steps.any((FrozenStep s) => s.domain == domainKey);

  /// 含 engine 步且缺 jailRoot → 返回拒绝应携带的稳定码；否则 null。
  static String? jailRootViolation({
    required List<FrozenStep> steps,
    required String? jailRoot,
  }) {
    if (jailRoot == null || jailRoot.isEmpty) {
      if (any(steps)) return jailRootRequiredCode;
    }
    return null;
  }

  /// 预校验入口（直接委托 `Precheck.run`，不加工、不补充第二套判据）。
  static Future<PrecheckResult> precheck({
    required List<FrozenStep> steps,
    required String jailRoot,
  }) => Precheck.run(steps: steps, jailRoot: jailRoot);
}
