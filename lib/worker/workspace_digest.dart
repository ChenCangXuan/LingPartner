/// 宿主侧只读工作区盘点的手机端镜像（契约 05 §5.1.6 / 06 §6.2.9）。
///
/// 宿主把「这台机器上有哪些工作区、各自干什么、最近动过什么」写进
/// host-kit 命名空间的 `workspaceDigest` 设置项；手机端只读它，不写回。
/// 本文件负责三件事，全部是纯计算，不碰 IO：
///   1. 宽容解析那份紧凑 JSON（坏数据一律降级为空，绝不抛）；
///   2. 把在线工作区列表与 digest 合并成一份 `HostWorkspaceDigestItem` 列表；
///   3. 渲染成一段极简速查目录文本，供常驻摘要塞进段首部若干行。
///
/// 为什么不在这里读宿主：常驻装配器必须是纯函数（契约 04 §4.5.6 的段序
/// 常驻 → 相关记忆 → 记忆变更），读宿主是 `HostWorkspaceSync` 的事，
/// 读到的结论经 [WorkspaceDigestCache] 传递。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show Workspace;

import '../desktop/workspaces/workspace_observation_models.dart';
import 'workspace_day_summary.dart';

/// 一个工作区的一条近期活动（只保留可展示的三要素）。
class HostWorkspaceRecent {
  const HostWorkspaceRecent({
    required this.at,
    required this.title,
    required this.gist,
  });

  /// ISO 串，宿主没给就是空串。
  final String at;
  final String title;

  /// 一句话摘要，可能为空。
  final String gist;
}

/// 一个工作区的盘点结论。
class HostWorkspaceDigestItem {
  const HostWorkspaceDigestItem({
    required this.engineWorkspaceId,
    required this.title,
    required this.path,
    required this.intro,
    required this.recent,
  });

  /// 宿主 engine 侧的工作区 id。
  final String engineWorkspaceId;
  final String title;
  final String path;

  /// 一句话职责，<=120 字（契约 05 §5.1.6 的展示上限）。
  final String intro;

  /// 近期活动，展示时最多取两条。
  final List<HostWorkspaceRecent> recent;
}

/// 一整份工作区盘点。
class HostWorkspaceDigest {
  const HostWorkspaceDigest({
    required this.at,
    required this.defaultWorkspaceId,
    required this.workspaces,
    this.observation,
  });

  /// 宿主生成这份盘点的时间，ISO 串，可能为空。
  final String at;

  /// 宿主侧的默认工作区 id；没有就是 null。
  final String? defaultWorkspaceId;

  final List<HostWorkspaceDigestItem> workspaces;

  /// 本机授权目录观察的版本事实与缺口；不来自宿主 settings。
  final WorkspaceObservationSnapshot? observation;

  static const HostWorkspaceDigest empty = HostWorkspaceDigest(
    at: '',
    defaultWorkspaceId: null,
    workspaces: <HostWorkspaceDigestItem>[],
  );

  bool get isEmpty =>
      workspaces.isEmpty && (observation == null || observation!.isEmpty);

  HostWorkspaceDigest withObservation(WorkspaceObservationSnapshot? next) {
    return HostWorkspaceDigest(
      at: at,
      defaultWorkspaceId: defaultWorkspaceId,
      workspaces: workspaces,
      observation: next,
    );
  }

  /// 按 engine 工作区 id 找一条，找不到返回 null。
  HostWorkspaceDigestItem? findById(String engineWorkspaceId) {
    final String id = engineWorkspaceId.trim();
    if (id.isEmpty) return null;
    for (final HostWorkspaceDigestItem item in workspaces) {
      if (item.engineWorkspaceId == id) return item;
    }
    return null;
  }

  /// 解析宿主写进 settings 的紧凑 JSON。
  ///
  /// 形状：`{"at":"ISO","default":"wsId|null","workspaces":[{"id":..,"title":..,
  /// "path":..,"intro":..,"recent":[{"at":..,"title":..,"gist":..}]}]}`。
  /// 字段名以 `id` / `default` / `recent` 为准，但解析刻意宽容：
  /// 缺字段按空处理，类型不符的条目直接跳过，坏 JSON / 空串返回 [empty]。
  /// **绝不抛**——调用方在启动路径上，抛一次就够把宿主连接流程带崩。
  static HostWorkspaceDigest parse(String? raw) {
    if (raw == null) return empty;
    final String text = raw.trim();
    if (text.isEmpty) return empty;
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map) return empty;
      final String at = _asString(decoded['at']) ?? '';
      final String? defaultId =
          _asString(decoded['default']) ??
          _asString(decoded['defaultWorkspaceId']);
      final List<HostWorkspaceDigestItem> items = <HostWorkspaceDigestItem>[];
      final Set<String> seen = <String>{};
      final Object? rawList = decoded['workspaces'];
      if (rawList is List) {
        for (final Object? entry in rawList) {
          final HostWorkspaceDigestItem? item = _parseItem(entry);
          if (item == null) continue;
          if (!seen.add(item.engineWorkspaceId)) continue;
          items.add(item);
        }
      }
      final String? trimmedDefault =
          (defaultId == null || defaultId.trim().isEmpty)
          ? null
          : defaultId.trim();
      if (items.isEmpty && at.isEmpty && trimmedDefault == null) return empty;
      return HostWorkspaceDigest(
        at: at,
        defaultWorkspaceId: trimmedDefault,
        workspaces: List<HostWorkspaceDigestItem>.unmodifiable(items),
      );
    } on Object {
      return empty;
    }
  }

  static HostWorkspaceDigestItem? _parseItem(Object? raw) {
    if (raw is! Map) return null;
    final String? id = _asString(raw['id']);
    if (id == null || id.trim().isEmpty) return null;
    final List<HostWorkspaceRecent> recent = <HostWorkspaceRecent>[];
    final Object? rawRecent = raw['recent'];
    if (rawRecent is List) {
      for (final Object? entry in rawRecent) {
        if (entry is! Map) continue;
        final String at = _asString(entry['at']) ?? '';
        final String title = _oneLine(_asString(entry['title']) ?? '');
        final String gist = _oneLine(_asString(entry['gist']) ?? '');
        if (at.isEmpty && title.isEmpty && gist.isEmpty) continue;
        recent.add(HostWorkspaceRecent(at: at, title: title, gist: gist));
      }
    }
    return HostWorkspaceDigestItem(
      engineWorkspaceId: id.trim(),
      title: _oneLine(_asString(raw['title']) ?? ''),
      path: _oneLine(_asString(raw['path']) ?? ''),
      intro: clipWorkspaceText(
        _asString(raw['intro']) ?? '',
        kWorkspaceIntroMaxChars,
      ),
      recent: List<HostWorkspaceRecent>.unmodifiable(recent),
    );
  }

  static String? _asString(Object? raw) => raw is String ? raw : null;
}

/// 职责一句话的展示上限（契约 05 §5.1.6）。
const int kWorkspaceIntroMaxChars = 120;

/// 速查目录默认上限（旧单行接口默认 480，动态看板总览按 1200 字传入，总硬顶 2400 字）。
const int kWorkspaceDigestMaxChars = 480;

/// 全局动态看板中静态工作区总览的推荐字符上限（§5.1）。
const int kWorkspaceDigestBoardMaxChars = 1200;

/// 速查目录允许的最大字符硬顶。
const int kWorkspaceDigestHardMaxChars = 2400;

/// 速查目录默认最多列几个区（再多也挤不进 480 字）。
const int kWorkspaceDigestMaxWorkspaces = 12;

/// 速查目录首行。
const String kWorkspaceDigestHeader = '工作区速查（宿主自动同步）：';

/// 字段分隔符（全角竖线：路径与职责里极少出现，切分不歧义）。
const String kWorkspaceDigestFieldSep = '｜';

/// 把任意文本压成单行并去掉首尾空白（换行会破坏速查目录的一行一区）。
String _oneLine(String raw) => raw.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();

/// 截断到 [maxChars]，截断时末位补「…」以便一眼看出被截。
String clipWorkspaceText(String raw, int maxChars) {
  final String text = _oneLine(raw);
  if (maxChars <= 0) return '';
  if (text.length <= maxChars) return text;
  if (maxChars == 1) return '…';
  return '${text.substring(0, maxChars - 1)}…';
}

/// 把在线工作区列表与 digest 合并成盘点列表。
///
/// 以在线列表为骨架（title / path 以在线为准，intro / recent 从 digest 同名 id 取），
/// 再把 digest 里有、在线列表里没有的区补在末尾——首帧拿不到在线列表时也不会全丢。
/// 按 engine 工作区 id 去重，保持输入顺序。
List<HostWorkspaceDigestItem> mergeWorkspaceSources({
  required List<Workspace> online,
  required HostWorkspaceDigest digest,
}) {
  final List<HostWorkspaceDigestItem> merged = <HostWorkspaceDigestItem>[];
  final Set<String> seen = <String>{};
  for (final Workspace workspace in online) {
    final String id = workspace.workspaceId.trim();
    if (id.isEmpty || !seen.add(id)) continue;
    merged.add(digestItemForWorkspace(workspace, digest));
  }
  for (final HostWorkspaceDigestItem item in digest.workspaces) {
    if (seen.add(item.engineWorkspaceId)) merged.add(item);
  }
  return List<HostWorkspaceDigestItem>.unmodifiable(merged);
}

/// 用 digest 补齐单个在线工作区的盘点条目（在线字段优先，digest 只补空缺）。
HostWorkspaceDigestItem digestItemForWorkspace(
  Workspace workspace,
  HostWorkspaceDigest digest,
) {
  final String id = workspace.workspaceId.trim();
  final HostWorkspaceDigestItem? known = digest.findById(id);
  final String onlineTitle = _oneLine(workspace.title);
  final String onlinePath = _oneLine(workspace.path);
  return HostWorkspaceDigestItem(
    engineWorkspaceId: id,
    title: onlineTitle.isNotEmpty ? onlineTitle : (known?.title ?? ''),
    path: onlinePath.isNotEmpty ? onlinePath : (known?.path ?? ''),
    intro: known?.intro ?? '',
    recent: known?.recent ?? const <HostWorkspaceRecent>[],
  );
}

/// 渲染速查目录：每区一行，总长不超过 [maxChars]（再大也压到 480）。
///
/// 形状：
/// ```
/// 工作区速查（宿主自动同步）：
/// - DSHPartner｜C:\Projects\DSHPartner｜手机端伙伴工程 / 近期：修完同步
/// ```
/// 超长时**整行丢弃**（不切半行），并在末尾补一行「…」表示还有没列完的。
/// 空 digest 返回空串——调用方据此不往提示里塞任何东西。
String buildWorkspaceDigestText(
  HostWorkspaceDigest digest, {
  int maxChars = kWorkspaceDigestMaxChars,
  int maxWorkspaces = kWorkspaceDigestMaxWorkspaces,
  int maxObservationFacts = 2,
}) {
  if (digest.isEmpty || maxChars <= 0) return '';
  final int cap = maxChars > kWorkspaceDigestHardMaxChars
      ? kWorkspaceDigestHardMaxChars
      : maxChars;
  if (cap < kWorkspaceDigestHeader.length) return '';
  final List<String> lines = <String>[kWorkspaceDigestHeader];
  int used = kWorkspaceDigestHeader.length;
  int emitted = 0;
  bool truncated = false;
  for (final HostWorkspaceDigestItem item in digest.workspaces) {
    if (emitted >= maxWorkspaces) {
      truncated = true;
      break;
    }
    final String line = _digestLine(item);
    if (line.isEmpty) continue;
    final int cost = 1 + line.length; // 前置换行符
    if (used + cost > cap) {
      truncated = true;
      break;
    }
    lines.add(line);
    used += cost;
    emitted++;
  }
  if (!truncated && digest.observation != null) {
    final List<String> observationLines = _observationDigestLines(
      digest.observation!,
      maxFacts: maxObservationFacts,
    );
    for (final String line in observationLines) {
      final int cost = 1 + line.length;
      if (used + cost > cap) {
        truncated = true;
        break;
      }
      lines.add(line);
      used += cost;
    }
  }
  if (digest.observation != null &&
      digest.workspaces.isEmpty &&
      lines.length == 1) {
    return '';
  }
  if (truncated && used + 2 <= cap) lines.add('…');
  return lines.join('\n');
}

List<String> _observationDigestLines(
  WorkspaceObservationSnapshot observation, {
  required int maxFacts,
}) {
  final List<String> lines = <String>[];
  final int limit = maxFacts < 0 ? 0 : maxFacts;
  final List<WorkspaceObservationFact> recent =
      observation.facts
          .where(
            (WorkspaceObservationFact fact) =>
                !fact.baseline &&
                fact.countsAsNewWork &&
                (fact.change == WorkspaceChangeKind.created ||
                    fact.change == WorkspaceChangeKind.modified),
          )
          .toList()
        ..sort(
          (WorkspaceObservationFact a, WorkspaceObservationFact b) =>
              b.observedAt.compareTo(a.observedAt),
        );
  final Set<String> seen = <String>{};
  int emitted = 0;
  for (final WorkspaceObservationFact fact in recent) {
    if (emitted >= limit) break;
    final String name = workspaceDisplayName(fact.relativePath);
    if (name.isEmpty) continue;
    if (!seen.add('${fact.materialId}|${fact.version.versionId}')) continue;
    final String workspacePrefix = fact.workspaceId == null
        ? ''
        : '工作区${fact.workspaceId}：';
    final String safeName = clipWorkspaceText(name, 40);
    lines.add(
      '- ${<String>['目录观察', '$workspacePrefix$safeName', '有新稿'].join(kWorkspaceDigestFieldSep)}',
    );
    emitted++;
  }
  final List<WorkspaceObservationGap> open = observation.openGaps;
  if (open.isNotEmpty) {
    final Set<String> kinds = <String>{
      for (final WorkspaceObservationGap gap in open) _gapKindLabel(gap.kind),
    };
    lines.add(
      '- ${<String>['目录观察有缺口', kinds.join('、'), '暂不能确定有无变化'].join(kWorkspaceDigestFieldSep)}',
    );
  }
  return lines;
}

String _gapKindLabel(WorkspaceGapKind kind) {
  return switch (kind) {
    WorkspaceGapKind.overflow => '监听溢出',
    WorkspaceGapKind.disconnected => '断线',
    WorkspaceGapKind.scanIncomplete => '扫描不完整',
    WorkspaceGapKind.boundaryRejected => '越界链接已拒绝',
  };
}

String _digestLine(HostWorkspaceDigestItem item) {
  final String name = _digestName(item);
  if (name.isEmpty) return '';
  final List<String> fields = <String>[name];
  final String path = _oneLine(item.path);
  if (path.isNotEmpty) fields.add(path);
  final String detail = _digestDetail(item);
  if (detail.isNotEmpty) fields.add(detail);
  return '- ${fields.join(kWorkspaceDigestFieldSep)}';
}

/// 第三栏：职责 + 最近动态，都没有就整栏不输出（不留空竖线）。
String _digestDetail(HostWorkspaceDigestItem item) {
  final List<String> parts = <String>[];
  final String intro = clipWorkspaceText(item.intro, kWorkspaceIntroMaxChars);
  if (intro.isNotEmpty) parts.add(intro);
  final List<String> gists = <String>[];
  for (final HostWorkspaceRecent recent in item.recent) {
    if (gists.length >= 2) break;
    final String gist = _oneLine(
      recent.gist.isNotEmpty ? recent.gist : recent.title,
    );
    if (gist.isEmpty) continue;
    gists.add(clipWorkspaceText(gist, 40));
  }
  if (gists.isNotEmpty) parts.add('近期：${gists.join('；')}');
  return parts.join(' / ');
}

String _digestName(HostWorkspaceDigestItem item) {
  final String title = _oneLine(item.title);
  if (title.isNotEmpty) return title;
  final String path = _oneLine(item.path);
  if (path.isEmpty) return '';
  final List<String> segments = path
      .split(RegExp(r'[\\/]+'))
      .where((String s) => s.isNotEmpty)
      .toList(growable: false);
  if (segments.isEmpty) return path;
  return segments.last;
}

/// 进程级缓存：宿主 digest 由 HostWorkspaceSync 写入，Router 侧只读。
///
/// 为什么放全局：常驻装配器只认纯输入（见 `StandingSummary.workspaceDigestReader`），
/// 读取发生在装配时，写入发生在宿主连接回调，两者之间没有共享对象。
/// 这里只缓存**已经算好的结论**，不持有 client、不发起请求，所以不违反纯函数约束。
class WorkspaceDigestCache {
  WorkspaceDigestCache._();

  static final WorkspaceDigestCache instance = WorkspaceDigestCache._();

  final Map<String, HostWorkspaceDigest> _byPersona =
      <String, HostWorkspaceDigest>{};
  final Map<String, Map<String, WorkspaceDaySummary>> _daySummaries =
      <String, Map<String, WorkspaceDaySummary>>{};
  final Map<String, WorkspaceDaySummary> _latestDayByPersona =
      <String, WorkspaceDaySummary>{};
  HostWorkspaceDigest? _latest;

  void put(String personaKey, HostWorkspaceDigest digest) {
    final String key = personaKey.trim();
    _latest = digest;
    if (key.isEmpty) return;
    _byPersona[key] = digest;
  }

  /// 把授权目录观察结果贴到该伙伴最近的宿主盘点上，保留原区列表。
  void putObservation(
    String personaKey,
    WorkspaceObservationSnapshot observation,
  ) {
    final String key = personaKey.trim();
    final HostWorkspaceDigest base = key.isEmpty
        ? (_latest ?? HostWorkspaceDigest.empty)
        : (_byPersona[key] ?? _latest ?? HostWorkspaceDigest.empty);
    final HostWorkspaceDigest next = base.withObservation(
      observation.isEmpty ? null : observation,
    );
    _latest = next;
    if (key.isNotEmpty) _byPersona[key] = next;
  }

  void putDaySummary(String personaKey, WorkspaceDaySummary summary) {
    final String key = personaKey.trim();
    _latestDayByPersona[key] = summary;
    (_daySummaries[key] ??=
            <String, WorkspaceDaySummary>{})[_workspaceSummaryDayKey(
          summary.logicalDay,
        )] =
        summary;
  }

  void clearDaySummary(String personaKey, {DateTime? logicalDay}) {
    final String key = personaKey.trim();
    if (logicalDay != null) {
      final String dayKey = _workspaceSummaryDayKey(logicalDay);
      _daySummaries[key]?.remove(dayKey);
      final WorkspaceDaySummary? ownLatest = _latestDayByPersona[key];
      if (ownLatest != null &&
          _workspaceSummaryDayKey(ownLatest.logicalDay) == dayKey) {
        _latestDayByPersona.remove(key);
      }
      return;
    }
    _daySummaries.remove(key);
    _latestDayByPersona.remove(key);
  }

  /// 清除该伙伴除 [keepDays] 以外的全部日摘要，撤权或停用后不再残留旧日结论。
  void retainOnlyDays(String personaKey, Set<DateTime> keepDays) {
    final String key = personaKey.trim();
    final Set<String> keepKeys = <String>{
      for (final DateTime day in keepDays) _workspaceSummaryDayKey(day),
    };
    final Map<String, WorkspaceDaySummary>? days = _daySummaries[key];
    if (days != null) {
      days.removeWhere((String dayKey, _) => !keepKeys.contains(dayKey));
      if (days.isEmpty) _daySummaries.remove(key);
    }
    final WorkspaceDaySummary? latest = _latestDayByPersona[key];
    if (latest != null &&
        !keepKeys.contains(_workspaceSummaryDayKey(latest.logicalDay))) {
      _latestDayByPersona.remove(key);
    }
  }

  WorkspaceDaySummary? daySummaryFor(
    String personaKey, {
    DateTime? logicalDay,
  }) {
    final String key = personaKey.trim();
    if (logicalDay != null) {
      final String dayKey = _workspaceSummaryDayKey(logicalDay);
      return _daySummaries[key]?[dayKey];
    }
    return _latestDayByPersona[key];
  }

  /// 读某个伙伴的盘点；查不到专属条目就退回最近一次写入的那份。
  ///
  /// 宿主目前只同步一份盘点（默认伙伴），分区是将来事：若按伙伴键硬查，
  /// 换个伙伴就什么都看不到——那不如退回最近一份，至少信息不丢。
  HostWorkspaceDigest? read(String personaKey) {
    final String key = personaKey.trim();
    if (key.isNotEmpty) {
      final HostWorkspaceDigest? own = _byPersona[key];
      if (own != null) return own;
    }
    return _latest;
  }

  /// 取渲染好的速查目录文本；没有数据时返回空串。**永不抛**。
  String textFor(String personaKey, {int maxChars = kWorkspaceDigestMaxChars}) {
    try {
      final HostWorkspaceDigest? digest = read(personaKey);
      if (digest == null || digest.isEmpty) return '';
      return buildWorkspaceDigestText(digest, maxChars: maxChars);
    } on Object {
      return '';
    }
  }

  void clear() {
    _byPersona.clear();
    _daySummaries.clear();
    _latestDayByPersona.clear();
    _latest = null;
  }
}

String _workspaceSummaryDayKey(DateTime day) {
  final DateTime local = day.toLocal();
  final String month = local.month.toString().padLeft(2, '0');
  final String date = local.day.toString().padLeft(2, '0');
  return '${local.year}-$month-$date';
}
