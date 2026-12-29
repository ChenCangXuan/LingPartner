import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/folio_tokens.dart';
import '../core/theme/partner_theme.dart';
import '../widgets/common/app_button.dart';
import 'partner_home_folio.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../core/theme/smooth_corner.dart';
import '../data/memory/date_range.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/portrait_store.dart';
import '../data/memory/portrait_types.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import 'runtime/app_runtime_container.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/primary_page_scaffold.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 时钟页要读的两类东西：窗口内的画像日期与快照、巩固日志。
///
/// 这是页内抽出的数据缝：默认实现 [_LayerClockSource] 读
/// [PartnerDataLayer]，用例注入假件。放在页文件里而不是数据层，是为了不
/// 给 lib/data 加只服务于一页的接口。
abstract interface class ClockSource {
  /// 窗口内**有文件**的那些日期（升序，不补齐空白日）。
  Future<List<DateTime>> portraitDays(DateRange range);

  /// 某一天的快照；该日没有文件时回 null，正文解析失败时抛
  /// [PortraitBodyFormatException]。
  Future<PortraitSnapshot?> portraitOn(DateTime date);

  /// 巩固日志（since 闭到当下）。
  Future<List<JournalEvent>> journal({DateTime? since});
}

/// 默认数据缝：把 [PartnerDataLayer] 的画像库与记忆库接到页面上。
class _LayerClockSource implements ClockSource {
  const _LayerClockSource({
    required this.portraits,
    required this.journalReader,
    required this.personaKey,
  });

  /// 画像库（页内自建的那一个，不复用 main.dart 里的局部量）。
  final PortraitStore portraits;

  /// 记忆库（只用来读 journal）。
  final MemoryStore journalReader;

  /// 当前人格键。
  final String personaKey;

  @override
  Future<List<DateTime>> portraitDays(DateRange range) => portraits.list(range);

  @override
  Future<PortraitSnapshot?> portraitOn(DateTime date) => portraits.read(date);

  @override
  Future<List<JournalEvent>> journal({DateTime? since}) =>
      journalReader.readJournal(personaKey, since: since);
}

/// 日期轴上的一个节点：单天，或连续多天合并成的区间。
///
/// [snapshot] 是节点首日的快照；区间内各天八格逐格相同（合并判据见
/// [PartnerClockPage.projectRanges]），所以区间共用一份。
class ClockAxisNode {
  const ClockAxisNode({
    required this.firstDay,
    required this.lastDay,
    required this.dayCount,
    required this.snapshot,
  });

  /// 区间首日（本地日零点）。
  final DateTime firstDay;

  /// 区间末日（本地日零点）；单天时与 [firstDay] 相同。
  final DateTime lastDay;

  /// 区间天数；空白节点恒为 1。
  final int dayCount;

  /// 画像快照；空白节点为 null。
  final PortraitSnapshot? snapshot;

  /// 读不出来的一天（没跑过，或该日文件读不出来）。
  bool get isBlank => snapshot == null;

  /// 是否单天节点。
  bool get isSingleDay => dayCount == 1;
}

/// 日记与时间轴页（契约 08 §8.7）。
///
/// 最近 30 天逐日一格；连续几天八格内容完全相同时，显示层把它们合并成
/// 一个区间（数据层不合并，也不写回任何库）。点区间先在轴下给一排日期
/// 胶囊，再展开那一天的八格——选中哪一天就渲染哪一天自己的快照。页尾是
/// 巩固记录两列：哪天跑过、产出什么，只写事实不写评分。
class PartnerClockPage extends StatefulWidget {
  const PartnerClockPage({super.key, this.source, this.embedded = false});

  /// 数据缝；为 null 时用 [partnerDataLayer] 现造默认实现。
  final ClockSource? source;

  /// 是否内嵌于伙伴主页（内嵌时不渲染外层顶栏与骨架）。
  final bool embedded;

  /// 窗口天数（契约 08 §8.7.1：最近 30 天）。
  static const int windowDays = 30;

  /// 匹配日记正文里偶发残留的工程引用尾标（如 `[episode:ep_01...]`），
  /// 渲染前统一剥离，避免原始编号混入自然语言段落。
  static final RegExp _rawRefTagPattern = RegExp(
    r'[ \t]*\[(?:episode|belief|impression|impression_relation|work_context|environment_fact|action_experience|memory|self_narrative|portrait):[^\]]+\]',
    caseSensitive: false,
  );

  /// 清洗单段日记正文或对比原文中的工程引用后缀。
  static String sanitizeDiaryText(String raw) {
    return raw.replaceAll(_rawRefTagPattern, '').trim();
  }

  /// 把逐日快照投影成日期轴节点。
  ///
  /// 合并判据三条同时成立才并成同一区间：两天在下标上相邻且**相差一天**、
  /// 两天都有快照、八格按 [kPortraitCellOrder] 逐格
  /// [PortraitStore.cellText] 全相等。空白日各占一格、不参与合并，也不被
  /// 邻日顶替。
  static List<ClockAxisNode> projectRanges({
    required List<DateTime> days,
    required Map<String, PortraitSnapshot?> snapshots,
  }) {
    final List<ClockAxisNode> nodes = <ClockAxisNode>[];
    int i = 0;
    while (i < days.length) {
      final PortraitSnapshot? snapshot = snapshots[portraitDateKey(days[i])];
      if (snapshot == null) {
        nodes.add(
          ClockAxisNode(
            firstDay: days[i],
            lastDay: days[i],
            dayCount: 1,
            snapshot: null,
          ),
        );
        i += 1;
        continue;
      }
      int j = i;
      while (j + 1 < days.length) {
        final DateTime next = days[j + 1];
        final PortraitSnapshot? nextSnapshot = snapshots[portraitDateKey(next)];
        if (next.difference(days[j]).inDays != 1) break;
        if (nextSnapshot == null) break;
        if (!_sameGridCells(snapshot, nextSnapshot)) break;
        j += 1;
      }
      nodes.add(
        ClockAxisNode(
          firstDay: days[i],
          lastDay: days[j],
          dayCount: j - i + 1,
          snapshot: snapshot,
        ),
      );
      i = j + 1;
    }
    return nodes;
  }

  /// 八格逐格比对：任一格文本不同即视为不同内容。
  static bool _sameGridCells(PortraitSnapshot a, PortraitSnapshot b) {
    for (final String cell in kPortraitCellOrder) {
      final String textA = PortraitStore.cellText(
        a.grid[cell] ?? const <PortraitStatement>[],
      );
      final String textB = PortraitStore.cellText(
        b.grid[cell] ?? const <PortraitStatement>[],
      );
      if (textA != textB) return false;
    }
    return true;
  }

  @override
  State<PartnerClockPage> createState() => _PartnerClockPageState();
}

/// 与上一个快照相比，哪几格的正文变了（逐格口径同 [PortraitStore.diff]）。
///
/// - [previous] 为 null 时返回空集：没有可比基准就不标「较上次更新」。
/// - 取语句一律 `grid[cell] ?? const <PortraitStatement>[]`，再交给
///   [PortraitStore.cellText] 比文本——比较口径只有这一份实现，页面不另写
///   标准化或比较方法，否则「这里说变了、判据说没变」会各说各话。
/// - 一侧该格没有内容、另一侧有内容，也算变化（空串与非空串天然不同）。
Set<String> diffPortraitCells(
  PortraitSnapshot current,
  PortraitSnapshot? previous,
) {
  if (previous == null) return const <String>{};
  final Set<String> changed = <String>{};
  for (final String cell in kPortraitCellOrder) {
    final String currentText = PortraitStore.cellText(
      current.grid[cell] ?? const <PortraitStatement>[],
    );
    final String previousText = PortraitStore.cellText(
      previous.grid[cell] ?? const <PortraitStatement>[],
    );
    if (currentText != previousText) changed.add(cell);
  }
  return changed;
}

/// 巩固记录的一行：某天最后一次巩固的时刻，加上当天命中的产出类目。
class _ClockRecord {
  const _ClockRecord({required this.at, required this.labels});

  final DateTime at;
  final List<String> labels;
}

/// L4 人物画像八格标题（中文人话闭集，顺序与 [kPortraitCellOrder] 一一对应）。
const Map<String, String> _kPortraitCellLabels = <String, String>{
  'who': '你是谁',
  'focus': '最近在关注',
  'mood': '状态和心情',
  'worries': '烦心事',
  'values': '最在乎的事',
  'preferences': '你的喜好',
  'patterns': '观察到的规律',
  'open': '还不了解的地方',
};

class _PartnerClockPageState extends State<PartnerClockPage> {
  double get _typeScale =>
      MediaQuery.textScalerOf(context).scale(PartnerTypography.caption) /
      PartnerTypography.caption;
  double get _axisHeight =>
      (PartnerTheme.sizeTouchTarget + AppSpacing.md) *
      _typeScale.clamp(1.0, double.infinity);
  double _axisNodeWidth(ClockAxisNode node, double viewport) {
    final scale = _typeScale.clamp(1.0, double.infinity);
    final minimum = (AppSpacing.space16 + AppSpacing.xs) * scale;
    final room = viewport - 2 * AppSpacing.pageMargin + AppSpacing.sm;
    final count = room ~/ (minimum + AppSpacing.sm);
    final one = count < 1 ? minimum : room / count - AppSpacing.sm;
    if (node.isSingleDay) return one;
    final range = (AppSpacing.space16 + AppSpacing.section) * scale;
    return range > one ? range : one;
  }

  /// 产出类目的固定顺序（契约 08 §8.7.3）。
  List<String> get _recordLabelOrder => <String>[
    '${PartnerCopy.pronoun}的自述',
    '近期状态印象',
    '人物画像',
    '记忆索引',
  ];

  final ScrollController _axisController = ScrollController();
  ClockSource? _source;
  bool _loading = true;
  bool _error = false;
  List<ClockAxisNode> _nodes = const <ClockAxisNode>[];
  Map<String, PortraitSnapshot?> _snapshots =
      const <String, PortraitSnapshot?>{};

  /// 文件在、但正文解析失败的那些日期键（[PortraitBodyFormatException]）。
  Set<String> _failedDays = const <String>{};
  List<_ClockRecord> _records = const <_ClockRecord>[];
  ClockAxisNode? _selectedNode;
  DateTime? _selectedDay;
  bool _gridFailed = false;

  /// 比较基准：选中节点往前最近一个非空节点的快照；没有就回 null。
  ///
  /// 在 [_select] / [_load] 里算好存下来，不在 build 里每帧扫节点表。
  PortraitSnapshot? _previousSnapshot;

  /// 相对前一个非空节点存在变化的轴节点下标集合（用于日期轴「更新」微标）。
  Set<int> _changedNodeIndices = const <int>{};

  /// 已展开前后对照的那些格；切节点与逐日切换都清空。
  Set<String> _expandedDiffCells = const <String>{};

  /// 是否展开暂无记录的空维度清单；切节点与逐日切换收起。
  bool _showEmptyCells = false;

  /// 每次切换伙伴或重加载递增，用于丢弃晚到的旧人格快照。
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    if (widget.source == null) {
      activeCompanionNotifier.addListener(_onActiveCompanionChanged);
    }
    final ClockSource? source = widget.source ?? _buildSource();
    _source = source;
    if (source == null) {
      _loading = false;
      _error = true;
      return;
    }
    _load();
  }

  @override
  void dispose() {
    if (widget.source == null) {
      activeCompanionNotifier.removeListener(_onActiveCompanionChanged);
    }
    _axisController.dispose();
    super.dispose();
  }

  void _onActiveCompanionChanged() {
    if (!mounted || widget.source != null) return;
    _loadGeneration++;
    final ClockSource? nextSource = _buildSource();
    _source = nextSource;
    setState(() {
      _loading = nextSource != null;
      _error = nextSource == null;
      _nodes = const <ClockAxisNode>[];
      _snapshots = const <String, PortraitSnapshot?>{};
      _failedDays = const <String>{};
      _records = const <_ClockRecord>[];
      _selectedNode = null;
      _selectedDay = null;
      _gridFailed = false;
      _previousSnapshot = null;
      _changedNodeIndices = const <int>{};
      _expandedDiffCells = const <String>{};
      _showEmptyCells = false;
    });
    if (nextSource != null) {
      _load();
    }
  }

  /// 页内自建画像库与记忆库；数据层没就绪回 null（走错误态）。
  ClockSource? _buildSource() {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return null;
    if (layer.personaKeys.isEmpty) return null;
    final String personaKey =
        CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
        layer.personaKeys.first;
    return _LayerClockSource(
      portraits: PortraitStore(
        personaKey: personaKey,
        store: layer.memoryStore,
      ),
      journalReader: layer.memoryStore,
      personaKey: personaKey,
    );
  }

  Future<void> _load() async {
    final ClockSource? source = _source;
    if (source == null) return;
    final int generation = ++_loadGeneration;
    if (mounted && (!_loading || _error)) {
      setState(() {
        _loading = true;
        _error = false;
      });
    }
    try {
      await _readWindow(source, generation);
    } catch (_) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loading = false;
        _error = true;
      });
    }
  }

  Future<void> _readWindow(ClockSource source, int generation) async {
    final DateTime now = DateTime.now();
    final DateTime day0 = DateTime(now.year, now.month, now.day);
    final DateRange window = DateRange(
      day0.subtract(const Duration(days: PartnerClockPage.windowDays - 1)),
      DateTime(now.year, now.month, now.day + 1),
    );
    // 轴的骨架是稠密的 30 个本地日零点：不能拿 PortraitStore.list 的返回当轴，
    // 否则隔了空白日的那几天会被错误合并。
    final List<DateTime> days = <DateTime>[
      for (int back = PartnerClockPage.windowDays - 1; back >= 0; back -= 1)
        DateTime(day0.year, day0.month, day0.day - back),
    ];
    final List<DateTime> listed = await source.portraitDays(window);
    if (!mounted || generation != _loadGeneration) return;
    final List<JournalEvent> events = await source.journal(
      since: day0.subtract(const Duration(days: PartnerClockPage.windowDays)),
    );
    final Set<String> listedKeys = <String>{
      for (final DateTime day in listed) portraitDateKey(day),
    };
    final Map<String, PortraitSnapshot?> snapshots =
        <String, PortraitSnapshot?>{};
    final Set<String> failed = <String>{};
    for (final DateTime day in days) {
      if (!mounted || generation != _loadGeneration) return;
      final String dateKey = portraitDateKey(day);
      if (!listedKeys.contains(dateKey)) {
        snapshots[dateKey] = null;
        continue;
      }
      try {
        snapshots[dateKey] = await source.portraitOn(day);
      } on Exception {
        // 文件在、正文读不出来：占一格空白，但该格仍可点开看「读不出来」。
        snapshots[dateKey] = null;
        failed.add(dateKey);
      }
    }
    final List<ClockAxisNode> nodes = PartnerClockPage.projectRanges(
      days: days,
      snapshots: snapshots,
    );
    // 重读保留选中的实际日期，即使它刚合并进了一个连续区间。
    final selected = _selectedDay;
    final sameDay = selected == null
        ? null
        : nodes
              .where(
                (n) =>
                    !selected.isBefore(n.firstDay) &&
                    !selected.isAfter(n.lastDay),
              )
              .firstOrNull;
    final initialNode =
        sameDay ??
        nodes.reversed.where((n) => !n.isBlank).firstOrNull ??
        nodes.reversed
            .where((n) => failed.contains(portraitDateKey(n.firstDay)))
            .firstOrNull;
    final initialDay = sameDay == null ? initialNode?.lastDay : selected;
    final Set<int> changedIndices = <int>{};
    PortraitSnapshot? lastNonBlank;
    for (int i = 0; i < nodes.length; i += 1) {
      final PortraitSnapshot? current = nodes[i].snapshot;
      if (current == null) continue;
      if (lastNonBlank != null &&
          diffPortraitCells(current, lastNonBlank).isNotEmpty) {
        changedIndices.add(i);
      }
      lastNonBlank = current;
    }
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _loading = false;
      _error = false;
      _nodes = nodes;
      _snapshots = snapshots;
      _failedDays = failed;
      _records = _groupRecords(events);
      _selectedNode = initialNode;
      _selectedDay = initialDay;
      _gridFailed =
          initialDay != null && failed.contains(portraitDateKey(initialDay));
      _previousSnapshot = _previousSnapshotOf(nodes, initialNode);
      _changedNodeIndices = changedIndices;
      _expandedDiffCells = const <String>{};
      _showEmptyCells = false;
    });
    _ensureAxisSelection();
  }

  void _ensureAxisSelection({bool onlyIfClipped = false}) {
    final nodes = _nodes;
    final selected = _selectedNode;
    final generation = _loadGeneration;
    final scrollIndex = selected == null
        ? nodes.length - 1
        : nodes.indexOf(selected);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _loadGeneration ||
          selected != _selectedNode ||
          !_axisController.hasClients ||
          scrollIndex < 0) {
        return;
      }
      final double viewport = _axisController.position.viewportDimension;
      double offset = AppSpacing.pageMargin;
      for (int i = 0; i < scrollIndex; i += 1) {
        offset += _axisNodeWidth(nodes[i], viewport) + AppSpacing.sm;
      }
      final double itemWidth = _axisNodeWidth(nodes[scrollIndex], viewport);
      final left = _axisController.offset;
      if (onlyIfClipped &&
          offset >= left &&
          offset + itemWidth <= left + viewport) {
        return;
      }
      final double maxScroll = _axisController.position.maxScrollExtent;
      final double target = scrollIndex == nodes.length - 1
          ? maxScroll
          : (offset + itemWidth / 2 - viewport / 2).clamp(0.0, maxScroll);
      // The exact slot extents are available after layout. A second deferred
      // jump could undo a drag that already began on the new viewport.
      if ((left - target).abs() > 0.5) _axisController.jumpTo(target);
    });
  }

  /// 数据层未就绪时点「重试」：先看数据层有没有就绪，再重读一次。
  void _retry() {
    if (_source == null) {
      final ClockSource? source = _buildSource();
      if (source == null) return;
      _source = source;
    }
    _load();
  }

  void _select(ClockAxisNode node) {
    setState(() {
      _selectedNode = node;
      _selectedDay = node.firstDay;
      _gridFailed = _failedDays.contains(portraitDateKey(node.firstDay));
      _previousSnapshot = _previousSnapshotOf(_nodes, node);
      _expandedDiffCells = const <String>{};
      _showEmptyCells = false;
    });
    _ensureAxisSelection(onlyIfClipped: true);
  }

  /// 区间内换一天：基准仍是「上一节点那份」，展开的对照清空。
  void _selectDay(DateTime day) {
    setState(() {
      _selectedDay = day;
      _gridFailed = _failedDays.contains(portraitDateKey(day));
      _expandedDiffCells = const <String>{};
      _showEmptyCells = false;
    });
  }

  /// 往前找最近一个非空节点作为比较基准；找不到回 null。
  ///
  /// 区间节点的 [ClockAxisNode.snapshot] 就是它那段里那一天的快照，所以基准
  /// 直接取该节点的 snapshot——与展开区当前快照取自同一条取值口径。
  static PortraitSnapshot? _previousSnapshotOf(
    List<ClockAxisNode> nodes,
    ClockAxisNode? node,
  ) {
    if (node == null || node.isBlank) return null;
    final int index = nodes.indexOf(node);
    if (index <= 0) return null;
    for (int i = index - 1; i >= 0; i -= 1) {
      final ClockAxisNode candidate = nodes[i];
      if (!candidate.isBlank) return candidate.snapshot;
    }
    return null;
  }

  /// 点胶囊：展开或收起这一格的对照区。
  void _toggleDiffCell(String cell) {
    setState(() {
      final Set<String> next = Set<String>.of(_expandedDiffCells);
      if (!next.remove(cell)) next.add(cell);
      _expandedDiffCells = next;
    });
  }

  String _buildSelectedDiaryCopyText() {
    final ClockAxisNode? node = _selectedNode;
    final DateTime? day = _selectedDay ?? node?.lastDay;
    if (node == null || day == null) return '';
    final PortraitSnapshot? snapshot =
        _snapshots[portraitDateKey(day)] ?? node.snapshot;
    if (snapshot == null) return '';
    final StringBuffer buf = StringBuffer()..writeln(_dayLabel(day));
    int sections = 0;
    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> statements =
          snapshot.grid[cell] ?? const <PortraitStatement>[];
      final List<String> texts = <String>[
        for (final PortraitStatement s in statements)
          if (PartnerClockPage.sanitizeDiaryText(s.text).isNotEmpty)
            PartnerClockPage.sanitizeDiaryText(s.text),
      ];
      if (texts.isEmpty) continue;
      sections += 1;
      buf
        ..writeln()
        ..writeln(_kPortraitCellLabels[cell] ?? cell);
      for (final String line in texts) {
        buf.writeln('- $line');
      }
    }
    return sections == 0 ? '' : buf.toString().trim();
  }

  Future<void> _copySelectedDiaryBody() async {
    final String payload = _buildSelectedDiaryCopyText();
    if (payload.isEmpty) {
      AppToast.show(context, message: '暂无可复制的正文内容', type: ToastType.warning);
      return;
    }
    await Clipboard.setData(ClipboardData(text: payload));
    if (!mounted) return;
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }

  @override
  Widget build(BuildContext context) {
    final Widget body = _buildBody(context);
    if (widget.embedded) {
      return KeyedSubtree(key: AutomationKeys.partnerClockPage, child: body);
    }
    final bool hasDiaryBody = _buildSelectedDiaryCopyText().isNotEmpty;
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerClockPage,
      title: '日记与时间轴',
      contentPadding: PageInset.none,
      menuItems: hasDiaryBody
          ? <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () => unawaited(_copySelectedDiaryBody()),
              ),
            ]
          : const <AppOverflowMenuItem>[],
      body: body,
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) {
      return Center(
        child: AppLoadingState(message: '正在读${PartnerCopy.pronoun}的日记'),
      );
    }
    if (_error) {
      return SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
        child: AppErrorState(
          title: '读不到${PartnerCopy.pronoun}的日记',
          description: _source == null ? '数据层还没就绪。' : '读取失败，请重试。',
          onRetry: _retry,
        ),
      );
    }
    final PartnerTokenColors tokens = context.tokenColors;
    final int recordedDays = _snapshots.values
        .where((PortraitSnapshot? s) => s != null)
        .length;
    final List<Widget> diary = _buildDiaryBlock(tokens);
    final List<Widget> children = <Widget>[
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.pageMargin,
          vertical: AppSpacing.md,
        ),
        child: FolioHeading(
          '${PartnerCopy.pronoun}的日记',
          note: '近 30 天 · $recordedDays 天有记',
        ),
      ),
      _buildDateAxis(tokens),
    ];
    if (diary.isNotEmpty) {
      children.add(const SizedBox(height: AppSpacing.sm));
      children.addAll(diary);
    }
    children.add(
      Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.xl,
          AppSpacing.pageMargin,
          AppSpacing.sm,
        ),
        child: FolioHeading(
          '记忆整理记录',
          note: _records.isEmpty ? null : '${_records.length} 条',
        ),
      ),
    );
    children.addAll(_buildRecords(tokens));
    return ListView(
      key: const PageStorageKey("partner.home.clock"),
      primary: false,
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      children: children,
    );
  }

  (double, double)? _axisLayout;

  Widget _buildDateAxis(PartnerTokenColors tokens) {
    return SizedBox(
      height: _axisHeight,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final layout = (bounds.maxWidth, _typeScale);
          if (_axisLayout != layout) {
            if (_axisLayout != null) _ensureAxisSelection();
            _axisLayout = layout;
          }
          // Recompute date and gap extents as one layout. A lazy viewport
          // cannot safely extrapolate mixed-width ranges from the visible days.
          final extents = <double>[
            for (final node in _nodes) ...[
              if (node != _nodes.first) AppSpacing.sm,
              _axisNodeWidth(node, bounds.maxWidth),
            ],
          ];
          return ListView.custom(
            key: AutomationKeys.partnerClockDateAxis,
            controller: _axisController,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            semanticChildCount: _nodes.length,
            itemExtentBuilder: (i, _) => i < extents.length ? extents[i] : null,
            childrenDelegate: _DateSlots(
              (_, i) => i.isOdd
                  ? const SizedBox.shrink()
                  : _buildAxisNode(
                      tokens,
                      _nodes[i ~/ 2],
                      i ~/ 2,
                      bounds.maxWidth,
                    ),
              extents,
            ),
          );
        },
      ),
    );
  }

  Widget _buildAxisNode(
    PartnerTokenColors tokens,
    ClockAxisNode node,
    int index,
    double viewport,
  ) {
    final String dateKey = portraitDateKey(node.firstDay);
    final bool hasSnapshot = node.snapshot != null;
    final bool isFailed = _failedDays.contains(dateKey);
    final bool tappable = hasSnapshot || isFailed;
    final bool selected = _selectedNode == node;
    final bool hasChanges = _changedNodeIndices.contains(index);
    final label = !node.isSingleDay
        ? '${node.dayCount}天'
        : isFailed
        ? '读不出'
        : hasChanges
        ? '更新'
        : hasSnapshot
        ? '已记录'
        : '无记录';
    final color = selected
        ? tokens.primaryText
        : tappable
        ? tokens.textPrimary
        : tokens.textSecondary;
    return Semantics(
      selected: selected,
      button: tappable,
      child: SizedBox(
        width: _axisNodeWidth(node, viewport),
        child: InkWell(
          key: ValueKey<String>(
            '${AutomationKeys.partnerClockDayPrefix}$dateKey',
          ),
          onTap: tappable ? () => _select(node) : null,
          customBorder: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(context.shape.listItemRadius),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                _rangeLabel(node),
                maxLines: 1,
                softWrap: false,
                style: PartnerTypography.monoNum(
                  color,
                  size: node.isSingleDay
                      ? PartnerTypography.bodyMedium
                      : PartnerTypography.label,
                  weight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
              const SizedBox(height: AppSpacing.half),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (hasChanges) ...[
                    Container(
                      width: AppSpacing.xs,
                      height: AppSpacing.xs,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: tokens.primary,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.half),
                  ],
                  Text(
                    label,
                    style: PartnerTypography.monoNum(
                      isFailed
                          ? SemanticColors.warningOf(context)
                          : selected
                          ? tokens.primaryText
                          : tokens.textSecondary,
                      size: PartnerTypography.caption,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : PartnerTheme.fast,
                width: selected ? AppSpacing.xl : 0,
                height: AppSpacing.half,
                color: tokens.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 轴下这一块：空态 / 日期胶囊 + 八格展开区 / 什么都不给（还没点）。
  List<Widget> _buildDiaryBlock(PartnerTokenColors tokens) {
    final ClockAxisNode? node = _selectedNode;
    if (node == null) {
      final bool hasSnapshot = _snapshots.values.any(
        (PortraitSnapshot? snapshot) => snapshot != null,
      );
      if (hasSnapshot) return const <Widget>[];
      return <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
          ),
          child: AppEmptyState(
            icon: AppIcons.calendarClock,
            title: '${PartnerCopy.pronoun}还没有记过日记',
            description: '记忆整理跑过之后，这里会一天一份。',
          ),
        ),
      ];
    }
    final DateTime day = _selectedDay ?? node.firstDay;
    final List<Widget> children = <Widget>[];
    if (!node.isSingleDay) {
      children.add(_buildPills(tokens, node, day));
      children.add(const SizedBox(height: AppSpacing.sm));
    }
    children.add(
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
        child: AppCard(
          selection: AppCardSelection.paper,
          inset: AppCardInset.none,
          child: Column(
            key: AutomationKeys.partnerClockGrid,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: _gridFailed
                ? _buildGridFailedBody(tokens)
                : _buildGridCells(tokens, node, day),
          ),
        ),
      ),
    );
    return children;
  }

  List<Widget> _buildGridFailedBody(PartnerTokenColors tokens) {
    return <Widget>[
      Row(
        children: <Widget>[
          Icon(
            AppIcons.error,
            size: AppIconSize.sm,
            color: SemanticColors.warningOf(context),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '这一天的内容读不出来',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            ),
          ),
        ],
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: AppButton(
          label: '重新读取',
          variant: AppButtonVariant.text,
          onPressed: _retry,
        ),
      ),
    ];
  }

  Widget _buildPills(
    PartnerTokenColors tokens,
    ClockAxisNode node,
    DateTime day,
  ) {
    final String selectedKey = portraitDateKey(day);
    final BorderRadius pillRadius = BorderRadius.circular(
      context.shape.radiusSm,
    );
    final List<Widget> pills = <Widget>[];
    for (int i = 0; i < node.dayCount; i += 1) {
      final DateTime each = DateTime(
        node.firstDay.year,
        node.firstDay.month,
        node.firstDay.day + i,
      );
      final String dateKey = portraitDateKey(each);
      final bool isSelected = dateKey == selectedKey;
      pills.add(
        Material(
          color: isSelected ? tokens.primaryTint1 : tokens.surfaceBase,
          shape: SmoothRectangleBorder(borderRadius: pillRadius),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey<String>(
              '${AutomationKeys.partnerClockPillPrefix}$dateKey',
            ),
            onTap: () => _selectDay(each),
            customBorder: SmoothRectangleBorder(borderRadius: pillRadius),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                _dayLabel(each),
                style: PartnerTypography.monoNum(
                  isSelected ? tokens.primaryText : tokens.textSecondary,
                  size: PartnerTypography.label,
                  weight: isSelected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              '连续 ${node.dayCount} 天观察一致，可点选单日查看',
              style: TextStyle(
                fontSize: PartnerTypography.label,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.s1_5),
            Wrap(
              spacing: AppSpacing.s1_5,
              runSpacing: AppSpacing.s1_5,
              children: pills,
            ),
          ],
        ),
      ),
    );
  }

  /// 展开区内容：人文衬线日期头 + 已记录计数微胶囊 + 有内容维度 + 折叠收纳的空维度。
  ///
  /// 与上一份快照相比变了的格，在格标题行右上角挂一枚紧凑平面「较上次更新」
  /// [AppInfoPill]；点它就地展开内缩的「上次 / 这次」对照卡。
  List<Widget> _buildGridCells(
    PartnerTokenColors tokens,
    ClockAxisNode node,
    DateTime day,
  ) {
    final PortraitSnapshot? snapshot =
        _snapshots[portraitDateKey(day)] ?? node.snapshot;
    final Set<String> changedCells = snapshot == null
        ? const <String>{}
        : diffPortraitCells(snapshot, _previousSnapshot);

    final List<String> visibleCells = <String>[];
    final List<String> emptyCells = <String>[];
    final Map<String, List<String>> sanitizedByCell = <String, List<String>>{};
    int filledCount = 0;

    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> statements =
          snapshot?.grid[cell] ?? const <PortraitStatement>[];
      final List<String> texts = <String>[
        for (final PortraitStatement s in statements)
          if (PartnerClockPage.sanitizeDiaryText(s.text).isNotEmpty)
            PartnerClockPage.sanitizeDiaryText(s.text),
      ];
      sanitizedByCell[cell] = texts;
      final bool hasContent = texts.isNotEmpty;
      if (hasContent) filledCount += 1;
      if (hasContent || changedCells.contains(cell)) {
        visibleCells.add(cell);
      } else {
        emptyCells.add(cell);
      }
    }

    final List<Widget> cells = <Widget>[];
    for (final String cell in visibleCells) {
      final List<String> texts = sanitizedByCell[cell] ?? const <String>[];
      final bool changed = changedCells.contains(cell);
      final bool diffExpanded = changed && _expandedDiffCells.contains(cell);
      if (cells.isNotEmpty) {
        cells.add(const SizedBox(height: AppSpacing.lg));
      }
      cells.add(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Wrap(
              spacing: AppSpacing.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                _buildCellTitle(tokens, cell),
                if (changed) ...<Widget>[
                  AppInfoPill(
                    icon: diffExpanded
                        ? AppIcons.chevronUp
                        : AppIcons.gitCompare,
                    label: '较上次更新',
                    tone: AppInfoPillTone.primary,
                    onTap: () => _toggleDiffCell(cell),
                  ),
                ],
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (texts.isEmpty)
                  const AppEmptyState(
                    size: EmptyStateSize.inline,
                    showIcon: false,
                    title: '这一项今天暂无记录',
                  )
                else
                  for (int i = 0; i < texts.length; i += 1) ...<Widget>[
                    if (i > 0) const SizedBox(height: AppSpacing.xs),
                    partnerRichMarkdownText(
                      context,
                      texts[i],
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ],
              ],
            ),
            if (diffExpanded) _buildDiffCompare(tokens, cell, snapshot),
          ],
        ),
      );
    }

    return <Widget>[
      const SizedBox(height: AppSpacing.lg),
      Wrap(
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: AppSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                _dayLabel(day),
                style: FolioTokens.number(tokens.primaryText),
              ),
              Text('的你', style: FolioTokens.heading(tokens)),
            ],
          ),
          Text('已记录 $filledCount/8 项', style: FolioTokens.caption(tokens)),
        ],
      ),
      const SizedBox(height: AppSpacing.md),
      if (cells.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Text(
            '这一天还没有写下具体观察',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        )
      else
        ...cells,
      if (emptyCells.isNotEmpty) ...<Widget>[
        const SizedBox(height: AppSpacing.lg),
        _buildEmptyCellsFold(tokens, emptyCells),
      ],
    ];
  }

  Widget _buildEmptyCellsFold(
    PartnerTokenColors tokens,
    List<String> emptyCells,
  ) {
    final BorderRadius radius = BorderRadius.circular(
      context.shape.listItemRadius,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Material(
          color: tokens.primaryTint1,
          shape: SmoothRectangleBorder(borderRadius: radius),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => setState(() => _showEmptyCells = !_showEmptyCells),
            customBorder: SmoothRectangleBorder(borderRadius: radius),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.s2_5,
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _showEmptyCells
                          ? '收起其余 ${emptyCells.length} 个暂无记录的维度'
                          : '其余 ${emptyCells.length} 个维度暂无记录 · 展开查看',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                  Icon(
                    _showEmptyCells ? AppIcons.chevronUp : AppIcons.chevronDown,
                    size: AppIconSize.xs,
                    color: tokens.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_showEmptyCells) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.s1_5,
            children: <Widget>[
              for (final String cell in emptyCells)
                AppInfoPill(
                  label: '${_kPortraitCellLabels[cell] ?? cell} · 暂无',
                  tone: AppInfoPillTone.tertiary,
                  compact: true,
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// 一格的中文标题（八格闭集，人文衬线）。
  Widget _buildCellTitle(PartnerTokenColors tokens, String cell) {
    return Text(
      _kPortraitCellLabels[cell] ?? cell,
      style: PartnerTypography.cardTitle(
        tokens,
        size: PartnerTypography.bodyMedium,
      ),
    );
  }

  /// 一格的前后对照：「上次：」+ 上次正文，「这次：」+ 本次正文。
  ///
  /// 两侧都走 [partnerRichMarkdownText] 与 [PartnerClockPage.sanitizeDiaryText]；
  /// 任一侧取不到正文就如实写那侧没有内容，不拿另一侧顶替。
  Widget _buildDiffCompare(
    PartnerTokenColors tokens,
    String cell,
    PortraitSnapshot? current,
  ) {
    return Container(
      margin: const EdgeInsets.only(top: AppSpacing.sm),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: tokens.primaryTint1,
        radius: context.shape.listItemRadius,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _buildDiffSide(
            tokens,
            '上次：',
            PartnerClockPage.sanitizeDiaryText(
              _cellTextOf(_previousSnapshot, cell),
            ),
            '这一格上次还没有内容',
          ),
          Divider(
            height: AppSpacing.lg,
            thickness: AppSpacing.dividerWidth,
            color: tokens.dividerLine,
          ),
          _buildDiffSide(
            tokens,
            '这次：',
            PartnerClockPage.sanitizeDiaryText(_cellTextOf(current, cell)),
            '这一格这次没有内容',
          ),
        ],
      ),
    );
  }

  /// 对照区的一侧：小标题 + 正文（或如实说明这侧没有内容）。
  Widget _buildDiffSide(
    PartnerTokenColors tokens,
    String title,
    String text,
    String emptyHint,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          title,
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            fontWeight: FontWeight.w600,
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (text.isEmpty)
          Text(
            emptyHint,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              height: AppSpacing.textLineHeightCompact,
              color: tokens.textTertiary,
            ),
          )
        else
          partnerRichMarkdownText(
            context,
            text,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              height: AppSpacing.textLineHeightCompact,
              color: tokens.textPrimary,
            ),
          ),
      ],
    );
  }

  /// 一格正文：与 [PortraitStore.cellText] 同一口径，页面不另写拼接。
  static String _cellTextOf(PortraitSnapshot? snapshot, String cell) =>
      PortraitStore.cellText(
        snapshot?.grid[cell] ?? const <PortraitStatement>[],
      );

  List<Widget> _buildRecords(PartnerTokenColors tokens) {
    if (_records.isEmpty) {
      return <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
          ),
          child: AppEmptyState(
            compact: true,
            title: '还没有整理过记忆',
            description: '${PartnerCopy.pronoun}每天会自己整理一次。',
          ),
        ),
      ];
    }
    final TextStyle headerStyle = TextStyle(
      fontSize: PartnerTypography.label,
      fontWeight: FontWeight.w500,
      color: tokens.textTertiary,
    );
    final List<Widget> rows = <Widget>[
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.s2_5,
        ),
        child: Row(
          children: <Widget>[
            Expanded(flex: 2, child: Text('哪天跑过', style: headerStyle)),
            const SizedBox(width: AppSpacing.sm),
            Expanded(flex: 3, child: Text('产出什么', style: headerStyle)),
          ],
        ),
      ),
      Divider(
        height: AppSpacing.dividerWidth,
        thickness: AppSpacing.dividerWidth,
        color: tokens.dividerLine,
      ),
    ];
    for (int i = 0; i < _records.length; i += 1) {
      final _ClockRecord record = _records[i];
      if (i > 0) {
        rows.add(
          Divider(
            height: AppSpacing.dividerWidth,
            thickness: AppSpacing.dividerWidth,
            indent: AppSpacing.dividerIndent,
            endIndent: AppSpacing.dividerIndent,
            color: tokens.dividerLine,
          ),
        );
      }
      rows.add(
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.md,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                flex: 2,
                child: Text(
                  _stamp(record.at),
                  style: PartnerTypography.monoNum(
                    tokens.textSecondary,
                    size: PartnerTypography.uiSmall,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                flex: 3,
                child: Text(
                  record.labels.isEmpty ? '例行检查' : record.labels.join('、'),
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              const AppInfoPill(
                label: '已整理',
                tone: AppInfoPillTone.primary,
                compact: true,
              ),
            ],
          ),
        ),
      );
    }
    return <Widget>[
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
        child: AppCard(
          selection: AppCardSelection.paper,
          inset: AppCardInset.none,
          child: Column(
            key: AutomationKeys.partnerClockRecords,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: rows,
          ),
        ),
      ),
    ];
  }

  /// 巩固记录按本地日聚合：同一天只出一行（取最晚的那条的时刻），
  /// 产出类目按固定顺序去重后用「、」连接。
  List<_ClockRecord> _groupRecords(List<JournalEvent> events) {
    final Map<String, DateTime> latest = <String, DateTime>{};
    final Map<String, Set<String>> labels = <String, Set<String>>{};
    for (final JournalEvent event in events) {
      if (event.actorKind != 'consolidation') continue;
      final DateTime at = event.at.toLocal();
      final String dateKey = portraitDateKey(at);
      final DateTime? previous = latest[dateKey];
      if (previous == null || at.isAfter(previous)) latest[dateKey] = at;
      final String? label = _recordLabel(event.path);
      if (label == null) continue;
      labels[dateKey] ??= <String>{};
      labels[dateKey]!.add(label);
    }
    final List<String> dateKeys = latest.keys.toList()..sort();
    final List<_ClockRecord> records = <_ClockRecord>[];
    for (final String dateKey in dateKeys.reversed) {
      final Set<String> found = labels[dateKey] ?? const <String>{};
      records.add(
        _ClockRecord(
          at: latest[dateKey]!,
          labels: <String>[
            for (final String label in _recordLabelOrder)
              if (found.contains(label)) label,
          ],
        ),
      );
    }
    return records;
  }

  /// 由 journal 行里的路径段派生产出类目；不归四类的返回 null（不计）。
  static String? _recordLabel(String path) {
    for (final String segment in path.split('/')) {
      final MemoryArea? area = MemoryArea.bySegment(segment);
      if (area == null) continue;
      final String? label = _labelOf(area);
      if (label != null) return label;
    }
    return null;
  }

  static String? _labelOf(MemoryArea area) {
    switch (area) {
      case MemoryArea.selfNarrative:
        return '${PartnerCopy.pronoun}的自述';
      case MemoryArea.selfState:
        return '近期状态印象';
      case MemoryArea.portrait:
        return '人物画像';
      case MemoryArea.memoryIndex:
        return '记忆索引';
      case MemoryArea.soul:
      case MemoryArea.episodes:
      case MemoryArea.impressions:
      case MemoryArea.beliefs:
      case MemoryArea.workContext:
      case MemoryArea.environmentFacts:
      case MemoryArea.actionExperience:
      case MemoryArea.journal:
        return null;
    }
  }

  /// MM-DD HH:mm（本地时）。
  static String _stamp(DateTime at) {
    final String month = at.month.toString().padLeft(2, '0');
    final String day = at.day.toString().padLeft(2, '0');
    final String hour = at.hour.toString().padLeft(2, '0');
    final String minute = at.minute.toString().padLeft(2, '0');
    return '$month-$day $hour:$minute';
  }

  /// 节点标题：同日 MM/DD，跨日 MM/DD–MM/DD（中间是 U+2013）。
  static String _rangeLabel(ClockAxisNode node) {
    final String first = _dayLabel(node.firstDay);
    if (node.isSingleDay) return first;
    return '$first–${_dayLabel(node.lastDay)}';
  }

  /// MM/DD：日期键的月日部分。
  static String _dayLabel(DateTime day) {
    return portraitDateKey(day).substring(5).replaceAll('-', '/');
  }
}

class _DateSlots extends SliverChildBuilderDelegate {
  _DateSlots(super.builder, List<double> slots)
    : extent = slots.fold<double>(0, (sum, width) => sum + width),
      super(childCount: slots.length, semanticIndexCallback: _halfIndex);

  static int? _halfIndex(Widget _, int index) =>
      index.isEven ? index ~/ 2 : null;

  final double extent;

  @override
  double estimateMaxScrollOffset(
    int first,
    int last,
    double start,
    double end,
  ) => extent;
}
