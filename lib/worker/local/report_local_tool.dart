/// 手机 Worker 的报告工具（契约 `02` §2.5、§2.6.1；`06` §6.3.1 的工具面通则）。
///
/// ## 为什么单独一个文件
///
/// `update_task_progress` 是 Worker 对外暴露的唯一报告工具，也是循环里唯一被特殊
/// 对待的工具：`lib/worker/local/agent_loop.dart` 只对它的结果做报告解析与终态
/// 判定（按 callId 幂等）。工具名常量 [reportToolName] 因此必须由「定义这个工具
/// 的地方」导出——把字面量抄到循环里，改名字时两边会漂，而漂了之后的表现是
/// 「模型报了，Router 没收到」，最难查。
///
/// ## 四层闸的第二层落在这里
///
/// `02` §2.6 要求注册点物理分叉（[buildReportTool] 是唯一入口）、`execute` 首行
/// 断言参数形状、`guard` 兜底。这里做前两层；第四层（`WorkerOutputGuard`）在
/// `LocalWorkerExecutor` 收尾时做——那一层管的是「模型压根没报」。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../report_tool.dart';
import 'local_tool.dart';

/// 报告工具名。**循环与工具定义共用这一个常量**（`02` §2.5.1）。
///
/// v1.3 对外只注册新名；旧名 `legacyReportToOrchestratorToolName` 只作历史字符串。
const String reportToolName = kProgressReportToolName;

/// 报告工具所属族。手机侧 11 族里没有「报告」族——它不属于任何业务族，
/// 因此用独立族名，且**不进 [PhoneToolRegistry]**：注册表是 38 个语义工具的
/// 名字集合（`06` §6.6.4 G-3 逐项相等），多一个就红。
const String reportToolFamily = 'worker_report';

/// 报告工具的参数面（`02` §2.6.1 的三个参数，闭集）。
Map<String, Object?> reportToolParameters() => <String, Object?>{
  ...toolParams(<String, Map<String, Object?>>{
    'state': <String, Object?>{
      'type': 'string',
      'enum': <String>[
        for (final ReportState state in ReportState.values) state.wire,
      ],
      'description': '本轮结论：progress 还在跑、completed 完成、blocked 缺条件、'
          'waiting-human 要人决定、failed 失败。',
    },
    'summary': <String, Object?>{
      'type': 'string',
      'description': '唯一的内容通道。结果、阻塞点或要问的问题都写这里。',
    },
    'expects_reply': <String, Object?>{
      'type': 'boolean',
      'description': 'true 表示不等到回话就无法继续，报完结束本轮。',
    },
    // 以下三项与宿主侧同名同形状（`02` §2.5.1）：手机端少开这三项会让同一条
    // 工作线在电脑端有计划、在手机端没有，两边看到的进度对不上。
    'plan': <String, Object?>{
      'type': 'array',
      'description': '计划项列表，用来算真实进度。给了就按闭集校验，最多 50 项。',
      'items': <String, Object?>{
        'type': 'object',
        'properties': <String, Object?>{
          'id': <String, Object?>{'type': 'string'},
          'text': <String, Object?>{'type': 'string'},
          'status': <String, Object?>{
            'type': 'string',
            'enum': ReportPlanItem.statuses,
          },
        },
        'required': <String>['text', 'status'],
        'additionalProperties': false,
      },
    },
    'next': <String, Object?>{
      'type': 'string',
      'description': '下一步打算做什么（不超过 300 字符）。',
    },
    'blocker': <String, Object?>{
      'type': 'string',
      'description': '当前卡点或等待项（不超过 300 字符）。',
    },
  }, required: <String>['state', 'summary']),
  'additionalProperties': false,
};

/// 造报告工具。
///
/// `terminatesTurn = true`：模型一旦调它，本轮就该结束——继续调别的工具会让
/// 「报告已发」与「还在干活」两个事实同时成立，`02` §2.6 的四层闸正是拦这个。
LocalTool buildReportTool({void Function(WorkerReport report)? onReport}) {
  return FnLocalTool(
    spec: ToolSpec(
      name: reportToolName,
      family: reportToolFamily,
      description: '向编排者报告本轮结论。每次给出结论都要调它；'
          '没有报告的自由文本不算交付。',
      parameters: reportToolParameters(),
    ),
    terminatesTurn: true,
    handler: (Map<String, Object?> args) async {
      // 第二层闸：execute 首行断言。参数非法回稳定码，**不抛**——
      // 抛异常会打断整个 turn，而模型有能力自己改对（与 tool_api 同口径）。
      final ReportValidation validation = WorkerReportCodec.parse(args);
      if (!validation.ok) {
        return ToolResult.fail(validation.error ?? 'bad_report');
      }
      final WorkerReport report = validation.report!;
      onReport?.call(report);
      return ToolResult.ok(<String, Object?>{
        'accepted': true,
        'state': report.state.wire,
        'wakesRouter': report.wakesRouter,
        'expectsReply': report.expectsReply,
        // 回显已经收下的计划条数：模型据此知道自己报的进度真的进了账，
        // 不必再重复报一遍同样的 plan。
        if (report.plan != null) 'planItems': report.plan!.length,
      });
    },
  );
}

/// 报告工具的 schema（循环把工具列表交给模型时用；与 [buildReportTool] 同源）。
ToolSpec reportToolSpec() => ToolSpec(
  name: reportToolName,
  family: reportToolFamily,
  description: '向编排者报告本轮结论。每次给出结论都要调它；'
      '没有报告的自由文本不算交付。',
  parameters: reportToolParameters(),
);

/// 这个工具列表里有没有报告工具（`02` §2.6 的 `hasReportTool`）。
///
/// 派活前的准入检查用它：缺报告工具的预设派出去，Worker 干完活也没人知道。
bool hasReportTool(Iterable<LocalTool> tools) =>
    tools.any((LocalTool tool) =>
        kProgressReportToolNames.contains(tool.spec.name));
