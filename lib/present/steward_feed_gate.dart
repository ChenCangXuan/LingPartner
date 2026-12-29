/// 报告回收链的管家闸门与未投递区间记账（方案 2134 A2）。
///
/// ## 为什么单独成文件
///
/// [ReportInboxFeed] 本身就是一条长链路：drain、排序、去重、加急、来源与状态
/// 闭包、富摘要，任何一个环节都够写满一屏。A2 把「投不投」这一层再压进来之后，
/// 光判定与记账就又多出七八十行，整文件顶穿了生产代码的单文件上限。
///
/// 这里收的**只有判定与记账两件事**，且都是纯逻辑：不持有 Timer、不碰收件箱、
/// 不知道回收链有几条。回收链只负责在合适的时机喊一次。
///
/// ## 三条硬口径
///
/// - **没装判据就是放行，不是判定失败**：装配点没接 [StewardDecision] 闭包
///   （只有单测会这样）时返回 null，调用方照旧投递。
/// - **装了判据却判不了一律 fail-closed**：归属为空、判据抛异常都算。
///   修前这两种情况返回 null 按放行处理，等于「判据坏了就全放行」——最该
///   闭嘴的时候最吵，而且绕过了在场过滤。
/// - **不投的每一条都要留痕**：报告一旦越过回收游标就再也不会被 drain 到，
///   记不进区间就等于永久失声，所以记不了也要计数并写一行日志。
library;

import '../app/runtime/steward/steward_decision.dart';
import '../core/logging/app_logger.dart';
import '../remote/host_link.dart' show hostErrorCodeOf;
import '../worker/mission_board/mission_ack_sync.dart';
import '../worker/report_ingest.dart';
import 'steward_undelivered_ledger.dart';

/// 问一次管家判据：这条报告这一刻该走哪个出口。
///
/// **没装判据**（[gate] 为 null）返回 null，按放行处理：那不是「判定异常」，
/// 是这条链根本没接判据（只有单测会这样；生产两个装配点都接了）。
///
/// **装了判据却判不了**一律 fail-closed，返回 [StewardDecision.boardOnly]：
/// 归属为空、判据抛异常都算。不投的后果由调用方记账（未投递区间）兜住，不会丢。
StewardDecision? resolveStewardVerdict({
  required StewardDecision Function(String sessionId, {required bool terminal})?
  gate,
  required IngestResult result,
  required bool terminal,
}) {
  if (gate == null) return null;
  final String owner = (result.ownerSessionId ?? '').trim();
  if (owner.isEmpty) return StewardDecision.boardOnly;
  try {
    return gate(owner, terminal: terminal);
  } catch (error) {
    AppLogger.instance.w(
      '管家判定抛异常，按不投递处理（fail-closed） session=$owner '
      '${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
      tag: LogTag.router,
    );
    return StewardDecision.boardOnly;
  }
}

/// 把一条「这一刻不投」的报告记进未投递区间（两个整数，落既有 KV）。
///
/// 记不了（拿不到会话与 seq，或装配点没接账本）也必须留痕：这一条已经越过
/// 回收游标，从此不会再被 drain 到，静默丢掉就是永久失声。
///
/// 返回是否真记进了区间：只有真记账才算「这一条有着落」，[onUnaccounted]
/// 由调用方负责计数与提示，本函数不改调用方的计数器。
Future<bool> accountUndelivered({
  required StewardUndeliveredReplay? replay,
  required IngestResult result,
  required bool terminal,
  required StewardDecision verdict,
  void Function()? onUnaccounted,
}) async {
  final ({String sessionId, int seq})? parsed =
      MissionControlSyncCoordinator.parseSessionAndSeq(result.entryId);
  if (parsed == null || replay == null) {
    onUnaccounted?.call();
    AppLogger.instance.w(
      '未投递报告记不进区间（已越过回收游标，不会再被扫到） '
      'entry=${result.entryId} verdict=${verdict.wire} terminal=$terminal',
      tag: LogTag.router,
    );
    return false;
  }
  final bool accounted = await replay.account(
    sessionId: parsed.sessionId,
    seq: parsed.seq,
    terminal: terminal,
    verdict: verdict.wire,
  );
  if (!accounted) onUnaccounted?.call();
  return accounted;
}

/// 补读一拍：已转 C 态的会话按未投递区间从库补读、重算富摘要入箱。
///
/// 返回本拍补读入箱的条数（算进回收链那一拍的返回值：它们同样是「这一拍投
/// 进去的」）。失败不阻断回收链：补读是「晚一点说」，不是「这一拍必须说」。
Future<int> replayUndelivered(StewardUndeliveredReplay? replay) async {
  if (replay == null) return 0;
  try {
    return await replay.run();
  } catch (error) {
    AppLogger.instance.w(
      '未投递区间补读失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
      tag: LogTag.router,
    );
    return 0;
  }
}
