/// T10 会话管理（契约 docs/spec/06-工具面.md §6.2.3）。
///
/// 三件工具分两组：只读的 list_all_sessions（会话摘要列表）与 read_session
/// （消息窗口，单次物理上限 10 条且强制不含工具原始输出），以及写入的 archive_session（可回退）。
/// 不可逆的 delete_session 已从伙伴工具面物理移除（仅保留本机注册表本地清理能力）。
///
/// 两条纪律写死在这里，不许下面的实现各自发挥：
///
/// 1. 摘要不算读过（W3）：列表只给摘要，不进已读集合；只有 read_session
///    读到消息窗口，才算「读过这场会话」。
/// 2. 改动前必须先读（W1）：归档前先过 guardWrite，未读就回
///    must-read-first 并附未读 id——模型由此知道该先读哪一场。
///
/// 端口为什么定义在本文件：会话面是远程宿主的能力，不是伙伴四库；真实实现
/// 要包宿主的会话接口，而那份实现不属于工具层（Router 不碰传输层）。本波
/// 只落抽象与缺席实现，生产态因此是 no_port:T10——诚实失败，好过假成功。
library;

import 'dart:convert';

import '../../data/db/databases.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// T10 会话管理端口（契约 docs/spec/06-工具面.md §6.2.3 四张表的取数面）。
///
/// 只用 [DomainRecord] 表达返回，不引任何传输层类型：工具结果要直接进模型
/// 上下文，行对象与 RPC 结构体都不该出现在这里。
abstract class SessionPort {
  /// 会话列表。[scope] 是闭集 active|archived|all，[cursor] 是不透明串（A5）。
  Future<DomainRecord> listSessions({
    required String scope,
    required int limit,
    String? cursor,
  });

  /// 读一场会话的消息窗口。返回 null 表示会话不存在（不是空会话）。
  Future<DomainRecord?> readSession(
    String sessionId, {
    required int fromSeq,
    required int maxMessages,
    required bool includeToolResults,
  });

  /// 归档（active → archived）。confirmTitle 的逐字校验在实现侧做。
  Future<DomainRecord> archiveSession(
    String sessionId, {
    required String confirmTitle,
  });
}

/// 未接端口时的缺席实现：三个方法一律抛 no_port:T10。
class AbsentSessionPort implements SessionPort {
  const AbsentSessionPort();

  Never _absent() => throw const DomainFailure('no_port:T10');

  @override
  Future<DomainRecord> listSessions({
    required String scope,
    required int limit,
    String? cursor,
  }) =>
      _absent();

  @override
  Future<DomainRecord?> readSession(
    String sessionId, {
    required int fromSeq,
    required int maxMessages,
    required bool includeToolResults,
  }) =>
      _absent();

  @override
  Future<DomainRecord> archiveSession(
    String sessionId, {
    required String confirmTitle,
  }) =>
      _absent();
}

/// 会话域的已读桶名（[ReadLedger] 的 domain 是自由字符串）。
///
/// 不并进 ReadDomains：那个文件不在本波白名单；而桶名必须与任务 / 记录分桶，
/// 否则「读过任务 ses_1」会豁免「删除会话 ses_1」——两条是不同对象。
abstract final class SessionReadDomain {
  static const String session = 'session';
}

/// T10 的三个工具名（稳定，改名即破坏历史 transcript 的兼容性；delete_session 已物理移除）。
abstract final class SessionToolNames {
  static const String listAll = 'list_all_sessions';
  static const String read = 'read_session';
  static const String archive = 'archive_session';
}

/// `read_session` 单次物理读取上限（防拉爆 Router 上下文）。
const int kReadSessionMaxMessagesCap = 10;

/// list_all_sessions 的 scope 闭集（§6.2.3 表）。
const List<String> kSessionScopes = <String>['active', 'archived', 'all'];

/// 会话 id 长度上限（§6.2.3 表）。
const int kSessionIdMaxLength = 64;

/// 会话 id 允许的字符集（§6.2.3 表）。
final RegExp _sessionIdPattern = RegExp(r'^[A-Za-z0-9._:-]+$');

/// 运行态与待答数的**同步**取值口（契约 `02` §2.8.6 的七键里三键的来源）。
///
/// ## 为什么是同步窄接口，而不是直接读库或注入异步网关
///
/// 镜像表**没有 `running` 列**（`HostSessionMirrorRow` 只有 activity / observedAt
/// 等），运行态只存在于观察器的内存快照里；而 `RouterAssembler.assemble` 的工厂
/// 是同步的，注入异步网关做不到。所以这里只认一个同步取值口，由装配层把它接到
/// `lib/worker/host_session_view.dart` 的实现上（观察器快照 + 审批桥待答条数）。
///
/// 三个方法都**只读**，且**没观测到就如实返回 null / false / 0**——不许现算。
abstract interface class HostSessionViewSource {
  /// 该会话此刻是否在跑；没观测到返回 null（不是 false）。
  bool? runningOf(String sessionId);

  /// 该会话自己已停、但还有未闭合子会话时为 true（§2.8.6 ②）。
  bool waitingChildrenOf(String sessionId);

  /// 该会话自身的待答条数（没有桥就是 0）。
  int pendingAsksCountOf(String sessionId);
}

/// 构建 T10 族。
///
/// [mirrorStore] 是只读镜像与工作线视图来源。传 null 时 `list_all_sessions`
/// 退回纯宿主摘要，不附工作线与镜像补全字段。
List<RouterTool> buildSessionTools({
  required SessionPort port,
  required ReadLedger ledger,
  HostSessionMirrorStore? mirrorStore,
  /// 观察器与审批桥的同步取值口；省略时 `running` 给 null、
  /// `waitingChildren` 给 false、`pendingAsksCountOf` 给 0（没观测到就是没观测到）。
  HostSessionViewSource? hostSessionView,
}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: SessionToolNames.listAll,
          family: RouterToolFamilies.session,
          description: '列远程电脑端（DSH 宿主）会话摘要（按最近活跃时间倒序；active | archived | all，默认 active）。'
              '只读；要查看某场电脑会话里的具体消息用 read_session，'
              '要向某场已有电脑会话直接发消息可直接把它的 sessionId 传给 send_assignment_request。'
              '摘要不计入已读集合，归档前必须先 read_session。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'scope': <String, Object?>{
                'type': 'string',
                'enum': kSessionScopes,
                'description': '会话状态：active | archived | all，默认 active',
              },
              'limit': param('integer', '条数上限 1–100，默认 20'),
              'cursor': param('string', '上一页的 nextCursor（不透明串，原样回传）'),
            },
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String scope =
              ToolArgs.optEnum(args, 'scope', kSessionScopes, 'active')!;
          final int limit = _boundedInt(
            args,
            'limit',
            min: 1,
            max: 100,
            fallback: 20,
          );
          // 摘要列表不 markRead（W3）：看到标题不等于读过内容。
          final DomainRecord page = await port.listSessions(
            scope: scope,
            limit: limit,
            cursor: ToolArgs.optString(args, 'cursor'),
          );
          return ToolResult.ok(
            await _withMirrorView(page, mirrorStore, hostSessionView),
          );
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: SessionToolNames.read,
          family: RouterToolFamilies.session,
          description: '读一场会话的消息窗口（fromSeq 起最多 10 条，强制不含工具结果正文）。只读；'
              '读到即计入已读集合，是 archive_session 的前置。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'sessionId': param(
                'string',
                '会话 id（非空，长度 ≤$kSessionIdMaxLength，字符集 [A-Za-z0-9._:-]）',
              ),
              'fromSeq': param('integer', '起始序号 ≥0，默认 0'),
              'maxMessages': param(
                'integer',
                '本次最多几条 1–$kReadSessionMaxMessagesCap，默认 $kReadSessionMaxMessagesCap（超出自动封顶为 $kReadSessionMaxMessagesCap）',
              ),
              'includeToolResults': param(
                'boolean',
                '已固定关闭（恒为 false，不返回工具结果正文）',
              ),
            },
            required: const <String>['sessionId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String sessionId = _needSessionId(args);
          final int fromSeq = _boundedInt(args, 'fromSeq', min: 0, fallback: 0);
          final int requestedMax = _boundedInt(
            args,
            'maxMessages',
            min: 1,
            fallback: kReadSessionMaxMessagesCap,
          );
          final int maxMessages = requestedMax > kReadSessionMaxMessagesCap
              ? kReadSessionMaxMessagesCap
              : requestedMax;
          final DomainRecord? page = await port.readSession(
            sessionId,
            fromSeq: fromSeq,
            maxMessages: maxMessages,
            includeToolResults: false,
          );
          if (page == null) {
            // 会话不存在与「这场活在手机上跑、电脑端没有它」不是一回事。
            // 只补原因字段，**不改 not_found:session 这个失败码**——既有调用方
            // 按失败码分支，改码会打破它们。
            final Map<String, Object?> reason = await _explainSessionNotFound(
              sessionId,
              mirrorStore,
            );
            return ToolResult.softFail('not_found:session', reason);
          }
          // 读到消息窗口才算「读过这场会话」（W1；对比列表的 W3）。
          ledger.markRead(SessionReadDomain.session, sessionId);
          return ToolResult.ok(page);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: SessionToolNames.archive,
          family: RouterToolFamilies.session,
          description: '归档一场会话（active → archived）。写操作，必须先 read_session。'
              'confirmTitle 要逐字等于会话当前标题——这一步把「归档错会话」挡在模型侧。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'sessionId': param(
                'string',
                '会话 id（非空，长度 ≤$kSessionIdMaxLength，字符集 [A-Za-z0-9._:-]）',
              ),
              'confirmTitle': param('string', '会话当前标题，逐字相等才执行'),
            },
            required: const <String>['sessionId', 'confirmTitle'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String sessionId = _needSessionId(args);
          // 工具层只保证非空；「逐字等于宿主给的标题」只有端口读得到，校验在那边做。
          final String confirmTitle =
              ToolArgs.needStringNamed(args, 'confirmTitle', 'confirmTitle');
          final WriteContext context = WriteContext(
            domain: SessionReadDomain.session,
            targetIds: <String>[sessionId],
            ledger: ledger,
          );
          final ToolResult? refusal =
              guardWrite(context: context, ids: <String>[sessionId]);
          if (refusal != null) return refusal;
          final DomainRecord archived = await port.archiveSession(
            sessionId,
            confirmTitle: confirmTitle,
          );
          return ToolResult.ok(<String, Object?>{
            'sessionId': archived['sessionId'] ?? sessionId,
            'state': 'archived',
            'archivedAt': archived['archivedAt'],
          });
        },
      ),
    ];

/// `read_session` 拿到 `not_found:session` 时，把「为什么没有」说清楚。
///
/// 宿主侧对「会话不存在」只回一个码，`read_session` 原先也原样转成
/// `not_found:session`。于是伙伴面对同一个失败码，分不清是编号写错、
/// 这条活在手机上跑、派活时会话压根没建起来、还是换壳后还指着旧号——
/// 只能靠猜。这里按工作线账本把这几种情况分开，**只补原因，不改失败码**。
///
/// 查不到工作线行时返回 `查无此行`：那才是真正的「编号用错了」。
Future<Map<String, Object?>> _explainSessionNotFound(
  String sessionId,
  HostSessionMirrorStore? mirrorStore,
) async {
  const Map<String, Object?> unknown = <String, Object?>{
    'reason': 'unknown-session',
    'hint': '电脑端不知道这个会话 id。请核对编号，或用 list_all_sessions 查看现有会话。',
  };
  if (mirrorStore == null) return unknown;
  WorkerAssignmentRow? row;
  try {
    row = (await mirrorStore.rowsBySessionIds(<String>[sessionId]))[sessionId];
  } on Object {
    // 读账本失败不该把「读不到原文」升级成另一个错误：照旧报查无此行。
    return unknown;
  }
  if (row == null) return unknown;
  final String assignmentId = row.id;
  if (row.kind == 'local') {
    return <String, Object?>{
      'reason': 'local-workline',
      'assignmentId': assignmentId,
      'hint':
          '这条活在手机上执行，电脑端从来没有这场会话，所以读不到原文。'
          '要看进展请用 inspect_assignment（工作线 $assignmentId）。',
    };
  }
  final String failure = (row.dispatchFailureCode ?? '').trim();
  if (failure.isNotEmpty) {
    return <String, Object?>{
      'reason': 'dispatch-failed',
      'assignmentId': assignmentId,
      'dispatchFailureCode': failure,
      'hint': '这条活的派发没成功（$failure），电脑端的会话可能从未建起来。'
          '请先处理派发失败，再重派。',
    };
  }
  final String handedOff = (row.handedOffToSessionId ?? '').trim();
  if (handedOff.isNotEmpty && handedOff != row.sessionId) {
    return <String, Object?>{
      'reason': 'handed-off',
      'assignmentId': assignmentId,
      'sessionId': handedOff,
      'hint': '这条活换过壳，当前会话 id 是 $handedOff；旧号读不到属正常。',
    };
  }
  return <String, Object?>{
    'reason': 'remote-session-gone',
    'assignmentId': assignmentId,
    'sessionId': row.sessionId,
    'hint': '这条活是远程派活，但电脑端已经找不到它对应的会话了'
        '（可能被删除，或宿主重装后身份变了）。请用 inspect_assignment 确认状态后重派。',
  };
}

/// 给 `list_all_sessions` 的每一行补上镜像与工作线只读视图。
///
/// 每一列的事实来源（没有来源就给 null，绝不现算冒充已观测）：
/// - `assignmentId`：工作线行 `id`，无行 → null
/// - `lastSummary`：工作线行 `latestReportSummary`，无行 → null
/// - `dispatchedParentId`：镜像行 `dispatchedParentId`，无镜像行 → null
/// - `rootSessionId` / `hierarchyDepth` / `subagentSummary`：镜像行对应字段
/// - `running`：观察器内存快照，没观测到 → null
/// - `waitingChildren`：观察器内存快照，没观测到 → false
/// - `pendingAsksCount`：该会话自身的待答条数，无桥 → 0
Future<DomainRecord> _withMirrorView(
  DomainRecord page,
  HostSessionMirrorStore? mirrorStore, [
  HostSessionViewSource? hostSessionView,
]) async {
  if (mirrorStore == null) return page;
  final Object? rawRows = page['sessions'];
  if (rawRows is! List) return page;

  final List<String> sessionIds = <String>[];
  for (final Object? row in rawRows) {
    if (row is! Map) continue;
    final Object? id = row['sessionId'];
    if (id is String && id.trim().isNotEmpty) {
      sessionIds.add(id.trim());
    }
  }

  // 三次批量查库替代逐行 2N 查询，同时拼装每个根会话名下的派发子任务摘要（上限 8 条）。
  final Map<String, WorkerAssignmentRow> assignmentsBySession =
      await mirrorStore.rowsBySessionIds(sessionIds);
  final Map<String, HostSessionMirrorRow> mirrorsBySession =
      await mirrorStore.mirrorsByIds(sessionIds);
  final Map<String, List<HostSessionMirrorRow>> childrenByRoot =
      await mirrorStore.childrenByRootIds(sessionIds);

  final List<Object?> rows = <Object?>[];
  for (final Object? row in rawRows) {
    if (row is! Map) {
      rows.add(row);
      continue;
    }
    final DomainRecord copy = <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in row.entries)
        if (entry.key is String) entry.key! as String: entry.value,
    };
    final Object? id = copy['sessionId'];
    if (id is String && id.isNotEmpty) {
      final WorkerAssignmentRow? line = assignmentsBySession[id];
      final HostSessionMirrorRow? mirror = mirrorsBySession[id];
      final List<HostSessionMirrorRow> children =
          childrenByRoot[id] ?? const <HostSessionMirrorRow>[];
      copy['assignmentId'] = line?.id;
      copy['lastSummary'] = line?.latestReportSummary;
      copy['dispatchedParentId'] = mirror?.dispatchedParentId;
      copy['rootSessionId'] = mirror?.rootSessionId;
      copy['hierarchyDepth'] = mirror?.hierarchyDepth;
      copy['subagentSummary'] = _decodeSubagentSummary(mirror?.subagentSummaryJson);
      copy['running'] = hostSessionView?.runningOf(id);
      copy['waitingChildren'] = hostSessionView?.waitingChildrenOf(id) ?? false;
      copy['pendingAsksCount'] = hostSessionView?.pendingAsksCountOf(id) ?? 0;
      copy['children'] = <Map<String, Object?>>[
        for (final HostSessionMirrorRow child in children.take(8))
          <String, Object?>{
            'sessionId': child.sessionId,
            'title': child.title,
            'activity': child.activity,
            'lastStopReason': child.lastStopReason,
            'running': hostSessionView?.runningOf(child.sessionId),
          },
      ];
      copy['totalChildCount'] = children.length;
    } else {
      copy['assignmentId'] = null;
      copy['lastSummary'] = null;
      copy['dispatchedParentId'] = null;
      copy['running'] = null;
      copy['waitingChildren'] = false;
      copy['rootSessionId'] = null;
      copy['hierarchyDepth'] = null;
      copy['subagentSummary'] = null;
      copy['pendingAsksCount'] = 0;
      copy['children'] = const <Map<String, Object?>>[];
      copy['totalChildCount'] = 0;
    }
    rows.add(copy);
  }

  return <String, Object?>{...page, 'sessions': rows};
}

/// 镜像里的子代理摘要是 JSON 文本；解不出就如实给 null，不编造列表。
Object? _decodeSubagentSummary(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    final Object? decoded = jsonDecode(raw);
    return decoded is List ? decoded : null;
  } catch (_) {
    return null;
  }
}

/// 取会话 id：非空、长度上限与字符集都在工具层先挡一道（§6.2.3 的约束列）。
String _needSessionId(Map<String, Object?> args) {
  final String value =
      ToolArgs.needStringNamed(args, 'sessionId', 'sessionId');
  if (value.length > kSessionIdMaxLength ||
      !_sessionIdPattern.hasMatch(value)) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'sessionId');
  }
  return value;
}

/// 有界整数：越界一律 bad_argument，不夹取。
///
/// 夹取会把「模型传了 1000 条」悄悄改成 100 条，模型以为拿到全部——那比报错
/// 更糟：它会把截断后的结果当成完整事实汇报给用户。
int _boundedInt(
  Map<String, Object?> args,
  String name, {
  required int min,
  int? max,
  required int fallback,
}) {
  final int? raw = ToolArgs.optInt(args, name);
  if (raw == null) return fallback;
  final bool tooSmall = raw < min;
  final bool tooLarge = max != null && raw > max;
  if (tooSmall || tooLarge) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      max == null ? '$name(需 ≥$min)' : '$name(需 $min–$max)',
    );
  }
  return raw;
}