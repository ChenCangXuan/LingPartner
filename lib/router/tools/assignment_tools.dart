/// T8 派活控制器（契约 `02` §2.2.2B T8、§2.5.1、§2.5.5、§2.6.3、§2.7；
/// `06` §6.2 T8 参数表）。
///
/// **本文件定义 T8 派活域 9 条控制工具（叠加 `answer_host_question` 构成 T8 全部 10 条工具）**：
/// Router 在 Dart 里，它们是壳侧函数，经 wire RPC 或本机运行时驱动 Worker（§2.5.5）。
/// 隔离靠的是「工具面上只有这几个名字」——没有 `subagent`、没有 `bash`，
/// 想起会话只能走 `create_assignment`（§2.5.3 的落地形式）。
///
/// 关键约束：
/// 1. 投递意图只有两个：`next_step`（默认，插进它正在做的工作）与 `next_turn`
///    （显式排队等这一整轮）。旧的 `context_update` 仍可传，但**一律按 `next_step`
///    处理**，不再有任何「降级成排队」的路径（2026-12-11 裁定）。
/// 2. 回执按**真实落点**分三档（插进去了 / 降级排队并说明原因 / 没投出去），
///    由发送后读一次会话投影核实，不按意图或判活推断（§2.8.4）。
/// 3. 全双工架构已物理移除阻塞式等待，改由后台事件与节点唤醒驱动。
/// 4. `create_assignment` 同步建账、异步建会话，**不等 Worker 出结果**（§2.7.2、RW-7）。
///    连长度上限一起校验（title ≤80、description ≤600）。
library;

import 'dart:async';

import 'package:dshpartner/bootstrap/edition_ports.dart';
import '../../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceFile;
import '../input_ref.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

const Object _kTurnDispatchedAssignmentsZoneKey =
    #dshpartnerTurnDispatchedAssignments;
const Object _kTurnAssignmentCancellationKey =
    #dshpartnerAssignmentCancellation;
const Object _kSubmittedWorkspaceFilesKey = #dshpartnerSubmittedWorkspaceFiles;
const Object _kInputRefKey = #dshpartnerInputRef;
const Object _kInputRefAmbiguousKey = #dshpartnerInputRefAmbiguous;

/// 壳侧本次提交的附件批次，不经工具参数、历史或会话级暂存推断。
typedef SubmittedWorkspaceFiles = ({
  String sessionId,
  List<PendingWorkspaceFile> files,
});

SubmittedWorkspaceFiles? get currentSubmittedWorkspaceFiles =>
    (Zone.current[_kSubmittedWorkspaceFilesKey]
            as SubmittedWorkspaceFiles Function()?)
        ?.call();

InputRef? get currentAssignmentInputRef =>
    Zone.current[_kInputRefKey] as InputRef?;

/// 合并轮里存在多个独立原话，不能挑第一条或最后一条充当来源。
bool get currentAssignmentInputAmbiguous =>
    Zone.current[_kInputRefAmbiguousKey] == true;

/// 只替换当前工具可见的材料，不重置本轮取消信号和已派出的工作。
Future<ToolResult> runWithInputFiles(
  SubmittedWorkspaceFiles submission,
  Future<ToolResult> Function() invoke,
) => runZoned(
  invoke,
  zoneValues: {_kSubmittedWorkspaceFilesKey: () => submission},
);

/// 后台轮次没有用户提交批次，不能借用同时打开的会话暂存。
bool get inAssignmentTurn =>
    Zone.current[_kTurnDispatchedAssignmentsZoneKey] != null;

/// 真实对话的停止信号，只用于还没有提交的新派活；工具参数不能提供它。
bool Function()? get currentAssignmentCommitCancellation =>
    Zone.current[_kTurnAssignmentCancellationKey] as bool Function()?;

/// 在单次 RouterTurn 作用域内跟踪本轮新建成功的工作线 ID 集合（同轮防盲等门禁）。
Future<T> runWithTurnDispatchedAssignments<T>(
  Future<T> Function() action, {
  bool Function()? isCancelled,
  SubmittedWorkspaceFiles Function()? submittedWorkspaceFiles,
  InputRef? inputRef,
  bool inputRefAmbiguous = false,
}) {
  final Set<String> dispatched = <String>{};
  return runZoned<Future<T>>(
    action,
    zoneValues: <Object?, Object?>{
      _kTurnDispatchedAssignmentsZoneKey: dispatched,
      _kTurnAssignmentCancellationKey: isCancelled,
      _kSubmittedWorkspaceFilesKey: submittedWorkspaceFiles,
      _kInputRefKey: inputRef,
      _kInputRefAmbiguousKey: inputRefAmbiguous,
    },
  );
}

abstract final class AssignmentToolNames {
  static const String create = 'create_assignment';
  static const String sendRequest = 'send_assignment_request';
  static const String promote = 'promote_queued_message';
  static const String stop = 'stop_assignment';
  static const String stopAll = 'stop_all_assignments';
  static const String list = 'list_assignments';
  static const String inspect = 'inspect_assignment';
  static const String review = 'review_assignment';
  static const String archive = 'archive_assignment';
}

/// 派活类型闭集（契约 `02` §2.4.1 的参数表）：`local` 手机 Worker、`remote` 远程 Worker。
const List<String> kAssignmentKinds = <String>['local', 'remote'];

/// 两种请求意图（§2.8）。缺省 `next_step`——运行中收到追加消息，意图几乎一定是
/// 立即纠正方向或补信息，排队只在「不着急、必须等整轮」时才显式选。
///
/// 旧值 `context_update` 仍可解析（端口层归一成 `next_step`），但不再出现在
/// 工具面清单里：留着它只会让模型以为存在第三种行为。
const List<String> kAssignmentIntents = <String>['next_step', 'next_turn'];

/// 意图 → wire 投递模式（§2.5.5 的映射表，只有 queue|steer 可达）。
const Map<String, String> kAssignmentIntentToMode = <String, String>{
  'next_step': 'steer',
  'next_turn': 'queue',
};

/// 意图入参的历史别名：一律归一成现行两档，**不出现在工具面清单里**。
///
/// 兼容三种来源：旧 schema 的下划线写法、wire 连字符写法、历史驼峰写法。
/// 它们现在全部等价于 `next_step`——历史上第三种意图（`context_update`）
/// 在运行中会被硬降级成排队，2026-12-11 起这条降级路径已整体删除。
const Map<String, String> kAssignmentIntentAliases = <String, String>{
  'context_update': 'next_step',
  'context-update': 'next_step',
  'contextOnly': 'next_step',
  'contextonly': 'next_step',
  'intervene': 'next_step',
  'next-step': 'next_step',
  'nextTurn': 'next_turn',
  'next-turn': 'next_turn',
};

/// 验收决策闭集（`reject` 兼容归一化为 `rework`）。
const List<String> kAssignmentReviewDecisions = <String>[
  'approve',
  'rework',
  'reject',
];

/// 构建 T8 族（不含单独装配的 `answer_host_question`）。
///
/// [turnDispatchedIds] 供无 `RouterService` 包装的定向单测显式传入同轮集合；
/// 生产路径优先读取 [runWithTurnDispatchedAssignments] 绑定的单轮 Zone 集合。
List<RouterTool> buildAssignmentTools({
  required AssignmentPort port,
  Set<String>? turnDispatchedIds,
}) {
  final logGuidance = EditionPorts.personal
      ? '用户明确要求上传日志时用 kind=local，按手机设置上传并回报结果。'
      : '本版日志仅保存在手机上，用户可在「设置 → 日志与更新」查看。';
  Set<String>? activeTurnDispatched() =>
      (Zone.current[_kTurnDispatchedAssignmentsZoneKey] as Set<String>?) ??
      turnDispatchedIds;
  return <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.create,
          family: RouterToolFamilies.assignment,
          description: '派一个 Worker 在后台异步执行。同步建账、立即返回，不等结果。\n'
              '两端真实能力边界：\n'
              '- kind=local：手机本地任务（应用内邮箱查发、只读短信与通知、通知/事件自动化规则、'
              '只读相册与文字识别 OCR、3 个授权目录只读文本文件、无障碍读屏点击与打开应用、'
              '应用使用时长与 Shizuku 状态、计算与时间换算、软件配置、'
              '把用户本轮随消息发来的附件存入资料库并挂到用户点名的那篇笔记）。'
              '即使未连接电脑也可独立执行。待办、提醒、例行任务与备忘记录由你自身工具直接处理，不要派发给 Worker。'
              '$logGuidance\n'
              '- kind=remote：电脑远程任务（代码工程、终端命令、仓库分析、桌面软件或桌面文件操作、复杂文档解析等，缺省）。\n'
              '返回 outcome：created | reused | dispatch_failed | key-busy | host_workspace_mismatch | '
              'workspace_unresolved | workspace_ambiguous | model_not_found | model_ambiguous。'
              '当 outcome=dispatch_failed 或携带 dispatchFailureCode 时代表本次并未派通，必须如实告知用户卡点，不得假装已安排。'
              '工作区或模型匹配不上/有歧义时同步返回 bad_argument 与 candidates 候选清单，不建工作线行；遇到模型问题请先调 list_worker_models 核对精确模型 ID。'
              'created 或 reused 只代表已建账。pendingAttachments 是首派所需图片和文件，'
              '上传不全或指定模型不能使用时不会发指令，先查实际投递再答复，结果不明时勿重派。'
              'kind=local 时同一批附件也绑给这条本机任务：要用它们就派本机任务，让 Worker 调 material_save（按本轮序号）存入资料库，'
              '再把 libraryId 交给 note_attach_material 挂到用户点名的那篇笔记。笔记先用记录工具查清，同名时列标题让用户选，不猜。'
              '宿主配套包不配套时同步返回 outcome=dispatch_failed 与 dispatchFailureCode：host_kit_missing | '
              'host_kit_restart_required | host_kit_incompatible:<required>:<found> | '
              'host_kit_broken:<preset>（不建工作线行）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'title': param('string', '短名，≤80 字符'),
              'description': param('string', '这条工作线要做什么、交付什么，≤600 字符'),
              'instructions': param('string', '随首条消息投给 Worker 的具体指令'),
              'kind': param('string', 'local(手机 Worker，处理手机本机能力，离线可用) | remote(电脑远程 Worker，缺省)'),
              'model': param(
                'string',
                '显式指定模型（建议先调 list_worker_models 核对电脑端最新精确 ID）。'
                '远程派活建账前会先核对电脑模型目录：不存在或重名时直接拒派并返回 '
                'bad_argument:model_not_found / bad_argument:model_ambiguous 及 candidates 候选清单；'
                '唯一后缀命中时自动归一化为规范 ID。',
              ),
              'effort': param(
                'string',
                '推理档位，必须与 model 一起给（只给 effort 会被拒）。与 model 在'
                '同一次 session/selectModel 里送达，但分开记：不在该模型的档位清单里'
                '时不发请求、直接记未生效。用 inspect_assignment 的 effortApplied 查'
                '真实结果（false=请求了没生效，null=没请求过）',
              ),
              'continuityKey': param('string', '续用同一个 Worker 的别名（§2.9）'),
              'workspace': param(
                'string',
                '仅 kind=remote 生效：目标电脑工作区，可给引擎工作区 id、区名或磁盘路径'
                '（Windows 斜杠与盘符大小写不敏感）。省略时取已配置默认，'
                '用户明确不挂项目时传空字符串。指定目标失效时请核对，不能改成空字符串。'
                'kind=local（手机本地 Worker，如本机任务）无工作区概念，无需且不应传此参数',
              ),
              'host': param('string', '派活目标宿主；缺省取当前活跃连接的宿主'),
              'linkedTaskId': param('string', '可选：关联的待办任务 id，验收通过时联动勾销'),
              'noteId': param(
                'string',
                '仅 kind=local 有意义：用户点名要把资料挂上去的那篇笔记 id。'
                '由记录工具先查清并唯一确定；同名多篇时先问用户，不要猜。'
                '给了之后本机 Worker 的 note_attach_material 只能挂这一篇。',
              ),
            },
            required: const <String>['title', 'description'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String title = ToolArgs.needStringNamed(args, 'title', 'title');
          final String description =
              ToolArgs.needStringNamed(args, 'description', 'description');
          if (title.length > 80) {
            return ToolResult.fail(
              'bad_argument:title(≤80 字符，本次 ${title.length})',
            );
          }
          if (description.length > 600) {
            return ToolResult.fail(
              'bad_argument:description(≤600 字符，本次 ${description.length})',
            );
          }
          final String? key = ToolArgs.optString(args, 'continuityKey');
          if (key != null && key.trim().isEmpty) {
            return const ToolResult.fail('bad_argument:continuityKey 给了空值');
          }
          final String kind =
              ToolArgs.optEnum(args, 'kind', kAssignmentKinds, 'remote')!;
          final String? model = ToolArgs.optString(args, 'model');
          if (model != null && model.trim().isEmpty) {
            return const ToolResult.fail('bad_argument:model 给了空值');
          }
          final String? effort = ToolArgs.optString(args, 'effort');
          if (effort != null && effort.trim().isEmpty) {
            return const ToolResult.fail('bad_argument:effort 给了空值');
          }
          if (effort != null && model == null) {
            return const ToolResult.fail('bad_argument:effort 必须和 model 一起给');
          }
          final InputBoundAssignmentPort? inputPort = switch (port) {
            final InputBoundAssignmentPort value => value,
            _ => null,
          };
          final DomainRecord result = inputPort != null
              ? await inputPort.createAssignmentWithInput(
                  title: title,
                  description: description,
                  inputRef: currentAssignmentInputRef,
                  instructions: ToolArgs.optString(args, 'instructions'),
                  kind: kind,
                  model: model,
                  effort: effort,
                  continuityKey: key,
                  workspace: args['workspace'] == ''
                      ? ''
                      : ToolArgs.optString(args, 'workspace'),
                  host: ToolArgs.optString(args, 'host'),
                  linkedTaskId: ToolArgs.optString(args, 'linkedTaskId'),
                  noteId: ToolArgs.optString(args, 'noteId'),
                  now: ToolArgs.optIso(args, 'now'),
                )
              : await port.createAssignment(
                  title: title,
                  description: description,
                  instructions: ToolArgs.optString(args, 'instructions'),
                  kind: kind,
                  model: model,
                  effort: effort,
                  continuityKey: key,
                  // optString 会吞掉显式空串，它在首派中表示有意不使用项目。
                  workspace: args['workspace'] == ''
                      ? ''
                      : ToolArgs.optString(args, 'workspace'),
                  host: ToolArgs.optString(args, 'host'),
                  linkedTaskId: ToolArgs.optString(args, 'linkedTaskId'),
                  noteId: ToolArgs.optString(args, 'noteId'),
                  now: ToolArgs.optIso(args, 'now'),
                );
          final String outcome = (result['outcome'] as String?) ?? '';
          if (outcome == 'workspace_unresolved' ||
              outcome == 'workspace_ambiguous' ||
              outcome == 'model_not_found' ||
              outcome == 'model_ambiguous') {
            return ToolResult.softFail('bad_argument:$outcome', result);
          }
          final String? assignmentId = result['assignmentId'] as String?;
          if ((outcome == 'created' || outcome == 'reused') &&
              result['dispatchFailureCode'] == null &&
              assignmentId != null &&
              assignmentId.trim().isNotEmpty) {
            activeTurnDispatched()?.add(assignmentId.trim());
          }
          return ToolResult.ok(result);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.sendRequest,
          family: RouterToolFamilies.assignment,
          description: '给已有 Worker 工作线或电脑端已有 DSH 会话投一条消息。'
              '既可传工作线 assignmentId（wa-...），也可直接传 list_all_sessions 查到的电脑端 sessionId，'
              '把消息直接发进那场电脑会话。'
              '**wa- 开头的工作线编号必须精确命中账本**：查不到就返回 assignment-not-found，'
              '不会退化成「当成会话编号投出去」。该回执带 candidates（最接近的几条，'
              '每条含 assignmentId 与对应 sessionId），挑对了直接用它重投即可。'
              '对已结束（completed/failed/stopped）的工作线发消息时会自动原地重开续办并递增 reopenCount。'
              'intent 只有两档：next_step（默认，插进它正在做的工作，下一次工具调用后生效）| '
              'next_turn（显式排队，等它把这一整轮做完）。旧写法 context_update 仍接受，但按 next_step 处理。'
              '返回的 outcome 是发完之后读一次会话投影核实出来的**真实落点**，不是我们请求了什么：\n'
              '- steered：已插进它正在做的工作；\n'
              '- queued-next-turn：排在它这一整轮之后；若你请求的是插队却被排到这里，会带 degraded:true 与 '
              'degradationReason=host-deferred（宿主在取消或收尾边界把这条改投了下一轮）；\n'
              '- started-new-turn：它当时没在跑，这条把它叫起来了；\n'
              '- accept-uncertain：两条队列和会话事件里都找不到这条消息，可能进了也可能没进，不得自动重投；\n'
              '- not-delivered：没投出去（手机本机工作线没有接收中途消息的通道），已落待办，重开这条工作线后需重新发送；\n'
              '- session-not-found / host-unreachable：没投出去（电脑端没这个会话 / 没连上电脑端）；\n'
              '- assignment-not-found：你给的 wa- 工作线编号账本里没有，见 candidates。\n'
              'verified=false 表示投影读不到，只能按请求模式与判活推断——此时 note 会明说「没法确认是否已经插进去」，'
              '不要对用户断言已经插队成功。note 是可直接转述给人看的一句话。\n'
              '已知边界（照实说，不要当成功）：① 目标空闲或刚被原地重开时没有「当前轮」可插，宿主会开新轮；'
              '② 正处在取消/中止边界时宿主会把唤醒输入改投下一轮（queued-next-turn + host-deferred）；'
              '③ 当前步是一条还没结束的长命令时，插队只能等这一步结束才生效，不是立即（等待上限=当前步剩余时间）；'
              '④ 回合已进入收尾且最终答复已发出时，插队会让它续一步（可能「答完又动手」），需要避免时用 next_turn；'
              '⑤ 本机（kind=local）工作线一律 not-delivered；'
              '⑥ 宿主在每步开始前拒绝该步（路由/沙箱拦截）时，已被取走的消息可能不落地，壳侧无法感知——'
              '回执只承诺「已进队列」，不承诺「模型已读到」。\n'
              '用户本轮发送的图片/文件附件会自动上传到电脑工作区（.dsh-uploads/），返回中的 uploadedAttachments 会列出已上传文件名与路径。'
              '若旧工作线因 host-unreachable 从未在电脑端建会话，会返回 session-not-found，'
              '先 stop_assignment 清理再重新 create_assignment。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'assignmentId': param(
                'string',
                '工作线 id（wa-...，须精确命中账本）或电脑端已有会话的 sessionId（由 list_all_sessions 查得）',
              ),
              'text': param('string', '正文'),
              'intent': param(
                'string',
                '${kAssignmentIntents.join(' | ')}（缺省 next_step；context_update 等旧写法按 next_step 处理）',
              ),
            },
            required: const <String>['assignmentId', 'text'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String rawIntent = ToolArgs.optString(args, 'intent')?.trim() ?? '';
          // 缺省 next_step：运行中的追加消息默认插队（2026-12-11 默认反转）。
          final String intent = rawIntent.isEmpty
              ? 'next_step'
              : (kAssignmentIntentAliases[rawIntent] ?? rawIntent);
          if (!kAssignmentIntents.contains(intent)) {
            throw ArgumentErrorLite(
              ToolErrorCodes.badArgument,
              'intent(可选 ${kAssignmentIntents.join('|')})',
            );
          }
          final String requestedMode = kAssignmentIntentToMode[intent]!;
          // 忽略任何外部传入的裸 requestId，由传输前置层统一锁定 dshp:partner:<assignmentId>: 前缀。
          final DomainRecord result = await port.sendAssignmentRequest(
            assignmentId:
                ToolArgs.needStringNamed(args, 'assignmentId', 'assignmentId'),
            text: ToolArgs.needStringNamed(args, 'text', 'text'),
            intent: intent,
          );
          if (result['reason'] == 'attachment-incomplete') {
            return ToolResult.softFail('attachment-incomplete', result);
          }
          // 降级只认端口核实出来的事实：意图本身不是降级标志（旧实现把
          // context_update 当降级，连空闲投递都被标成 degradedTo:queue）。
          final bool degraded = result['degraded'] == true;
          return ToolResult.ok(<String, Object?>{
            ...result,
            'intent': intent,
            'requestedMode': requestedMode,
            if (degraded) 'degradedTo': 'queue',
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.promote,
          family: RouterToolFamilies.assignment,
          description: '把一条已经排在「下一轮」的消息提升为插队，让它下一次工具调用后就生效。'
              '用在：你发了 next_turn、或上一条回执是 queued-next-turn 之后，发现这条其实很急。'
              '只对电脑端会话有效；手机本机工作线没有宿主队列，回 nothing-queued。'
              '返回 outcome 闭集：promoted（已挪到插队队列，verified 说明是否回读投影核实过）| '
              'nothing-queued（队列里没有可提升的）| steer-unavailable（轮次已结束或条目已被取走）| '
              'not-found（宿主收件箱里找不到这条）| host-unreachable（没连电脑端或读不到会话状态）。'
              '只承诺「已从排队挪到插队队列」，不承诺「模型已读到」：宿主在每步开始前拒绝该步时，'
              '已被取走的消息可能不落地，壳侧无法感知。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'assignmentId': param(
                'string',
                '工作线 id（wa-...）或电脑端已有会话的 sessionId',
              ),
              'requestId': param(
                'string',
                '可选：要提升的那条消息的 requestId（send_assignment_request 返回里的 requestId）',
              ),
              'itemId': param(
                'string',
                '可选：宿主收件箱条目 id；与 requestId 二选一，都不给则提升该会话排队里的第一条',
              ),
            },
            required: const <String>['assignmentId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final DomainRecord result = await port.promoteQueuedMessage(
            assignmentId:
                ToolArgs.needStringNamed(args, 'assignmentId', 'assignmentId'),
            requestId: ToolArgs.optString(args, 'requestId'),
            itemId: ToolArgs.optString(args, 'itemId'),
          );
          return ToolResult.ok(result);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.stop,
          family: RouterToolFamilies.assignment,
          description: '停一个 Worker（§2.13.1 六步顺序不可换；不杀引擎，保留 inbox）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'assignmentId': param('string', '工作线 id'),
            },
            required: const <String>['assignmentId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final DomainRecord result = await port.stopAssignment(
            ToolArgs.needStringNamed(args, 'assignmentId', 'assignmentId'),
          );
          return ToolResult.ok(result);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.stopAll,
          family: RouterToolFamilies.assignment,
          description: '一键急停：中止当前全部在途的本机与远程工作线，并立即清空所有待触发的超时唤醒定时器。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'reason': param('string', '可选：停止原因说明'),
              'includeLocal': param('boolean', '是否包含手机本机工作线，默认 true'),
              'includeRemote': param('boolean', '是否包含电脑远程工作线，默认 true'),
              'scope': param('string', '可选快捷范围：all | local | remote'),
            },
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String? scope = ToolArgs.optString(args, 'scope')?.trim();
          bool includeLocal = ToolArgs.optBool(args, 'includeLocal', true);
          bool includeRemote = ToolArgs.optBool(args, 'includeRemote', true);
          if (scope == 'local') {
            includeLocal = true;
            includeRemote = false;
          } else if (scope == 'remote') {
            includeLocal = false;
            includeRemote = true;
          } else if (scope != null && scope.isNotEmpty && scope != 'all') {
            return ToolResult.fail('bad_argument:scope($scope)');
          }
          final DomainRecord result = await port.stopAllAssignments(
            reason: ToolArgs.optString(args, 'reason'),
            includeLocal: includeLocal,
            includeRemote: includeRemote,
          );
          return ToolResult.ok(result);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.list,
          family: RouterToolFamilies.assignment,
          description: '列出工作线（可按 activity 过滤；归档默认不含）。只读。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'activity': param('string', 'working | idle | error | needs_repair'),
              'includeArchived': param('boolean', '是否含已归档'),
            },
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final List<DomainRecord> rows = await port.listAssignments(
            activity: ToolArgs.optString(args, 'activity'),
            includeArchived: ToolArgs.optBool(args, 'includeArchived', false),
            now: ToolArgs.optIso(args, 'now'),
          );
          return ToolResult.ok(<String, Object?>{
            'assignments': rows,
            'count': rows.length,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.inspect,
          family: RouterToolFamilies.assignment,
          description: '查一条工作线的事实（状态、活目标板、成果凭证、验收态、最新报告、会话 id）。只读。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'assignmentId': param('string', '工作线 id'),
            },
            required: const <String>['assignmentId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id =
              ToolArgs.needStringNamed(args, 'assignmentId', 'assignmentId');
          if (activeTurnDispatched()?.contains(id) == true) {
            return ToolResult.ok(<String, Object?>{
              'status': 'just_dispatched_async',
              'assignmentId': id,
              'hint': '任务刚在后台异步启动，当前轮尚无结果；请先直接回应用户，完成后系统会自动唤醒汇报',
            });
          }
          final DomainRecord? row = await port.inspectAssignment(id);
          if (row == null) {
            return ToolResult.fail('${ToolErrorCodes.notFound}:assignment($id)');
          }
          return ToolResult.ok(row);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.review,
          family: RouterToolFamilies.assignment,
          description: '对工作线成果执行验收：approve 标记验收通过（有关联待办任务时自动联动完成）；'
              'rework/reject 附带修改意见原地重开该工作线继续返工。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'assignmentId': param('string', '工作线 id（兼容 assignment_id）'),
              'decision': param(
                'string',
                'approve(通过) | rework(打回重做，兼容 reject)',
              ),
              'feedback': param('string', '打回重做时的修改意见（decision=rework/reject 时必填）'),
            },
            required: const <String>['assignmentId', 'decision'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String? rawId = ToolArgs.optString(args, 'assignmentId') ??
              ToolArgs.optString(args, 'assignment_id');
          if (rawId == null || rawId.trim().isEmpty) {
            return const ToolResult.fail('bad_argument:assignmentId');
          }
          final String decision = ToolArgs.needEnum(
            args,
            'decision',
            kAssignmentReviewDecisions,
          );
          final String normalizedDecision =
              decision == 'reject' ? 'rework' : decision;
          final String? feedback = ToolArgs.optString(args, 'feedback');
          if (normalizedDecision == 'rework' &&
              (feedback == null || feedback.trim().isEmpty)) {
            return const ToolResult.fail(
              'bad_argument:feedback(打回重做必须附带具体修改意见)',
            );
          }
          final DomainRecord result = await port.reviewAssignment(
            assignmentId: rawId.trim(),
            decision: normalizedDecision,
            feedback: feedback?.trim(),
          );
          final String outcome = (result['outcome'] as String?) ?? '';
          final delivery = result['delivery'];
          if (delivery is Map && delivery['reason'] == 'attachment-incomplete') {
            return ToolResult.softFail('attachment-incomplete', result);
          }
          if (outcome == 'not-found') {
            return ToolResult.fail(
              '${ToolErrorCodes.notFound}:assignment(${rawId.trim()})',
            );
          }
          return ToolResult.ok(result);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: AssignmentToolNames.archive,
          family: RouterToolFamilies.assignment,
          description: '归档一条工作线（§2.13.3 六步；归档不杀引擎、不删事实）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'assignmentId': param('string', '工作线 id'),
            },
            required: const <String>['assignmentId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final DomainRecord result = await port.archiveAssignment(
            ToolArgs.needStringNamed(args, 'assignmentId', 'assignmentId'),
          );
          return ToolResult.ok(result);
        },
      ),
    ];
}
