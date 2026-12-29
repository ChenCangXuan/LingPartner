/// 计算族（1）：`compute`（契约 `06` §6.3.10）。
///
/// 这是 Router 退役 `compute` 的接收方（`06` §6.2.8）：手机 Worker 唯一
/// 「能算事」的工具。
///
/// **执行库原样复用** `lib/core/compute/compute_interpreter.dart` /
/// `lib/core/compute/compute_library.dart` / `lib/core/compute/compute_sandbox.dart`：契约原文写「执行库复用
/// `compute_sandbox.dart` 与 `compute_library.dart`」。另写一份解释器的后果是
/// 两处对「单位不认识」「循环超限」给出不同的码，而 §6.3.13 的失败码是闭集。
///
/// 参数名与 Router 侧不同（这里 `expression` / `bindings` / `timeoutMs`，
/// 那边 `script` / `vars` / `now`），所以不能直接复用 `ComputeTool.invoke`：
/// 那会让参数名与契约表对不上。本文件做**参数翻译 + 调同一个执行库**。
library;

import '../../core/compute/compute_eval.dart';
import '../../core/compute/compute_library.dart';
import '../../core/compute/compute_sandbox.dart';
import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 构建计算族。
List<LocalTool> buildComputeTools() => <LocalTool>[
  PhoneTool(
    spec: ToolSpec(
      name: PhoneToolNames.compute,
      family: PhoneToolFamilies.compute,
      description:
          '受限表达式求值：算术、日期、字符串、列表。纯函数、确定性。'
          '不是脚本执行环境——没有文件、网络、进程、isolate。'
          '预置函数：${ComputeLibrary.docs.join(' ; ')}',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'expression': param('string', '要执行的表达式或脚本，1–2000 字符'),
          'bindings': param('object', '注入的变量（≤20 键，值为标量或 ≤100 项数组）'),
          'timeoutMs': param('integer', '执行上限毫秒，1–5000，默认 1000'),
        },
        required: const <String>['expression'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String expression = ToolArgs.needString(args, 'expression');
      if (expression.length > 2000) {
        return const ToolResult.fail('bad_argument:expression(超过 2000 字符)');
      }
      final Map<String, Object?> bindings =
          ToolArgs.optMap(args, 'bindings') ?? const <String, Object?>{};
      if (bindings.length > 20) {
        return const ToolResult.fail('bad_argument:bindings(超过 20 键)');
      }
      final int timeoutMs = ToolArgs.optInt(args, 'timeoutMs') ?? 1000;
      if (timeoutMs < 1 || timeoutMs > 5000) {
        return const ToolResult.fail('bad_argument:timeoutMs(需 1–5000)');
      }

      // 契约给的是「执行上限毫秒」，沙箱给的是整套限额：只把墙钟换成调用方
      // 要的值，其余沿用生产默认（步数 / 深度 / 输出长度都要继续受控）。
      final ComputeSandboxLimits limits = ComputeSandboxLimits(
        wallClock: Duration(milliseconds: timeoutMs),
      );

      final ComputeRunResult run;
      try {
        run = runComputeScript(
          expression,
          vars: bindings,
          builtins: ComputeLibrary.byName,
          limits: limits,
        );
      } on ComputeAbort catch (abort) {
        return ToolResult.fail(abort.code);
      }
      if (run.abortCode != null) {
        return ToolResult.fail(run.abortCode!, draft: run.draft);
      }
      final Object? value;
      try {
        value = computeValueToJson(
          run.value,
          maxDepth: limits.maxNestingDepth,
          maxChars: limits.maxOutputChars,
        );
      } on ComputeAbort catch (abort) {
        return ToolResult.fail(abort.code, draft: run.draft);
      }
      return ToolResult.ok(<String, Object?>{
        'value': value,
        'steps': run.steps,
        if (run.draftTruncated) 'draftTruncated': true,
      }, draft: run.draft);
    },
  ),
];
