/// 断网重连的分层压缩（`02` §2.12.3，v1.3-W4）。
///
/// 本文件是**纯函数、零 IO**：不读时钟、不读库、不碰网络，时间与数据一律由调用方
/// 传进来。所以 import 只有三个真源，多一个都不加：
/// - `report_ingest.dart`：`IngestResult` 的形状；
/// - `model_client.dart`：`RouterModelClient` / `ModelRequest` / `ModelException`；
/// - `event_batch.dart`：`truncateHeadTail`（与第二层收口同一把 runes 尺子）。
library;

import 'dart:async';

import '../router/event_batch.dart';
import '../router/model_client.dart';
import '../worker/report_ingest.dart';

/// 终态四态（`02` §2.6.1 五态里除 `progress` 外的四个）。
///
/// 写字面量而不引 `ReportState`：白名单只给三个 import，而 `ReportState` 在
/// `report_tool.dart` 且未被 `report_ingest.dart` 转出。字面量的真源仍是
/// `ReportState.wire`，将来改态两处一起改。
const Set<String> _kTerminalStateWires = <String>{
  'completed',
  'blocked',
  'waiting-human',
  'failed',
};

/// 失败态 wire（只有它算「已确认失败」，要置顶）。
const String _kFailedStateWire = 'failed';

/// 根会话与 own 会话都推不出来时的兜底桶名。
const String _kUnknownRoot = 'unknown';

/// 单条摘要的行内上限（与 `ReportInboxFeed::_richSummaryMaxChars` 同量级）。
const int _kReconnectDigestLineMaxChars = 400;

/// 量「未截断全文」时用的无限上限：`renderReconnectDigestLayer1` 一定按上限收口，
/// 想判「是不是超了 2800」只能先要一份不设限的渲染。
const int _kUnboundedChars = 1 << 20;

/// 原报时间缺失时的占位时刻（只用于排序与 `latestReportedAt` 的非空约束）。
final DateTime _kUnknownAt = DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true);

/// 断连判据的秒数：从断开到重连 >= 这个值才认为「断了一段」。
const int kReconnectDisconnectSeconds = 30;

/// 单次补扫命中 >= 这个条数时，即使断连时长不够也进重连批窗口。两门槛是「或」。
const int kReconnectBatchMinReports = 4;

/// 第一层成品的字符上限（runes，与 `truncateHeadTail` 同一把尺子）。
const int kReconnectDigestLayer1MaxChars = 2800;

/// 第二层成品的字符上限。模型输出超限按 `truncateHeadTail` 收口，不整段丢弃。
const int kReconnectDigestLayer2MaxChars = 800;

/// 调模型时的输出上限（`ModelRequest.maxTokens`）。不给工具：这是纯文本精炼。
const int kReconnectDigestLayer2MaxTokens = 1024;

/// 调模型的总超时。超时 / 抛异常 / 返回空正文一律降级回第一层，不丢消息。
const Duration kReconnectDigestLayer2Timeout = Duration(seconds: 25);

/// 本次产出走的是哪一层。降级如实记 layer1，不许记成「第二层成功」。
enum ReconnectLayer { layer1, layer2 }

/// 第二层的锁定模板。
///
/// 输入是 `renderReconnectDigestLayer1` 的成品：带编号、带原始时间戳的报告行。
/// 三条硬要求写进正文而不是靠调用方转述——模型只看得到这一段。
const String kReconnectDigestPrompt = '你要把一段「断网期间攒下的工作报告」压成一条中文重连简报。'
    '输入每行是一条报告，行首是编号，行内带原始时间戳与状态，缩进表示子会话归到哪个主会话。'
    '要求：'
    '1. 按主会话归类，一个主会话一段，段的先后与输入一致，不许重排；'
    '2. 每条都要保留它的原始时间戳（照抄输入里的时间，不许改写、不许只说「较早」）；'
    '3. 只写中文，只写输入里出现过的事实，不编造进展、不补原因、不给建议；'
    '4. 全文不超过 800 字，宁可短不许超；'
    '5. 只允许用「■ 主会话」作段落标记与「- 」作条目前缀，不输出别的格式标记、不写代码块、不写标题。';

/// 重连批窗口：一个连接周期里只允许开一次。
class ReconnectBatchWindow {
  const ReconnectBatchWindow({
    required this.openedAt,
    required this.disconnectedFor,
    required this.pendingReports,
  });

  /// 窗口打开时刻（调用方给的 now）。
  final DateTime openedAt;

  /// 从断开到打开的时长；负值（时钟回拨）按 0 处理。
  final Duration disconnectedFor;

  /// 本次 drain 真正写进库的条数。
  final int pendingReports;

  /// 窗口的**唯一判定口**。
  ///
  /// `linkReconnected` 为假（含首次连接）直接不开窗；`disconnectedAt` 为空也不开。
  /// 两个门槛是「或」：断够久 **或** 条数够多，命中一条就开窗。
  /// 判据只看这两条，不看用户是不是正在页面上（W4-3）。
  static ReconnectBatchWindow? tryOpen({
    required bool linkReconnected,
    required DateTime? disconnectedAt,
    required int pendingReports,
    required DateTime now,
  }) {
    if (!linkReconnected || disconnectedAt == null) return null;
    final Duration raw = now.difference(disconnectedAt);
    final Duration disconnectedFor = raw.isNegative ? Duration.zero : raw;
    final bool longEnough =
        disconnectedFor.inSeconds >= kReconnectDisconnectSeconds;
    final bool manyEnough = pendingReports >= kReconnectBatchMinReports;
    if (!longEnough && !manyEnough) return null;
    return ReconnectBatchWindow(
      openedAt: now,
      disconnectedFor: disconnectedFor,
      pendingReports: pendingReports,
    );
  }
}

/// 一个根会话一桶。**桶内 reports 保持原报时间升序，最后一条即最新一条。**
class ReconnectBatch {
  const ReconnectBatch({
    required this.rootSessionId,
    required this.reports,
    required this.latestState,
    required this.latestReportedAt,
  });

  /// 根会话 id。
  final String rootSessionId;

  /// 该会话的全部条目，按 `reportedAt` 升序（时间缺失的排最前，同刻按 entryId）。
  /// **禁止只留最新一条**（§2.12.3 第一条）。
  final List<IngestResult> reports;

  /// 最后一条的状态 wire。
  final String? latestState;

  /// 最后一条的原始 `reportedAt`；原值缺失时取 `_kUnknownAt`。
  final DateTime latestReportedAt;

  /// 最新一条属终态四态之一。
  bool get isTerminal =>
      latestState != null && _kTerminalStateWires.contains(latestState);

  /// 最新一条是 `failed`（只有它置顶）。
  bool get isFailed => latestState == _kFailedStateWire;
}

/// 两层的产出物。
class ReconnectDigest {
  const ReconnectDigest({
    required this.text,
    required this.layer,
    required this.modelCalled,
    this.degradeCode,
  });

  /// 直出文本（已按对应层的上限收口）。
  final String text;

  /// 走的是哪一层；降级一律 layer1。
  final ReconnectLayer layer;

  /// 是否真的打过一次模型请求（拿不到客户端时是 false）。
  final bool modelCalled;

  /// 降级原因闭集 `timeout` / `exception` / `empty` / `not-configured`；未降级为 null。
  final String? degradeCode;

  /// 是否发生过降级。
  bool get degraded => degradeCode != null;
}

/// 条目的来源会话 id（`entryId` 里 `@seq` 的前半段）。
String _sessionOfEntry(String entryId) {
  final int at = entryId.lastIndexOf('@');
  return (at <= 0 ? '' : entryId.substring(0, at)).trim();
}

/// 条目该归到哪个根会话。
String _rootOf(IngestResult result) {
  final String owner = (result.ownerSessionId ?? '').trim();
  if (owner.isNotEmpty) return owner;
  final String session = _sessionOfEntry(result.entryId);
  return session.isEmpty ? _kUnknownRoot : session;
}

/// 条目自己的来源会话（桶内判「这是主会话自己的流水还是子会话的」）。
String _selfOf(IngestResult result) {
  final String session = _sessionOfEntry(result.entryId);
  return session.isEmpty ? _kUnknownRoot : session;
}

/// 第一层分桶（`02` §2.12.3）。
///
/// - 只收 `persisted && code == IngestCodes.written` 的条目，与逐条投递路径同一份过滤；
/// - 桶内按 `reportedAt` 升序（缺失排最前，同刻按 entryId），**一条都不丢**；
/// - 桶序：`isFailed` 最前（同失败按 `latestReportedAt` 升序），其余按 `latestReportedAt`
///   升序，同刻按 `rootSessionId` 兜底。渲染层不许再排一次。
List<ReconnectBatch> groupReconnectBatch(List<IngestResult> results) {
  final Map<String, List<IngestResult>> buckets = <String, List<IngestResult>>{};
  for (final IngestResult result in results) {
    if (!result.persisted || result.code != IngestCodes.written) continue;
    buckets.putIfAbsent(_rootOf(result), () => <IngestResult>[]).add(result);
  }
  if (buckets.isEmpty) return const <ReconnectBatch>[];

  final List<ReconnectBatch> batches = <ReconnectBatch>[];
  for (final MapEntry<String, List<IngestResult>> entry in buckets.entries) {
    final List<IngestResult> reports = List<IngestResult>.of(entry.value)
      ..sort((IngestResult left, IngestResult right) {
        final DateTime l = left.reportedAt ?? _kUnknownAt;
        final DateTime r = right.reportedAt ?? _kUnknownAt;
        final int byTime = l.compareTo(r);
        return byTime != 0 ? byTime : left.entryId.compareTo(right.entryId);
      });
    final IngestResult last = reports.last;
    batches.add(
      ReconnectBatch(
        rootSessionId: entry.key,
        reports: List<IngestResult>.unmodifiable(reports),
        latestState: last.reportState,
        latestReportedAt: last.reportedAt ?? _kUnknownAt,
      ),
    );
  }
  batches.sort((ReconnectBatch left, ReconnectBatch right) {
    if (left.isFailed != right.isFailed) return left.isFailed ? -1 : 1;
    final int byTime = left.latestReportedAt.compareTo(right.latestReportedAt);
    return byTime != 0 ? byTime : left.rootSessionId.compareTo(right.rootSessionId);
  });
  return batches;
}

class _CollapsedItem {
  const _CollapsedItem({
    required this.selfId,
    required this.isChild,
    required this.latest,
    required this.mergedProgressCount,
  });

  final String selfId;
  final bool isChild;
  final IngestResult latest;
  final int mergedProgressCount;

  bool get isTerminal =>
      latest.reportState != null &&
      _kTerminalStateWires.contains(latest.reportState);
}

class _RenderedBucket {
  _RenderedBucket({
    required this.header,
    required this.isFailed,
    required this.lines,
  });

  final String header;
  final bool isFailed;
  final List<_CollapsedItem> lines;
}

/// 桶内同源连续进度归并（跨会话一条都不合并）：
/// 若同一子会话/工作线连发多条 `progress`，后到的进度或终态覆盖旧进度并保留最新一条的
/// 原始 `reportedAt`，避免子会话/子代理刷屏；先前出现过的终态条永不被旧进度吞掉。
List<_CollapsedItem> _collapseWithinBucket(ReconnectBatch batch) {
  final Map<String, int> activeProgressIndex = <String, int>{};
  final List<_CollapsedItem> out = <_CollapsedItem>[];

  for (final IngestResult report in batch.reports) {
    final String selfId = _selfOf(report);
    final bool isChild =
        selfId != batch.rootSessionId && selfId != _kUnknownRoot;
    final String laneKey = '$selfId|${report.assignmentId ?? ''}';
    final int? prevIndex = activeProgressIndex[laneKey];
    if (prevIndex != null) {
      final _CollapsedItem prev = out[prevIndex];
      out[prevIndex] = _CollapsedItem(
        selfId: selfId,
        isChild: isChild,
        latest: report,
        mergedProgressCount: prev.mergedProgressCount + 1,
      );
      if (out[prevIndex].isTerminal) {
        activeProgressIndex.remove(laneKey);
      }
      continue;
    }
    final _CollapsedItem item = _CollapsedItem(
      selfId: selfId,
      isChild: isChild,
      latest: report,
      mergedProgressCount: 0,
    );
    out.add(item);
    if (!item.isTerminal) {
      activeProgressIndex[laneKey] = out.length - 1;
    }
  }
  return out;
}

String _stamp(DateTime? at) {
  if (at == null || at == _kUnknownAt) return '时间未知';
  final DateTime local = at.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

String _stateTag(String? state) => switch (state) {
  'completed' => '已完成',
  'failed' => '失败',
  'blocked' => '阻塞',
  'waiting-human' => '等待处理',
  'progress' => '进度',
  null || '' => '汇报',
  final String other => other,
};

String _renderBuckets(
  List<_RenderedBucket> buckets, {
  required int bodyLimit,
  required int omittedCount,
}) {
  final StringBuffer buf = StringBuffer();
  int lineNo = 1;
  for (int i = 0; i < buckets.length; i++) {
    final _RenderedBucket bucket = buckets[i];
    if (i > 0) buf.writeln();
    buf.writeln(bucket.header);
    for (final _CollapsedItem item in bucket.lines) {
      final String indent = item.isChild ? '  ' : '';
      final String roleTag = item.isChild ? '子会话 ${item.selfId} ' : '';
      final String mergedTag = item.mergedProgressCount > 0
          ? '（已并入前序 ${item.mergedProgressCount} 条进度）'
          : '';
      final String rawBody = (item.latest.summary ?? item.latest.detail ?? '')
          .replaceAll('\r', ' ')
          .replaceAll('\n', ' ')
          .trim();
      final String clippedBody = rawBody.isEmpty
          ? '无附加正文'
          : truncateHeadTail(rawBody, bodyLimit);
      final String time = _stamp(item.latest.reportedAt);
      final String state = _stateTag(item.latest.reportState);
      buf.writeln(
        '$indent[$lineNo] [$time] $roleTag$state$mergedTag：$clippedBody',
      );
      lineNo++;
    }
  }
  if (omittedCount > 0) {
    buf.writeln('…（另有 $omittedCount 条旧流水未展开）');
  }
  return buf.toString().trimRight();
}

/// 第一层纯规则渲染：按根会话分组、每条保留原始时间戳、单条超长头 2/3 尾 1/3 截断；
/// 总长超 [maxChars] 时按「先砍旧流水、再砍单条正文」收口，绝不静默丢整条。
String renderReconnectDigestLayer1(
  List<ReconnectBatch> batches, {
  int maxChars = kReconnectDigestLayer1MaxChars,
}) {
  if (batches.isEmpty || maxChars <= 0) return '';

  final List<_RenderedBucket> rendered = <_RenderedBucket>[
    for (final ReconnectBatch batch in batches)
      _RenderedBucket(
        header:
            '■ 主会话 ${batch.rootSessionId == _kUnknownRoot ? '未归属来源' : batch.rootSessionId}'
            '${batch.isFailed ? ' [已失败]' : ''}',
        isFailed: batch.isFailed,
        lines: _collapseWithinBucket(batch),
      ),
  ];

  int omitted = 0;
  String out = _renderBuckets(
    rendered,
    bodyLimit: _kReconnectDigestLineMaxChars,
    omittedCount: omitted,
  );
  if (out.runes.length <= maxChars) return out;

  // 第一阶段：先砍较旧的非失败/非终态条目（每桶尽量保住最后一条），段尾留痕。
  bool trimmed = true;
  while (out.runes.length > maxChars && trimmed) {
    trimmed = false;
    for (int b = rendered.length - 1; b >= 0; b--) {
      final _RenderedBucket bucket = rendered[b];
      if (bucket.lines.length <= 1) continue;
      final int victim = bucket.lines.indexWhere((_CollapsedItem c) => !c.isTerminal);
      final int idx = victim >= 0 ? victim : 0;
      bucket.lines.removeAt(idx);
      omitted++;
      trimmed = true;
      break;
    }
    if (trimmed) {
      out = _renderBuckets(
        rendered,
        bodyLimit: _kReconnectDigestLineMaxChars,
        omittedCount: omitted,
      );
    }
  }
  if (out.runes.length <= maxChars) return out;

  // 第二阶段：逐档收窄单条正文上限，尽量保留全部主会话标题与原报时间。
  for (final int cap in const <int>[200, 100, 50, 20]) {
    out = _renderBuckets(rendered, bodyLimit: cap, omittedCount: omitted);
    if (out.runes.length <= maxChars) return out;
  }

  return _clampRunes(out, maxChars);
}

/// 保证返回文本总 runes 严格 `<= maxChars`（超限时借 `truncateHeadTail` 预留标记开销）。
String _clampRunes(String text, int maxChars) {
  if (maxChars <= 0) return '';
  if (text.runes.length <= maxChars) return text;
  if (maxChars <= 24) {
    return text.runes.take(maxChars).map(String.fromCharCode).join();
  }
  int room = maxChars - 20;
  String out = truncateHeadTail(text, room > 0 ? room : 1);
  while (out.runes.length > maxChars && room > 1) {
    room = (room - (out.runes.length - maxChars) - 2).clamp(1, maxChars);
    out = truncateHeadTail(text, room);
  }
  return out;
}

/// 两层的唯一入口。
///
/// 先算第一层；长度未超且规模不足「>=5 主会话且 >=12 条」时直接返回 `layer1`、
/// 一次模型都不调；否则取模型客户端精炼，拿不到客户端、超时、抛异常、空正文一律
/// 降级回第一层并填 [ReconnectDigest.degradeCode]。
Future<ReconnectDigest> buildReconnectDigest({
  required List<IngestResult> results,
  required ReconnectBatchWindow window,
  required Future<RouterModelClient?> Function() modelClientOf,
  DateTime Function()? clock,
  Duration layer2Timeout = kReconnectDigestLayer2Timeout,
}) async {
  // 留档窗口消费时的时钟参（与调用方同口径），当前纯计算无需自读时钟。
  clock;
  final List<ReconnectBatch> batches = groupReconnectBatch(results);
  final String unbounded = renderReconnectDigestLayer1(
    batches,
    maxChars: _kUnboundedChars,
  );
  final String layer1 = renderReconnectDigestLayer1(
    batches,
    maxChars: kReconnectDigestLayer1MaxChars,
  );
  final int totalReports = batches.fold<int>(
    0,
    (int sum, ReconnectBatch b) => sum + b.reports.length,
  );
  final bool overChars =
      unbounded.runes.length > kReconnectDigestLayer1MaxChars;
  final bool overScale = batches.length >= 5 && totalReports >= 12;
  if (!overChars && !overScale) {
    return ReconnectDigest(
      text: layer1,
      layer: ReconnectLayer.layer1,
      modelCalled: false,
    );
  }

  RouterModelClient? client;
  try {
    client = await modelClientOf();
  } catch (_) {
    return ReconnectDigest(
      text: layer1,
      layer: ReconnectLayer.layer1,
      modelCalled: false,
      degradeCode: 'exception',
    );
  }
  if (client == null) {
    return ReconnectDigest(
      text: layer1,
      layer: ReconnectLayer.layer1,
      modelCalled: false,
      degradeCode: 'not-configured',
    );
  }

  try {
    final ModelResponse response = await client
        .complete(
          ModelRequest(
            messages: <ModelMessage>[
              const ModelMessage.system(kReconnectDigestPrompt),
              ModelMessage.user(layer1),
            ],
            maxTokens: kReconnectDigestLayer2MaxTokens,
          ),
        )
        .timeout(layer2Timeout);
    final String body = response.content.trim();
    if (body.isEmpty) {
      return ReconnectDigest(
        text: layer1,
        layer: ReconnectLayer.layer1,
        modelCalled: true,
        degradeCode: 'empty',
      );
    }
    return ReconnectDigest(
      text: _clampRunes(body, kReconnectDigestLayer2MaxChars),
      layer: ReconnectLayer.layer2,
      modelCalled: true,
    );
  } on TimeoutException {
    return ReconnectDigest(
      text: layer1,
      layer: ReconnectLayer.layer1,
      modelCalled: true,
      degradeCode: 'timeout',
    );
  } catch (_) {
    return ReconnectDigest(
      text: layer1,
      layer: ReconnectLayer.layer1,
      modelCalled: true,
      degradeCode: 'exception',
    );
  }
}
