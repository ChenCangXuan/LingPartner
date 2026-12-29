/// T13 画像工具面（契约 docs/spec/06-工具面.md §6.2.6；数据层契约 05 §5.3 / §5.5）。
///
/// 两件工具：read_portrait（按日期取当日画像）与 portrait_timeline（按区间列
/// 画像写入事件）。本文件只做「取数 + 裁剪 + 稳定码」，**不改写正文**：
/// 画像属人格层，落盘形态与回读形态必须是同一段字节，工具层再做一次排版或
/// 摘要，就等于让人格层多出一个口径。
///
/// 四条不能含混的形状：
///
/// 1. 三态不是失败：命中 / 该日过期 / 该日缺失是三种结论，都走成功返回体；
///    只有端口缺席才是 no_port。covered 为 false 不得改写成失败。
/// 2. 过期正文不给：来源被撤回的快照仍然给出标识位（让人知道说的是哪一份），
///    但正文一律空数组——拿一份作废画像当今天的画像用，比报错更危险。
/// 3. scope 只裁剪不改写：summary 只给非空格，full 给满八格，section 只给
///    那一格；格内正文逐字照抄。
/// 4. 时间轴的 diff 恒为 null：本工程没有事件流，只有一天一份的完整快照，
///    伪造一个「今天什么都没变」的空 diff 会被读成事实。
library;

import '../../data/memory/date_range.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../data/memory/portrait_store.dart';
import '../../data/memory/portrait_types.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// 一格画像的投影（工具层不向模型暴露数据层的陈述行对象）。
final class PortraitSectionView {
  const PortraitSectionView({
    required this.sectionId,
    required this.text,
    required this.sourceIds,
    this.updatedAt,
  });

  /// 格名，取自八格固定顺序。
  final String sectionId;

  /// 该格正文（与落盘正文同一口径，逐字照抄）。
  final String text;

  /// 该格正文引用的来源对象 id（去重保序）。
  final List<String> sourceIds;

  /// 快照更新时间；快照没记则 null。
  final String? updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'sectionId': sectionId,
    'text': text,
    'sourceIds': sourceIds,
    'updatedAt': updatedAt,
  };
}

/// 一次读画像的三态投影。
final class PortraitView {
  const PortraitView({
    required this.covered,
    required this.message,
    this.portraitId,
    this.revision,
    this.dateKey,
    this.status,
    this.carried = false,
    this.sections = const <PortraitSectionView>[],
  });

  /// 当日是否有可用画像。
  final bool covered;

  /// 数据层给的三态说明（原值透传，不改写）。
  final String message;

  /// 快照对象 id；没有快照则 null。
  final String? portraitId;

  /// 快照版本；没有快照则 null。
  final int? revision;

  /// 快照日期键（YYYY-MM-DD）；没有快照则 null。
  final String? dateKey;

  /// 快照状态（active / draft / stale 等）；没有快照则 null。
  final String? status;

  /// 该快照是否由邻日结转而来。
  final bool carried;

  /// 八格正文（过期或缺档时为空）。
  final List<PortraitSectionView> sections;

  Map<String, Object?> toJson() => <String, Object?>{
    'portraitId': portraitId,
    'revision': revision,
    'date': dateKey,
    'covered': covered,
    'message': message,
    'status': status,
    'carried': carried,
    'sections': <Object?>[
      for (final PortraitSectionView section in sections) section.toJson(),
    ],
  };
}

/// 时间轴上的一天（= 该日的一份快照）。
final class PortraitDayView {
  const PortraitDayView({
    required this.eventId,
    required this.atIso,
    required this.kind,
    required this.sourceIds,
    required this.revision,
    required this.status,
  });

  /// 事件 id（由日期键派生，稳定可复现）。
  final String eventId;

  /// 事件时刻（ISO 8601 UTC）。
  final String atIso;

  /// 事件种类（该日有快照 / 该日快照过期）。
  final String kind;

  /// 该日快照的来源对象 id（去重保序）。
  final List<String> sourceIds;

  /// 该日快照的版本号。
  final int revision;

  /// 该日快照的状态。
  final String status;

  Map<String, Object?> toJson() => <String, Object?>{
    'eventId': eventId,
    'at': atIso,
    'kind': kind,
    'sourceIds': sourceIds,
    // diff 恒为 null：本工程没有事件流，只有按日快照。写成空对象会被读成
    // 「这一天什么都没变」，那是编造。
    'diff': null,
    'revision': revision,
    'status': status,
  };
}

/// 时间轴的一页。
final class PortraitDayPage {
  const PortraitDayPage({
    required this.items,
    required this.hasMore,
    required this.totalDays,
  });

  /// 本页事件。
  final List<PortraitDayView> items;

  /// 区间内还有更多天。
  final bool hasMore;

  /// 区间内有快照的天数（未按条数截断前的总数）。
  final int totalDays;
}

/// T13 画像端口（工具面唯一取数面）。
///
/// 端口返回的都是投影对象，不把数据层的行对象泄进模型上下文。
abstract class PortraitPort {
  /// 取某一天的画像（三态由数据层给，工具层不改写）。
  Future<PortraitView> resolve(DateTime at);

  /// 取区间内有快照的天（分页）。
  Future<PortraitDayPage> dayPage(
    DateRange range, {
    required int offset,
    required int limit,
  });

  /// 当前时刻（缺省「今天」时取它）。
  ///
  /// 这一条挂在端口上而不是在工具层直接读系统时钟：画像按「本地日」归档，
  /// 时刻从哪来必须可注入，否则「今天是哪一天」这条判据没法测。
  DateTime now();
}

/// 未接端口时的缺席实现：三个方法一律抛 no_port:T13。
///
/// 不返回空视图：空视图会被读成「那天没有画像」，而事实是「这一侧没接上」。
final class AbsentPortraitPort implements PortraitPort {
  const AbsentPortraitPort();

  Never _absent() => throw const DomainFailure('no_port:T13');

  @override
  Future<PortraitView> resolve(DateTime at) => _absent();

  @override
  Future<PortraitDayPage> dayPage(
    DateRange range, {
    required int offset,
    required int limit,
  }) =>
      _absent();

  @override
  DateTime now() => _absent();
}

/// T13 的两个工具名（稳定，改名即破坏历史 transcript 的兼容性）。
abstract final class PortraitToolNames {
  static const String readPortrait = 'read_portrait';
  static const String timeline = 'portrait_timeline';
}

/// read_portrait 的 scope 闭集（契约 06 §6.2.6 表）。
const List<String> kPortraitScopes = <String>['summary', 'full', 'section'];

/// 时间轴事件 id 前缀。
const String kPortraitEventIdPrefix = 'evt_';

/// 时间轴事件种类：该日有一份有效快照。
const String kPortraitEventKindSnapshot = 'snapshot_written';

/// 时间轴事件种类：该日快照已过期。
const String kPortraitEventKindStale = 'snapshot_stale';

/// 时间轴默认条数。
const int kPortraitTimelineDefaultLimit = 20;

/// 时间轴硬上限（越界即 bad_argument，不夹取）。
const int kPortraitTimelineMaxLimit = 100;

/// section 参数的长度上限（契约 06 §6.2.6）。
const int kPortraitMaxSectionChars = 80;

/// 构建 T13 族（本波只这两个工具；日记工具不在本波）。
List<RouterTool> buildPortraitTools({required PortraitPort port}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: PortraitToolNames.readPortrait,
          family: RouterToolFamilies.portrait,
          description: '读取人格画像：按日期取摘要/全文/单格，含来源引用与更新时间。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'scope': <String, Object?>{
                'type': 'string',
                'enum': kPortraitScopes,
                'description':
                    '取多少：summary（默认，只给有内容的格） | full（八格全给） | section（只给一格）',
              },
              'section': param(
                'string',
                'scope 为 section 时必填，取格名之一'
                    '（who/focus/mood/worries/values/preferences/patterns/open），'
                    '≤$kPortraitMaxSectionChars 字符',
              ),
              'asOf': param(
                'string',
                '取哪一天：ISO 8601 带偏移（如 2026-11-15T10:00:00+08:00）',
              ),
            },
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String scope =
              ToolArgs.optEnum(args, 'scope', kPortraitScopes, 'summary')!;
          final String? sectionRaw = ToolArgs.optString(args, 'section');
          if (scope == 'section') {
            if (sectionRaw == null) {
              throw const ArgumentErrorLite(
                ToolErrorCodes.missingArgument,
                'section',
              );
            }
            if (sectionRaw.length > kPortraitMaxSectionChars) {
              throw const ArgumentErrorLite(
                ToolErrorCodes.badArgument,
                'section',
              );
            }
            if (!kPortraitCellOrder.contains(sectionRaw)) {
              throw const ArgumentErrorLite(
                ToolErrorCodes.badArgument,
                'section',
              );
            }
          }
          DateTime? asOfParsed;
          final String? asOfRaw = ToolArgs.optString(args, 'asOf');
          if (asOfRaw != null) {
            final DateTime? parsed = DateTime.tryParse(asOfRaw);
            // 不带偏移的时刻会被按本地时间解释，而画像按本地日归档——那样
            // 「哪一天」就取决于运行机器的时区，所以直接拒。
            if (parsed == null || !_hasUtcOffset(asOfRaw)) {
              throw const ArgumentErrorLite(
                ToolErrorCodes.badArgument,
                'asOf',
              );
            }
            asOfParsed = parsed.toUtc();
          }
          final DateTime at = asOfParsed ?? port.now();
          final PortraitView view = await port.resolve(at);
          final List<PortraitSectionView> visible = _visibleSections(
            view,
            scope,
            sectionRaw,
          );
          return ToolResult.ok(<String, Object?>{
            'portraitId': view.portraitId,
            'revision': view.revision,
            'date': view.dateKey,
            'covered': view.covered,
            'message': view.message,
            'status': view.status,
            'carried': view.carried,
            'sections': <Object?>[
              for (final PortraitSectionView section in visible)
                section.toJson(),
            ],
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: PortraitToolNames.timeline,
          family: RouterToolFamilies.portrait,
          description:
              '按时间区间列出画像写入事件（每天一条快照事件），支持游标分页。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'from': param('string', '区间起点（含）：ISO 8601 带偏移'),
              'to': param('string', '区间终点（不含）：ISO 8601 带偏移，不得早于起点'),
              'limit': param(
                'integer',
                '条数上限 1–$kPortraitTimelineMaxLimit，默认 $kPortraitTimelineDefaultLimit',
              ),
              'cursor': param('string', '上一页的 nextCursor（不透明串，原样回传）'),
            },
            required: const <String>['from', 'to'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String fromRaw = ToolArgs.needStringNamed(args, 'from', 'from');
          final String toRaw = ToolArgs.needStringNamed(args, 'to', 'to');
          final DateTime from = _parseOffsetInstant(fromRaw, 'from');
          final DateTime to = _parseOffsetInstant(toRaw, 'to');
          if (to.isBefore(from)) {
            throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'to');
          }
          final int limit = _boundedInt(
            args,
            'limit',
            min: 1,
            max: kPortraitTimelineMaxLimit,
            fallback: kPortraitTimelineDefaultLimit,
          );
          final int offset = _cursorOffset(args);
          // 区间按「本地日」折算：画像按本地日归档，起止点折到当日零点，
          // 否则「from 含、to 不含」会随运行机器的时区漂移（半个昼夜的偏差）。
          final DateRange range = DateRange(_localDayStart(from), _localDayStart(to));
          final PortraitDayPage page = await port.dayPage(
            range,
            offset: offset,
            limit: limit,
          );
          final List<Object?> events = <Object?>[
            for (final PortraitDayView item in page.items) item.toJson(),
          ];
          // 本页一条都没产出（列出来却读不回来）时游标按整页步进，
          // 否则会卡在同一页反复空转。
          final int step = page.items.isEmpty ? limit : page.items.length;
          final String? nextCursor = page.hasMore ? 'o:${offset + step}' : null;
          return ToolResult.ok(<String, Object?>{
            'events': events,
            'nextCursor': nextCursor,
            'from': from.toUtc().toIso8601String(),
            'to': to.toUtc().toIso8601String(),
            'dayCount': page.totalDays,
          });
        },
      ),
    ];


/// 某个时刻所在的本地日零点（画像按本地日归档，区间边界也按本地日折算）。
DateTime _localDayStart(DateTime at) {
  final DateTime local = at.toLocal();
  return DateTime(local.year, local.month, local.day);
}

/// scope 裁剪：只挑格，不动格内文字。
///
/// 未覆盖（该日过期或缺档）一律空数组：作废正文不给。
List<PortraitSectionView> _visibleSections(
  PortraitView view,
  String scope,
  String? sectionRaw,
) {
  if (!view.covered) return const <PortraitSectionView>[];
  switch (scope) {
    case 'summary':
      return view.sections
          .where((PortraitSectionView section) => section.text.isNotEmpty)
          .toList(growable: false);
    case 'section':
      return view.sections
          .where(
            (PortraitSectionView section) => section.sectionId == sectionRaw,
          )
          .toList(growable: false);
    default:
      return List<PortraitSectionView>.of(view.sections);
  }
}

/// ISO 8601 时刻必须带偏移（Z 或 ±HH:MM），否则一律 bad_argument。
bool _hasUtcOffset(String raw) =>
    RegExp(r'(Z|[+-]\d{2}:?\d{2})$').hasMatch(raw);

/// 解析带偏移的时刻；不带偏移或解析不出都是 bad_argument。
DateTime _parseOffsetInstant(String raw, String name) {
  final DateTime? parsed = DateTime.tryParse(raw);
  if (parsed == null || !_hasUtcOffset(raw)) {
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
  }
  return parsed.toUtc();
}

/// 有界整数：越界一律 bad_argument，不夹取。
///
/// 夹取会把「模型要 1000 条」悄悄改成 100 条，模型以为拿到全部——那比报错糟。
int _boundedInt(
  Map<String, Object?> args,
  String name, {
  required int min,
  required int max,
  required int fallback,
}) {
  final int? raw = ToolArgs.optInt(args, name);
  if (raw == null) return fallback;
  if (raw < min || raw > max) {
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
  }
  return raw;
}

/// 游标：不透明串，形态是 o:<已取条数>；非法即 bad_argument。
int _cursorOffset(Map<String, Object?> args) {
  final String? cursor = ToolArgs.optString(args, 'cursor');
  if (cursor == null) return 0;
  final RegExpMatch? match = RegExp(r'^o:(\d+)$').firstMatch(cursor);
  if (match == null) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'cursor');
  }
  final int? offset = int.tryParse(match.group(1)!);
  if (offset == null || offset < 0) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'cursor');
  }
  return offset;
}

/// T13 画像端口的生产实现（直接包数据层的画像存储）。
///
/// 三态的唯一来源是数据层的解析方法，工具层不自己判「今天有没有画像」——
/// 判两份就会漂移，而漂移的后果是「明明没有却说有」。
final class PortraitToolPortImpl implements PortraitPort {
  PortraitToolPortImpl({
    required String personaKey,
    required MemoryStore store,
    DateTime Function()? clock,
    bool Function()? readAllowSharedPortrait,
  })  : _store = PortraitStore(
          personaKey: personaKey,
          store: store,
          clock: clock,
        ),
        _personaKey = personaKey,
        _clock = clock ?? DateTime.now,
        _sharedPortraitChecker = readAllowSharedPortrait;

  final PortraitStore _store;
  final String _personaKey;
  final DateTime Function() _clock;
  final bool Function()? _sharedPortraitChecker;

  @override
  DateTime now() => _clock();

  @override
  Future<PortraitView> resolve(DateTime at) async {
    if (!(_sharedPortraitChecker?.call() ?? true)) {
      return const PortraitView(
        covered: false,
        message: '当前伙伴未开启共享用户背景，暂无共享画像。',
        carried: false,
      );
    }
    final ResolvedPortrait resolved = await _store.resolve(at);
    final PortraitSnapshot? snapshot = resolved.snapshot;
    if (snapshot == null) {
      return PortraitView(
        covered: resolved.covered,
        message: resolved.message,
        carried: resolved.carried,
      );
    }
    final String dateKey = snapshot.dateKey;
    final String portraitId = portraitObjectId(_personaKey, dateKey);
    if (!resolved.covered) {
      // 该日快照已过期：标识位照给，正文不给。
      return PortraitView(
        covered: false,
        message: resolved.message,
        portraitId: portraitId,
        revision: snapshot.revision,
        dateKey: dateKey,
        status: snapshot.status,
        carried: snapshot.carried,
      );
    }
    final List<PortraitSectionView> sections = <PortraitSectionView>[];
    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> statements =
          snapshot.grid[cell] ?? const <PortraitStatement>[];
      sections.add(
        PortraitSectionView(
          sectionId: cell,
          text: PortraitStore.cellText(statements),
          sourceIds: _dedupIds(
            statements.expand((PortraitStatement s) => s.evidenceRefs),
          ),
          updatedAt: snapshot.updatedAt.isEmpty ? null : snapshot.updatedAt,
        ),
      );
    }
    return PortraitView(
      covered: true,
      message: resolved.message,
      portraitId: portraitId,
      revision: snapshot.revision,
      dateKey: dateKey,
      status: snapshot.status,
      carried: snapshot.carried,
      sections: sections,
    );
  }

  @override
  Future<PortraitDayPage> dayPage(
    DateRange range, {
    required int offset,
    required int limit,
  }) async {
    if (!(_sharedPortraitChecker?.call() ?? true)) {
      return const PortraitDayPage(
        items: <PortraitDayView>[],
        hasMore: false,
        totalDays: 0,
      );
    }
    final List<DateTime> days = await _store.list(range);
    final int totalDays = days.length;
    final List<PortraitDayView> items = <PortraitDayView>[];
    for (final DateTime day in days.skip(offset).take(limit)) {
      final PortraitSnapshot? snapshot = await _store.read(day);
      // 列出来却读不回来（文件被并发删）的一天：跳过且不补位，不伪造事件。
      if (snapshot == null) continue;
      final String dateKey = portraitDateKey(day);
      items.add(
        PortraitDayView(
          eventId: kPortraitEventIdPrefix + dateKey,
          atIso: day.toUtc().toIso8601String(),
          kind: snapshot.status == MemoryStatus.stale.wire
              ? kPortraitEventKindStale
              : kPortraitEventKindSnapshot,
          // 过期快照的来源已被撤回，给出来源等于把作废证据重新递出去。
          sourceIds: snapshot.status == MemoryStatus.stale.wire
              ? const <String>[]
              : _dedupIds(snapshot.evidenceRefs),
          revision: snapshot.revision,
          status: snapshot.status,
        ),
      );
    }
    return PortraitDayPage(
      items: items,
      hasMore: offset + limit < totalDays,
      totalDays: totalDays,
    );
  }
}

/// 来源对象 id 去重保序（同一份快照里同一对象可能多次出现）。
List<String> _dedupIds(Iterable<PortraitEvidenceRef> refs) {
  final List<String> out = <String>[];
  for (final PortraitEvidenceRef ref in refs) {
    if (!out.contains(ref.id)) out.add(ref.id);
  }
  return out;
}
