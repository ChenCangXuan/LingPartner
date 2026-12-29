/// 运行态取证探针实现（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
///
/// 七条读数入口保持原语义：只报事实，不把「没连上」「没装配」折成空成功。
library;

import 'dart:io' show File;

import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:enough_mail/enough_mail.dart' show MailClient;
import 'package:flutter/foundation.dart' show kProfileMode, kReleaseMode;
import 'package:package_info_plus/package_info_plus.dart' show PackageInfo;

import '../../core/logging/app_logger.dart';
import '../../core/logging/stall_watchdog.dart';
import '../../core/platform/permission_channel.dart';
import '../../data/db/databases.dart';
import '../../data/db/db_names.dart' show PartnerDb;
import '../../data/db/routine_store.dart';
import '../../data/partner_data_layer.dart';
import '../../present/inspector_record.dart';
import '../../present/memory_inspector_scheduler.dart';
import '../../present/overlay_presence_control.dart';
import '../../present/presence_coordinator.dart';
import '../../present/routine_scheduler.dart';
import '../../remote/remote.dart'
    show RemoteSessionPort, SessionHostGatewayException, sharedSessionToolPort;
import '../../remote/session_tool_port.dart' show SessionToolPort;
import '../../router/tools/domain_ports.dart' show DomainRecord;
import '../../router/tools/host_kit_probe.dart' show HostKitSnapshot;
import '../../router/tools/routine_tools.dart' show RoutinePort;
import '../../router/tools/domain_ports.dart' show AssignmentPort;
import '../../worker/assignment_assembly.dart'
    show buildAssignmentPort, defaultWorkspaceIdFor, runtimeAppVersion;
import '../../worker/partner_workspace_store.dart'
    show PartnerWorkspaceStore, WorkspaceEntry;
import '../../worker/report_traffic_budget.dart' show reportTrafficSnapshot;
import '../../worker/host_kit_probe_impl.dart'
    show DshHostKitProbe, resolveAppVersion;
// `selectSentMailbox` 带 `@visibleForTesting`：发信归档与探针必须是同一份选择
// 逻辑（另写一份会让「探针说选它」与「归档真写它」脱钩）。唯一调用点在 debug-only
// 的探针读数里，生产路径不上这里，故就地压掉这条 lint。
// ignore: invalid_use_of_visible_for_testing_member
import '../../worker/phone/enough_mail_service.dart' show selectSentMailbox;
import '../../worker/phone/phone_worker_assembly.dart'
    show PhoneWorkerRuntime;

import './app_runtime_container.dart';
import '../bootstrap.dart';
import './prefs_watchers.dart';

/// `dshpartner.routineProbe` 的实现体（注入 `lib/devtest/` 的函数型 provider）。
///
/// ## 读数口径（任务书判据 10）
///
/// - `fired` 取调度器 `diagnostics()`：**只有真派活成功（`queued`）才 +1**，
///   被拒与缺席端口只进 `failures`。这样「`fired >= 1`」不会被失败冒充。
/// - `runCount` / `lastRunAt` / `nextOccurrenceUtc` 读那一行，不读内存。
/// - `state` 是调度器记录的最近一次派活结果（`queued` / `rejected` /
///   `no_port:T8` …）——`routines` 表没有 state 列，这是唯一来源。
/// - `advanceSeconds` 只改这一行的 `nextOccurrenceUtc`（测试数据），不改生产逻辑。
Future<Map<String, Object?>> routineProbeReading({
  required RoutinePort port,
  required RoutineStore store,
  required String personaKey,
  String? routineId,
  int? advanceSeconds,
  Map<String, Object?>? create,
}) async {
  final DateTime now = DateTime.now();
  String? id = routineId;

  if (create != null) {
    final String title = (create['title'] as String?)?.trim() ?? '';
    final String rrule = (create['rrule'] as String?)?.trim() ?? '';
    if (rrule.isEmpty) {
      return <String, Object?>{'ok': false, 'code': 'needs_rrule'};
    }
    final String text = title.isEmpty ? 'M6 取证例行' : title;
    // 落点必须在契约枚举内（`lib/router/tools/routine_tools.dart::kRoutineTargets`）：
    // 这条 debug 通道绕过了工具层校验，写枚举外的值会造出生产路径造不出来的行。
    final DomainRecord created = await port.create(
      title: text,
      prompt: text,
      rrule: rrule,
      target: 'this_session',
      enabled: true,
    );
    id = created['routineId']?.toString();
    AppLogger.instance.i('例行探针建例行 id=${id ?? '-'}', tag: LogTag.router);
  }

  if (id == null) {
    // 缺省取最近一条（`listPage` 按创建时刻倒序，新的在前）。
    final List<RoutineRow> recent = await store.listPage(
      personaKey: personaKey,
      activeOnly: true,
      limit: 1,
    );
    id = recent.isEmpty ? null : recent.first.id;
  }

  if (advanceSeconds != null && id != null) {
    final DateTime at = now.add(Duration(seconds: advanceSeconds));
    await store.updateNextOccurrence(id: id, nextUtc: at);
    AppLogger.instance.i(
      '例行探针拨动 id=$id -> $at',
      tag: LogTag.router,
    );
  }

  final RoutineRow? row = id == null ? null : await store.findById(id);
  final int due = (await store.dueBefore(
    personaKey: personaKey,
    nowUtc: now,
  )).length;
  final int routines = (await store.listPage(
    personaKey: personaKey,
    activeOnly: true,
    limit: 100,
  )).length;
  // 批 W2-1：调度器按人格分桶后 `shared` 在多桶下为 null，
  // 所以取证读数必须按本次探针的人格键取。
  final Map<String, Object?> diagnostics =
      RoutineScheduler.forPersona(personaKey)?.diagnostics() ??
      const <String, Object?>{};

  return <String, Object?>{
    'routines': routines,
    'due': due,
    'fired': diagnostics['fired'] ?? 0,
    'ticks': diagnostics['ticks'] ?? 0,
    'failures': diagnostics['failures'] ?? 0,
    'nextOccurrenceUtc': row?.nextOccurrenceUtc,
    'state': diagnostics['lastState'],
    'lastRunAt': row?.lastRunAt,
    'runCount': row?.runCount ?? 0,
    'routineId': id,
  };
}

Future<Map<String, Object?>> inspectorProbeReading({
  required MemoryInspectorScheduler scheduler,
  required InspectorRecordStore records,
  required String personaKey,
  required String command,
  String? scope,
  DateTime Function()? now,
}) async {
  final DateTime Function() clock = now ?? DateTime.now;
  final DateTime at = clock();
  final InspectorScope todayScope = MemoryInspectorScheduler.scopeFor(at);
  final String todayKey = inspectorDateKey(at);
  final InspectorRecord? last = scheduler.lastRecord;
  final String? lastPath = last == null
      ? null
      : records.relativeRecordPath(personaKey, last.dateKey, last.scope);

  if (command == 'status') {
    return <String, Object?>{
      'running': scheduler.isRunning,
      'started': scheduler.isStarted,
      'disposed': scheduler.isDisposed,
      'today': todayKey,
      'today_scope': todayScope.wire,
      'today_record_exists': await records.exists(
        personaKey,
        todayKey,
        todayScope,
      ),
      'last_date': last?.dateKey,
      'last_scope': last?.scope.wire,
      'last_verdict': last?.verdict.wire,
      'last_checks': last?.checks.length,
      'last_reported': last?.reportedTotal,
      'last_repaired': last?.repairedTotal,
      // 与 repaired 分列：repaired 是「报了几条」，mutated 是「真写盘几条」。
      // 只报 repaired 会让只记账的档位看起来像动过盘。
      'last_mutated': last?.mutatedTotal,
      'last_record_path': lastPath,
    };
  }
  if (command != 'run') {
    return <String, Object?>{'ok': false, 'code': 'unknown_command'};
  }
  InspectorScope? requested;
  final String wanted = scope?.trim() ?? '';
  if (wanted.isNotEmpty) {
    requested = InspectorScope.tryParse(wanted);
    if (requested == null) {
      return <String, Object?>{'ok': false, 'code': 'unknown_scope'};
    }
  }
  final InspectorScope target = requested ?? todayScope;
  final bool ran = await scheduler.runNow(scope: target);
  final InspectorRecord? round = scheduler.lastRecord;
  return <String, Object?>{
    'ran': ran,
    'scope': target.wire,
    'date': todayKey,
    'verdict': round?.verdict.wire,
    'checks': round?.checks.length,
    'reported': round?.reportedTotal,
    'repaired': round?.repairedTotal,
    'mutated': round?.mutatedTotal,
    'record_path': round == null
        ? null
        : records.relativeRecordPath(personaKey, round.dateKey, round.scope),
  };
}

Future<Map<String, Object?>> hostKitProbeReading({
  required DshClient? client,
}) async {
  final String appVersion = resolveAppVersion(runtimeAppVersion);
  final Map<String, Object?> unavailable = <String, Object?>{
    'ok': false,
    'code': 'probe_unavailable',
    'state': 'unknown',
    'appVersion': appVersion,
  };
  if (client == null) return unavailable;
  final HostKitSnapshot? snapshot = await DshHostKitProbe(
    client,
    appVersion: runtimeAppVersion,
  ).read();
  if (snapshot == null) return unavailable;
  return <String, Object?>{
    'ok': true,
    'appVersion': appVersion,
    ...snapshot.toJson(),
  };
}

/// 会话族三工具探针的实现（`dshpartner.sessionProbe` 的读数来源；T10 已移除 `delete_session`）。
///
/// 通道用进程级单例 `sharedSessionToolPort`：与伙伴会话页、Router 会话族端口是
/// 同一个实例，归档集合的探测与回执才一致。
///
/// 稳定码原样透出：`capability_lost:session_archive_state` 表示「归档集合读
/// 不到」（不是空列表），`no_port:T10` 表示未连宿主，两者都不许在这里抹平。
Future<Map<String, Object?>> sessionProbeReading(
  String command, {
  String? scope,
  int? limit,
  String? sessionId,
  String? confirmTitle,
  int? maxMessages,
}) async {
  final SessionToolPort port = sharedSessionToolPort(
    () => AppRuntimeContainer.instance.remoteSessionPort,
  );
  final String id = (sessionId ?? '').trim();
  final String rawTitle = (confirmTitle ?? '').trim();
  final String title = rawTitle.isEmpty ? 'probe' : rawTitle;
  try {
    switch (command) {
      case 'list':
        return <String, Object?>{
          'ok': true,
          ...await port.listSessions(
            scope: (scope ?? 'active').trim(),
            limit: limit ?? 10,
          ),
        };
      case 'read':
        if (id.isEmpty) {
          return const <String, Object?>{
            'ok': false,
            'code': 'bad_argument',
            'detail': 'sessionId',
          };
        }
        final Map<String, Object?>? page = await port.readSession(
          id,
          fromSeq: 0,
          maxMessages: maxMessages ?? 5,
          includeToolResults: false,
        );
        if (page == null) {
          // 会话不存在与空会话不是一回事：`found=false` 如实报。
          return <String, Object?>{
            'ok': true,
            'found': false,
            'sessionId': id,
          };
        }
        return <String, Object?>{
          'ok': true,
          'found': true,
          ...page,
        };
      case 'archive':
        if (id.isEmpty) {
          return const <String, Object?>{
            'ok': false,
            'code': 'bad_argument',
            'detail': 'sessionId',
          };
        }
        return <String, Object?>{
          'ok': true,
          ...await port.archiveSession(id, confirmTitle: title),
        };
      default:
        return const <String, Object?>{
          'ok': false,
          'code': 'unknown_command',
        };
    }
  } on SessionHostGatewayException catch (error) {
    // 稳定码原样透出；detail 只放机器子标（如 confirmTitle）或类型名，
    // 不放异常正文与会话标题。
    return <String, Object?>{
      'ok': false,
      'code': error.code,
      'detail': error.detail ?? error.runtimeType.toString(),
    };
  }
}

/// 邮箱链路探针的实现（`dshpartner.mailProbe` 的读数来源，批 E2）。
///
/// 三条命令都走真实链路，不另写判定：
/// - `account` 只读 `PhoneWorkerRuntime.accounts`（生产是 `PrefsMailAccountStore`）
///   的落库结果，授权码只报**存在性**。
/// - `folders` 用 `enough_mail` 建连后把真实 `Mailbox` 列表交给
///   `selectSentMailbox`——与发信归档同一份选择逻辑，所以 `sentPath` 就是归档
///   那一步真的会写入的文件夹。
/// - `send` 调 `registry.invoke('mail_send', …)`，与 Router 派活走同一个
///   `PhoneToolRegistry` 实例（含限流与收件人闸），读数原样透出。
///
/// 稳定码原样透出：`runtime_not_ready` 表示装配未完成，`no_account` 表示没有
/// 默认账号，`no_password` 表示账号没存授权码——三者都不许折成空成功。
Future<Map<String, Object?>> mailProbeReading(
  String command, {
  String? to,
  String? subject,
  String? body,
}) async {
  final PhoneWorkerRuntime? runtime = PhoneWorkerRuntime.current;
  if (runtime == null) {
    return <String, Object?>{'ok': false, 'code': 'runtime_not_ready'};
  }
  final account = await runtime.accounts.defaultAccount();
  if (account == null) {
    return <String, Object?>{'ok': false, 'code': 'no_account'};
  }
  final String? password = await runtime.accounts.password(account.accountId);
  final bool hasPassword = (password ?? '').isNotEmpty;
  final Map<String, Object?> base = <String, Object?>{
    'accountId': account.accountId,
    'email': account.email,
    'incomingHost': account.incomingHost,
    'incomingPort': account.incomingPort,
    'sentFolder': account.sentFolder,
    'hasPassword': hasPassword,
  };
  if (command == 'account') {
    return <String, Object?>{'ok': true, ...base};
  }
  if (command == 'send') {
    final String recipient = (to ?? '').trim();
    final String subjectText = (subject ?? '').trim();
    final String bodyText = (body ?? '').trim();
    if (recipient.isEmpty || subjectText.isEmpty || bodyText.isEmpty) {
      return <String, Object?>{
        'ok': false,
        'code': 'bad_argument',
        'detail': 'to/subject/body',
        ...base,
      };
    }
    final List<String> addresses = recipient
        .split(RegExp(r'[,;]'))
        .map((String item) => item.trim())
        .where((String item) => item.isNotEmpty)
        .toList();
    // cc / bcc 必须显式给空数组：`mail_send` 的 schema 把它们标成可选，
    // 但 `_addresses` 走 `ToolArgs.needList` 在键缺席时抛 missing_argument:cc
    //（真链路实测，已作为新债上报，不在本批修改范围内）。
    final result = await runtime.registry.invoke('mail_send', <String, Object?>{
      'to': addresses,
      'cc': <String>[],
      'bcc': <String>[],
      'subject': subjectText,
      'body': bodyText,
    });
    final Map<String, Object?>? payload = result.payload;
    return <String, Object?>{
      'ok': true,
      ...base,
      'toolOk': result.ok,
      'toolError': result.error,
      'state': payload?['state'],
      'archiveFailure': payload?['archiveFailure'],
      'archived': payload?['archived'],
      'messageId': payload?['messageId'],
      'declineReason': payload?['declineReason'],
      'waitedMs': payload?['waitedMs'],
      'toolResult': result.toJson(),
    };
  }
  if (command != 'folders') {
    return <String, Object?>{'ok': false, 'code': 'unknown_command'};
  }
  if (!hasPassword) {
    return <String, Object?>{'ok': false, 'code': 'no_password', ...base};
  }
  final MailClient client = MailClient(account.toMailAccount(password!));
  try {
    await client.connect(timeout: const Duration(seconds: 30));
    final boxes = await client.listMailboxes();
    // 同一份选择逻辑（`@visibleForTesting`）：探针说选它，归档那一步就写它。
    // import 与这里两处都要压 lint——分析器按「引用点」逐处报，只压 import 不够。
    // ignore: invalid_use_of_visible_for_testing_member
    final sent = selectSentMailbox(boxes, account.sentFolder);
    return <String, Object?>{
      'ok': true,
      ...base,
      'folders': <Map<String, Object?>>[
        for (final box in boxes)
          <String, Object?>{
            'path': box.path,
            'name': box.name,
            'delimiter': box.pathSeparator,
            'flags': <String>[
              for (final flag in box.flags)
                '$flag'.replaceFirst('MailboxFlag.', ''),
            ],
          },
      ],
      'sentPath': sent?.path,
      'sentPathSource': sent == null ? 'none' : 'selectSentMailbox',
    };
  } on Object catch (error) {
    // 只报类型名：异常文本可能带服务器原文与邮箱地址。
    return <String, Object?>{
      'ok': false,
      'code': 'folders_failed',
      'detail': error.runtimeType.toString(),
      ...base,
    };
  } finally {
    try {
      await client.disconnect();
    } on Object {
      // 断开失败不影响读数（与 `_withClient` 的 finally 同款处理）。
    }
  }
}

/// 派活链路取证（`dshpartner.assignmentProbe` 的读数来源）。
///
/// ## 为什么需要
///
/// 「伙伴能不能把活派到电脑上」这件事在界面上只有一个气泡：成功是一条状态条，
/// 失败是同一行变成「失败」。中间真正要判的四步——建会话带没带工作区、投递
/// 有没有被宿主拒、被拒的稳定码是什么、失败码落没落库——都在库里和日志里，
/// 界面读不到，也不该为了取证改界面。
///
/// 2026-11-30 那四次派活投递失败就卡在这里：当时只记了异常类型名
/// （`DshRemoteException`），宿主返回的 `workspace/not-found` 被抹掉了，查了
/// 一整天才从宿主注册表反推出「手机端把哨兵串当工作区 id 递过去」这条真因。
///
/// ## 命令与返回
///
/// - `workspaces`：登记表里该人格的区（`key` / `engineWorkspaceId` / `isDefault`），
///   只报有没有真身份串，不含路径正文。
/// - `create`：**真派一次活**（`kind=remote`），返回 `createAssignment` 的原始
///   结论。`_dispatchLater` 是不 await 的（RW-7 判据本体），所以这里接着按
///   `inspect` 轮询等投递落定。
/// - `inspect`：读一行派活记录（`dispatchFailureCode` / `activity` / `hostId` /
///   `workspaceId` / `recentDeliveries`），失败码是这条通道的**主读数**。
///
/// ## 失败语义
///
/// 未装配数据层返回 `runtime_not_ready`；远程端口缺席返回 `no_remote`（这与
/// 「派活失败」是两回事，不许混）；缺参数返回 `bad_argument`；派活本身的稳定码
/// 原样透出，不在这里改写。
Future<Map<String, Object?>> assignmentProbeReading(
  String command, {
  String? title,
  String? description,
  String? instructions,
  String? workspace,
  String? assignmentId,
  String? model,
  String? effort,
  String personaKey = 'dafeiyu',
  int? settleMs,
}) async {
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  if (layer == null) {
    return <String, Object?>{'ok': false, 'code': 'runtime_not_ready'};
  }
  final PartnerWorkspaceStore workspaces = PartnerWorkspaceStore(
    db: layer.partnerDatabase,
  );
  if (command == 'workspaces') {
    final List<WorkspaceEntry> rows = await workspaces.listFor(personaKey);
    return <String, Object?>{
      'ok': true,
      'count': rows.length,
      'defaultEngineWorkspaceId': defaultWorkspaceIdFor(personaKey),
      'rows': <Map<String, Object?>>[
        for (final WorkspaceEntry row in rows)
          <String, Object?>{
            'key': row.key,
            'engineWorkspaceId': row.engineWorkspaceId,
            'isDefault': row.isDefault,
            'backendKind': row.backendKind,
            'hostId': row.hostId,
          },
      ],
    };
  }
  final DshClient? client = AppRuntimeContainer.instance.remoteSessionPort?.client;
  if (client == null) {
    return <String, Object?>{'ok': false, 'code': 'no_remote'};
  }
  final AssignmentPort port = buildAssignmentPort(
    layer,
    personaKey: personaKey,
    clientProvider: () => AppRuntimeContainer.instance.remoteSessionPort?.client,
    activeHostIdProvider: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.activeHostId,
    remoteStateChangesProvider: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.stateChanges,
  );
  if (command == 'inspect') {
    final String id = (assignmentId ?? '').trim();
    if (id.isEmpty) {
      return const <String, Object?>{
        'ok': false,
        'code': 'bad_argument',
        'detail': 'assignmentId',
      };
    }
    final DomainRecord? record = await port.inspectAssignment(id);
    if (record == null) {
      return <String, Object?>{'ok': true, 'found': false, 'assignmentId': id};
    }
    return <String, Object?>{'ok': true, 'found': true, ...record};
  }
  if (command != 'create') {
    return <String, Object?>{'ok': false, 'code': 'unknown_command'};
  }
  final String titleText = (title ?? '').trim();
  final String descriptionText = (description ?? '').trim();
  if (titleText.isEmpty || descriptionText.isEmpty) {
    return const <String, Object?>{
      'ok': false,
      'code': 'bad_argument',
      'detail': 'title/description',
    };
  }
  final String workspaceText = (workspace ?? '').trim();
  final DomainRecord created = await port.createAssignment(
    title: titleText,
    description: descriptionText,
    instructions: (instructions ?? '').trim().isEmpty
        ? null
        : instructions!.trim(),
    // 缺省走远程：这条通道存在的理由就是验远程投递（本地 Worker 由
    // `dshpartner.phoneWorker` 覆盖）。
    kind: 'remote',
    workspace: workspaceText.isEmpty ? null : workspaceText,
    // 模型与档位原样透传：宿主默认模型若走 agy 后端，工具桥默认关闭，派发
    // 会话会拿不到 DSH 工具（报告发不出来）。这条通道要能对照两种模型。
    model: (model ?? '').trim().isEmpty ? null : model!.trim(),
    effort: (effort ?? '').trim().isEmpty ? null : effort!.trim(),
  );
  final String createdId = (created['assignmentId'] ?? '').toString();
  if (createdId.isEmpty) {
    return <String, Object?>{'ok': true, 'created': created};
  }
  // `_dispatchLater` 不 await（RW-7 判据本体），失败码要等它落库。按
  // `settleMs` 有界轮询：给 0 就只读一次，不假装「立刻就有结论」。
  final int waitMs = settleMs ?? 6000;
  final DateTime deadline = DateTime.now().add(Duration(milliseconds: waitMs));
  DomainRecord? settled;
  while (true) {
    settled = await port.inspectAssignment(createdId);
    final Object? failure = settled?['dispatchFailureCode'];
    final Object? activity = settled?['activity'];
    if (failure != null) break;
    if (activity == 'working' || activity == 'idle') break;
    if (!DateTime.now().isBefore(deadline)) break;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  return <String, Object?>{
    'ok': true,
    'created': created,
    'settled': settled,
    'settleMs': waitMs,
  };
}

/// 采集非隐私运行态诊断快照，写入上传日志压缩包的 `diag/runtime_snapshot.json`。
///
/// 禁止执行阻塞式数据库查询或读取用户文本/宿主域名：DB 仅检查文件与 WAL 字节数，
/// 权限查询逐项带 2 秒超时，确保在主线程卡顿或 SQLite 锁竞争现场也能即时产出。
Future<Map<String, Object?>> buildRuntimeDiagnosticSnapshot() async {
  String appVersion = 'unknown';
  String buildNumber = 'unknown';
  try {
    final PackageInfo info = await PackageInfo.fromPlatform().timeout(
      const Duration(seconds: 2),
    );
    appVersion = info.version;
    buildNumber = info.buildNumber;
  } catch (_) {
    // 平台通道不可用时不阻断诊断快照生成。
  }

  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final Map<String, Object?> dbStats = <String, Object?>{};
  if (layer != null) {
    for (final PartnerDb db in PartnerDb.values) {
      try {
        final File dbFile = dbFileFor(layer.filesDir, db);
        final File walFile = File('${dbFile.path}-wal');
        final File shmFile = File('${dbFile.path}-shm');
        dbStats[db.suffix] = <String, Object?>{
          'exists': dbFile.existsSync(),
          'bytes': dbFile.existsSync() ? dbFile.lengthSync() : 0,
          'walBytes': walFile.existsSync() ? walFile.lengthSync() : 0,
          'shmBytes': shmFile.existsSync() ? shmFile.lengthSync() : 0,
        };
      } catch (error) {
        dbStats[db.suffix] = <String, Object?>{
          'errorType': error.runtimeType.toString(),
        };
      }
    }
  }

  final RemoteSessionPort? port =
      AppRuntimeContainer.instance.remoteSessionPort;
  final PresenceCoordinator? presence =
      AppRuntimeContainer.instance.presenceCoordinator;
  final OverlayPresenceState overlayState = overlayPresenceController.value;
  final Map<String, Object?> overlayPresenceSnapshot = <String, Object?>{
    ...overlayState.toMap(),
    'blocksBubbles': overlayPresenceController.blocksBubbles,
    'fullPageVisible': presence?.fullPageVisible ?? false,
    'quickOverlayVisible': presence?.quickOverlayVisible ?? false,
    'innerRouteCovered': AppRuntimeContainer.instance.innerRouteCovered,
    'userHidden': presence?.userHidden ?? false,
    'unreadCount': presence?.unreadCount ?? 0,
  };
  final PermissionChannel permissions = PermissionChannel();
  final Map<String, String> permissionSnapshot = <String, String>{
    'notifications': await probePermissionGrant(
      permissions.notificationsEnabled,
    ),
    'overlay': await probePermissionGrant(permissions.overlayPermission),
    'exactAlarm': await probePermissionGrant(permissions.exactAlarmPermission),
    'notificationListener': await probePermissionGrant(
      permissions.notificationListenerEnabled,
    ),
    'batteryExempt': await probePermissionGrant(permissions.batteryExempt),
    'accessibility': await probePermissionGrant(
      permissions.accessibilityService,
    ),
  };

  return <String, Object?>{
    'generatedAt': DateTime.now().toIso8601String(),
    'buildMode': kReleaseMode
        ? 'release'
        : (kProfileMode ? 'profile' : 'debug'),
    'appVersion': appVersion,
    'buildNumber': buildNumber,
    'logger': <String, Object?>{
      'logDirPath': AppLogger.instance.logDirPath,
      'isPublic': AppLogger.instance.storage.isPublic,
      'isFallback': AppLogger.instance.storage.isFallback,
      'isAvailable': AppLogger.instance.storage.isAvailable,
      'capturePolicy': AppLogCapturePolicyState.current.name,
      'recentErrorCount': AppLogger.instance.recentErrorCount,
      'lastErrorAt': AppLogger.instance.lastErrorAt?.toIso8601String(),
      'breadcrumbs': AppLogger.instance.recentBreadcrumbs(limit: 40),
    },
    'isolateWatchdog': StallWatchdog.instance.snapshot(),
    'subsystems': <String, Object?>{
      'dataLayerReady': layer != null,
      'obsDbOpened': AppRuntimeContainer.instance.obsStoreHandle != null,
      'phoneWorkerReady': phoneWorkerRuntime != null,
      'reminderServiceReady':
          AppRuntimeContainer.instance.reminderService != null,
      'presenceReady':
          AppRuntimeContainer.instance.presenceCoordinator != null,
      'observationReady':
          AppRuntimeContainer.instance.observationRuntime != null,
      'observerAttached': hostSessionObserverInstance != null,
      'devTestRunning': devTestServer != null,
    },
    'remoteHost': port == null
        ? const <String, Object?>{'configured': false}
        : <String, Object?>{
            'configured': true,
            'state': port.state.name,
            'isHostConnected': port.isHostConnected,
            'hasClient': port.client != null,
            'lastErrorKind': port.lastError?.kind.name,
            'lastErrorCode': port.lastError?.code,
            // 历史下载的缓存/合并/字节上限计数（B 源头）。
            'historyTraffic': port.historyTrafficSnapshot(),
            // 补洞闸的缺口判定与计数（C 源头）。
            'historyRepair': port.historyRepairSnapshot(),
          },
    // 报告回收链的流量计数（A 源头）：每条链一段，只有计数。
    // 判读口径：`downloadedBytes` 不再随时间线性增长 = 偷跑流量已止。
    'reportFeeds': reportTrafficSnapshot(),
    'overlayPresence': overlayPresenceSnapshot,
    'databases': dbStats,
    'permissions': permissionSnapshot,
  };
}

Future<String> probePermissionGrant(
  Future<PermissionGrant> Function() call,
) async {
  try {
    final PermissionGrant grant = await call().timeout(
      const Duration(seconds: 2),
    );
    return grant.name;
  } catch (_) {
    return 'unavailable';
  }
}
