/// 她的记忆档案（W4 收轻；P4 改为四段透视图）。
///
/// 「档案」标签内由顶部 [AppSegmentedControl] 切换四个内联子视图（契约 `08`
/// §8.18.1）：底色与状态 / 自我认知 / 她的记忆 / 人物图谱。默认首段是
/// 「底色与状态」——L2 关系与基调数值卡 + L0 出厂固定锚点卡；维护区（可疑
/// 版本与清空记忆）折叠收纳在该段底部。
///
/// 每段各自滚动：外层只给有界高度（`Expanded`），段体自己拿 ListView /
/// 组件内部的滚动视图，**禁止**外层 `SingleChildScrollView` 包内层 `ListView`。
///
/// 只读边界（§8.18.2）：L0 只可查看不可编辑，L2 由算法重算，L1/L4 的写入仍只
/// 经巩固管线。本页唯一的写入动作仍是清空记忆：先给范围、二次确认，再按裁定
/// 十三删 `person_relations` 行与 `personas/<personaKey>/` 目录内容，随后重建
/// 同一套目录骨架——执行体已上提到 `settings/pages/memory_clear_runner.dart`。
///
/// 人格切换：订阅 `activeCompanionNotifier`；活跃人格变化时重解 personaKey、
/// 取消旧 `tableUpdates` 订阅、清 200ms 防抖、重读人物表并重读四段数据，异步
/// 回调带 key 校验，杜绝保活态串人格。
library;

import 'dart:async';

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, rootBundle;

import '../core/config/router_settings.dart';
import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/folio_tokens.dart';
import 'partner_home_folio.dart';
import '../core/theme/partner_typography.dart';
import '../data/db/databases.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/person_table.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../devtest/debug_switch.dart';
import '../partner/l0_anchor_reader.dart';
import '../partner/persona_prompt.dart';
import '../partner/self_state_reader.dart';
import '../partner/self_state_renderer.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_pill.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/common_copy.dart';
import '../widgets/common/primary_page_scaffold.dart';
import 'kept_unsnapshotted_page.dart';
import 'partner_fingerprint_foundation.dart';
import 'partner_memory_browser.dart';
import 'partner_page_scaffold.dart';
import 'partner_person_detail_page.dart';
import 'persona_panel_page.dart';
import 'runtime/app_runtime_container.dart';
import 'settings/pages/memory_clear_runner.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 关系词表（**唯一一份**，裁定十四逐字给定）。
///
/// 详情页不写第二份：详情页的关系词由本页传入。未知值统一显示「其他」，
/// 但行数据里的原值保持可查、不抛错。
const Map<String, String> kPersonRelationWords = <String, String>{
  'family': '家人',
  'friend': '朋友',
  'colleague': '同事',
  'partner': '伴侣',
  'pet': '宠物',
  'place': '地点',
  'other': '其他',
};

/// 关系原值转显示词；未知值回落「其他」。
String personRelationWord(String relation) =>
    kPersonRelationWords[relation] ?? '其他';

/// 清空失败时的两个固定副标题词（D-05）。
///
/// 用户要能分清「删不掉」与「删掉了但目录没建回来」：前者说明删库行/删目录
/// 这一步就没过，后者说明删掉了但骨架没建回来。两者都落在清空行的副标题上，
/// 入口同时置灰——停在这两个分支都说明盘上状态不是「已清空」。
const String kClearMemoryDeleteFailedNote = '部分旧文件未能清理完成，请稍后重试';
const String kClearMemoryRebuildFailedNote = '记忆目录未能重建完成，请稍后重试';

/// 人物图谱四类的段值（顺序即段内筛选胶囊顺序）。
const List<String> kPersonSegments = <String>[
  'people',
  'relation',
  'pet',
  'place',
];

/// 人物图谱四类的显示词（段值 → 词）。
const Map<String, String> kPersonSegmentWords = <String, String>{
  'people': '人',
  'relation': '关系',
  'pet': '宠物',
  'place': '地点',
};

/// 档案页四段（顺序即页面顺序，默认首段为 [foundation]）。
enum _ArchiveSection {
  /// 底色与状态：L2 数值卡 + L0 出厂锚点卡 + 底部折叠维护区。
  foundation,

  /// 自我认知：L1 十段（复用 [PersonaPanelPage] 的内嵌形态）。
  selfCognition,

  /// 她的记忆：L3 六类记忆浏览。
  memory,

  /// 人物图谱：人物表四类与下钻。
  people,
}

class PartnerFingerprintPage extends StatefulWidget {
  const PartnerFingerprintPage({
    super.key,
    this.personaKey,
    this.personTable,
    this.routerSettings,
    this.rebuildSkeleton,
    this.clock,
    this.readAsset,
    this.embedded = false,
  });

  /// 人格标识；缺省取已装配数据层的活跃人格。
  final String? personaKey;

  /// 人物表读取源；缺省按已装配数据层自建一份。
  final PersonTable? personTable;

  /// 模型配置缝。W5-2 之后本页不再向设置段转发（设置段各页自己读模型配置），
  /// 该缝按裁定保留给调用点，避免同笔改动构造签名面。
  final RouterSettings? routerSettings;

  /// 重建骨架的注入缝；返回 false 即视为重建不可靠（入口置灰）。
  final Future<bool> Function()? rebuildSkeleton;

  final DateTime Function()? clock;

  /// 人格资产读取缝（测试注入）；缺省走 `rootBundle.loadString`。
  final Future<String?> Function(String path)? readAsset;

  /// 是否内嵌于伙伴主页（内嵌时不渲染外层顶栏与骨架）。
  final bool embedded;

  @override
  State<PartnerFingerprintPage> createState() => _PartnerFingerprintPageState();
}

class _PartnerFingerprintPageState extends State<PartnerFingerprintPage> {
  bool _loading = true;
  bool _querying = false;
  bool _readFailed = false;
  int _readEpoch = 0;

  /// 外层四段（默认「底色与状态」）。
  _ArchiveSection _section = _ArchiveSection.foundation;

  /// 人物图谱段内部的四类筛选（语义仍是人 / 关系 / 宠物 / 地点）。
  String _segment = 'people';

  List<PersonRow> _rows = const <PersonRow>[];
  PartnerDataLayer? _layer;
  PersonTable? _table;
  String? _personaKey;
  StreamSubscription<Set<TableUpdate>>? _personsSubscription;
  Timer? _personsDebounce;
  bool _personsSubscribed = false;

  /// 清空失败后给用户看的固定副标题（非空即入口置灰）。null = 没失败过。
  String? _clearNote;

  /// 清空确认路由自持（换人 / 卸载按它精确移除）；代际换绑即自增，分清甲→乙→甲往返。
  Route<dynamic>? _clearConfirmRoute;
  int _sourceEpoch = 0;
  Future<bool> _askClearConfirm(String scope) async {
    Route<dynamic>? mine;
    final bool? ok = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (BuildContext ctx) {
        _clearConfirmRoute = mine = ModalRoute.of(ctx);
        return AppConfirmDialog(
          title: '清空记忆',
          content: '$scope\n${CommonCopy.irreversible}',
          confirmLabel: '我确认清空',
          cancelLabel: CommonCopy.cancel,
          destructive: true,
          irreversible: true,
          onConfirm: () => Navigator.of(ctx).pop(true),
        );
      },
    );
    if (identical(_clearConfirmRoute, mine)) _clearConfirmRoute = null;
    return ok ?? false;
  }

  void _closeClearConfirm() {
    final Route<dynamic>? route = _clearConfirmRoute;
    _clearConfirmRoute = null;
    final NavigatorState? nav = route?.navigator;
    if (route == null || !route.isActive || nav == null || !nav.mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (nav.mounted && route.isActive) nav.removeRoute(route);
    });
  }

  L0AnchorReadResult? _anchor;

  /// L2 状态快照的读取结果；null = 还没读完或数据层没就绪。
  SelfStateReadResult? _selfState;

  /// 首段两卡是否已经读完（false 时显示「正在读…」，不显示缺文件提示）。
  bool _foundationReady = false;

  /// 首段读数的代次：人格切换后旧的那趟回来必须丢弃。
  int _foundationGeneration = 0;

  DateTime _now() => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    activeCompanionNotifier.addListener(_onActiveCompanionChanged);
    _load();
  }

  Future<void> _load() async {
    final epoch = ++_readEpoch;
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    final PersonTable? table =
        widget.personTable ??
        (layer == null
            ? null
            : PersonTable(
                partnerDatabase: layer.partnerDatabase,
                clock: widget.clock,
              ));
    final String? key =
        widget.personaKey ??
        (layer == null
            ? null
            : CompanionProfileStore.resolveActiveKey(layer.personaKeys));
    // D68 造数口（非生产分支）：开关为真时按「没有表 / 没有 key」渲染既有错误态。
    // release 下 getter 恒假，此分支不可达；为假时行为与原来逐字节一致。
    final bool readFailure = debugFingerprintReadFailure;
    final PersonTable? effectiveTable = readFailure ? null : table;
    final String? effectiveKey = readFailure ? null : key;
    var failed = false;
    List<PersonRow> rows = const <PersonRow>[];
    if (effectiveTable != null && effectiveKey != null) {
      try {
        rows = await _loadSegment(effectiveTable, effectiveKey, _segment);
      } catch (_) {
        failed = true;
      }
    }
    if (!mounted || epoch != _readEpoch) return;
    setState(() {
      _layer = layer;
      _table = effectiveTable;
      _personaKey = effectiveKey;
      _rows = rows;
      _readFailed = failed;
      _querying = false;
      _loading = false;
    });
    _ensurePersonsSubscription();
    await _readFoundation();
  }

  /// 首段两卡：L0 锚点（只读资产）+ L2 状态快照（只读 front-matter）。
  ///
  /// 缺文件一律如实报，绝不补默认数值：L2 没有快照时界面写「尚未产生巩固
  /// 快照」，L0 读不到时写 `l0AnchorFailureWord` 的六档人话。
  Future<void> _readFoundation() async {
    final int generation = ++_foundationGeneration;
    final String? key = _personaKey;
    final PartnerDataLayer? layer = _layer;
    if (key == null) {
      if (!mounted) return;
      setState(() {
        _anchor = null;
        _selfState = null;
        _foundationReady = true;
      });
      return;
    }
    if (mounted) {
      setState(() {
        _anchor = null;
        _selfState = null;
        _foundationReady = false;
      });
    }
    L0AnchorReadResult anchor;
    try {
      anchor = await L0AnchorReader(
        readAsset:
            widget.readAsset ?? (String path) => rootBundle.loadString(path),
      ).read(key);
    } catch (_) {
      // 资产缺失时 rootBundle 直接抛：这是「没读到文件」，不是格式问题。
      anchor = const L0AnchorReadResult.failure(PersonaParseFailure.missing);
    }
    SelfStateReadResult? state;
    if (!mounted || generation != _foundationGeneration) return;
    if (layer != null) {
      state = await SelfStateReader.read(
        store: layer.memoryStore,
        personaKey: key,
      );
    }
    if (!mounted || generation != _foundationGeneration || key != _personaKey) {
      return;
    }
    setState(() {
      _anchor = anchor;
      _selfState = state;
      _foundationReady = true;
    });
  }

  /// 活跃人格切换：重解 personaKey、重建订阅、清防抖、重读四段。
  ///
  /// 构造时显式给了 personaKey 的调用点不跟随全局切换（那是调用方点名的人格）。
  @override
  void didUpdateWidget(PartnerFingerprintPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.personaKey != widget.personaKey ||
        oldWidget.personTable != widget.personTable) {
      _rebind();
    }
  }

  void _onActiveCompanionChanged() {
    if (widget.personaKey == null) _rebind();
  }

  void _rebind() {
    if (!mounted) return;
    _personsDebounce?.cancel();
    _personsSubscription?.cancel();
    _personsSubscribed = false;
    _foundationGeneration++;
    // 换人先收掉上一位的确认框：留着它，用户点「我确认清空」就清了下一位。
    _closeClearConfirm();
    _sourceEpoch++;
    setState(() {
      _loading = true;
      _personaKey = null;
      _table = null;
      _layer = null;
      _anchor = null;
      _selfState = null;
      _foundationReady = false;
      _rows = const <PersonRow>[];
      _segment = 'people';
      _clearNote = null;
    });
    unawaited(_load());
  }

  /// 人物表写入只通过共享库的 tableUpdates 上报。
  ///
  /// 订阅在首次读到有效表后才建立：注入的 personaKey/personTable 可能在首轮才
  /// 就绪，早订阅会绑到空表。200ms 窗口吸收一次写入里对多行人物记录的更新。
  void _ensurePersonsSubscription() {
    if (_personsSubscribed) return;
    final PersonTable? table = _table;
    if (table == null || !mounted) return;
    _personsSubscribed = true;
    final PartnerDatabase db = table.partnerDatabase;
    _personsSubscription = db
        .tableUpdates(TableUpdateQuery.onTable(db.personRelations))
        .listen((_) {
          _personsDebounce?.cancel();
          _personsDebounce = Timer(const Duration(milliseconds: 200), () {
            if (!mounted) return;
            unawaited(_reload());
          });
        });
  }

  /// 一段的取数口径：多值关系必须多次查询后合并，再按人物表口径重排截断。
  Future<List<PersonRow>> _loadSegment(
    PersonTable table,
    String personaKey,
    String segment,
  ) async {
    final List<String> relations = switch (segment) {
      'people' => const <String>['friend', 'colleague', 'other'],
      'relation' => const <String>['family', 'partner'],
      'pet' => const <String>['pet'],
      _ => const <String>['place'],
    };
    final DateTime now = _now();
    final List<PersonRow> all = <PersonRow>[];
    for (final String relation in relations) {
      all.addAll(await table.list(personaKey, relation: relation));
    }
    all.sort((PersonRow a, PersonRow b) => PersonRow.compare(a, b, now));
    if (all.length > PersonTable.defaultLimit) {
      return all.sublist(0, PersonTable.defaultLimit);
    }
    return all;
  }

  Future<void> _selectSegment(String value) async {
    if (value == _segment) return;
    setState(() {
      _segment = value;
      _rows = const <PersonRow>[];
      _querying = _table != null && _personaKey != null;
    });
    await _reload();
  }

  void _selectSection(_ArchiveSection value) {
    if (value == _section) return;
    setState(() => _section = value);
  }

  /// 重跑一次当前段的加载（**不带同值早退**）。
  ///
  /// 清空成功后必须走这条：行集虽然已就地置空，但「再读一次盘上的事实」
  /// 与「拿一份内存里的空表」不是一回事，靠 `_selectSegment(_segment)`
  /// 会被首行的同值早退拦掉，页面就再也不会真的重读。
  Future<void> _reload() async {
    final PersonTable? table = _table;
    final String? key = _personaKey;
    if (table == null || key == null) return;
    final epoch = ++_readEpoch;
    try {
      final rows = await _loadSegment(table, key, _segment);
      if (!mounted || epoch != _readEpoch) return;
      setState(() {
        _querying = _readFailed = false;
        _rows = rows;
      });
    } catch (_) {
      if (!mounted || epoch != _readEpoch) return;
      setState(() {
        _querying = false;
        _readFailed = true;
      });
    }
  }

  Future<void> _openPerson(PersonRow row) async {
    final table = _table;
    final key = _personaKey;
    final store = _layer?.memoryStore;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PartnerPersonDetailPage(
          row: row,
          relationWord: personRelationWord(row.relation),
          memoryStore: store,
          personaKey: key,
          personTable: table,
        ),
      ),
    );
  }

  // ---- 清空记忆（本页唯一写入动作，裁定三/十三）----

  /// 先给范围、二次确认，再把执行交给 `memory_clear_runner.dart`。
  Future<String?> _clearMemory() async {
    final PartnerDataLayer? layer = _layer;
    final PersonTable? table = _table;
    final String? key = _personaKey;
    if (layer == null || table == null || key == null) return null;
    final int epoch = _sourceEpoch;
    bool stillCurrent() =>
        mounted &&
        epoch == _sourceEpoch &&
        identical(layer, _layer) &&
        identical(table, _table) &&
        key == _personaKey;
    final String scope = await describeClearScope(
      layer: layer,
      table: table,
      personaKey: key,
    );
    if (!stillCurrent()) return null;
    final bool confirmed = await _askClearConfirm(scope);
    // 显式再写一次 mounted：来源判断收在闭包里，静态检查认不出「已经查过」。
    if (!mounted) return null;
    if (!confirmed || !stillCurrent()) return null;
    final ClearMemoryOutcome outcome = await runClearMemory(
      layer: layer,
      table: table,
      personaKey: key,
      context: context,
      rebuildSkeleton: widget.rebuildSkeleton,
    );
    if (!stillCurrent()) return null;
    switch (outcome) {
      case ClearMemoryOutcome.rebuildFailed:
        setState(() => _clearNote = kClearMemoryRebuildFailedNote);
        return null;
      case ClearMemoryOutcome.deleteFailed:
        // 删库行或删目录失败（裁定五）：词落副标题，入口一并置灰——停在这里
        // 说明盘上没清干净，再点一次只会重复同一个失败。
        setState(() => _clearNote = kClearMemoryDeleteFailedNote);
        return null;
      case ClearMemoryOutcome.cleared:
        setState(() {
          _clearNote = null;
          _rows = const <PersonRow>[];
        });
        await _reload();
        if (!stillCurrent()) return null;
        unawaited(_readFoundation());
        return '已清空，重进 App 生效';
    }
  }

  @override
  void dispose() {
    // 页面没了，确认框也不能留在别的页面上（否则点确认是对下一位执行）。
    _closeClearConfirm();
    activeCompanionNotifier.removeListener(_onActiveCompanionChanged);
    _personsDebounce?.cancel();
    _personsSubscription?.cancel();
    super.dispose();
  }

  String _buildArchiveCopyText() {
    final StringBuffer buf = StringBuffer();
    if (_section == _ArchiveSection.foundation) {
      final SelfStateView? stateView = _selfState?.view;
      if (stateView != null) {
        final String depthText =
            stateView.relationshipDepth?.toStringAsFixed(2) ?? '暂未算出';
        final String trustText = stateView.trust?.toStringAsFixed(2) ?? '暂未算出';
        buf
          ..writeln('关系与基调')
          ..writeln(
            '关系深浅 $depthText · '
            '信任度 $trustText · '
            '相处基调 ${SelfStateRenderer.toneLabel(stateView.tone)}',
          );
      }
      final L0AnchorView? anchorView = _anchor?.view;
      if (anchorView != null) {
        for (final L0AnchorSection section in anchorView.sections) {
          if (buf.isNotEmpty) buf.writeln();
          buf
            ..writeln(section.title)
            ..writeln(section.body.trim());
        }
      }
    } else if (_section == _ArchiveSection.people && _rows.isNotEmpty) {
      for (final PersonRow row in _rows) {
        final String rel = kPersonRelationWords[row.relation] ?? '其他';
        buf.writeln('${row.name}（$rel）');
      }
    }
    return buf.toString().trim();
  }

  Future<void> _copyArchiveBody() async {
    final String payload = _buildArchiveCopyText();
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
      // 水平页边距由各段自己承担（四段条走 [SegmentedPlacement.pageToolbar]
      // 自带左右 pageMargin，记忆浏览与自我认知两个子页也各自带内距）。
      // 这里若再包一层水平 pageMargin，四段条会吃两层内距：1080x2400 实机上
      // 每段只剩约 68dp 文字宽度，「底色与状态」被折成两行。
      return KeyedSubtree(
        key: AutomationKeys.partnerFingerprintPage,
        child: body,
      );
    }
    final bool hasCopyable = _buildArchiveCopyText().isNotEmpty;
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerFingerprintPage,
      title: '${PartnerCopy.pronoun}的记忆档案',
      // 水平内距由各段自己承担（四段条 / 记忆浏览 / 自我认知子页各带一份），
      // 骨架不再重复施加，否则四段条会吃两层内距而把首段标签挤成两行。
      contentPadding: PageInset.none,
      menuItems: hasCopyable
          ? <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () => unawaited(_copyArchiveBody()),
              ),
            ]
          : const <AppOverflowMenuItem>[],
      body: body,
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) {
      return const Center(child: AppLoadingState(message: '正在读人物表与设置'));
    }
    final sections = [
      const SegmentItem(value: _ArchiveSection.foundation, label: '底色与状态'),
      const SegmentItem(value: _ArchiveSection.selfCognition, label: '自我认知'),
      SegmentItem(
        value: _ArchiveSection.memory,
        label: '${PartnerCopy.pronoun}的记忆',
      ),
      const SegmentItem(value: _ArchiveSection.people, label: '人物图谱'),
    ];
    return Column(
      children: <Widget>[
        // 独立页与顶栏留出呼吸间距；内嵌于伙伴主页时紧接五标签，减少多层工具条堆叠感。
        if (!widget.embedded) const SizedBox(height: AppSpacing.xs),
        AppSegmentedControl.singleValue<_ArchiveSection>(
          key: AutomationKeys.partnerFingerprintSections,
          minSegmentWidth: folioSegmentWidth(
            context,
            sections.map((e) => e.label),
          ),
          segments: sections,
          selectedValue: _section,
          onValueChanged: _selectSection,
          placement: SegmentedPlacement.pageToolbar,
        ),
        // 每段各自滚动：外层只给有界高度，段体自己拿滚动视图。
        Expanded(child: _buildSection(context)),
      ],
    );
  }

  Widget _buildSection(BuildContext context) {
    switch (_section) {
      case _ArchiveSection.foundation:
        return PartnerFingerprintFoundationSection(
          key: ValueKey<String?>('partner-fingerprint-foundation:$_personaKey'),
          personaKey: _personaKey,
          layer: _layer,
          tableReady: _table != null,
          foundationReady: _foundationReady,
          onRetry: _load,
          selfState: _selfState,
          anchor: _anchor,
          clearNote: _clearNote,
          readAsset: widget.readAsset,
          onClearMemory: _clearMemory,
          loadKeptUnsnapshotted: _loadKeptUnsnapshotted,
          onOpenKeptUnsnapshotted: _openKeptUnsnapshotted,
          onOpenPersonaPanel: _openPersonaPanel,
        );
      case _ArchiveSection.selfCognition:
        return KeyedSubtree(
          key: AutomationKeys.partnerFingerprintNarrative,
          // 换人不换组件实例：面板自己在 didUpdateWidget 里换源并清空旧分段，
          // 开着的编辑页也能收到「来源已变」的通知。用 key 重建会把这些路径绕过去。
          child: PersonaPanelPage(
            store: _layer?.memoryStore,
            personaKey: _personaKey,
            embedded: true,
          ),
        );
      case _ArchiveSection.memory:
        return KeyedSubtree(
          key: AutomationKeys.partnerFingerprintMemory,
          // 同上：靠浏览器自己的 didUpdateWidget 换绑，才能顺带把甲开着的
          // 详情浮层收掉；用 key 重建会让旧浮层留在乙的页面上。
          child: PartnerMemoryBrowser(
            store: _layer?.memoryStore,
            personaKey: _personaKey,
          ),
        );
      case _ArchiveSection.people:
        return _buildPeopleSection(context);
    }
  }

  // ---- 人物图谱段：四类筛选胶囊 + 行 + 下钻 ----

  Widget _buildPeopleSection(BuildContext context) {
    final bool listReady = _table != null && _personaKey != null;
    return KeyedSubtree(
      key: AutomationKeys.partnerFingerprintGraph,
      child: Column(
        children: <Widget>[
          _buildGraphFilters(context),
          Expanded(
            child: ListView(
              key: AutomationKeys.partnerPersonList,
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.sm,
                AppSpacing.pageMargin,
                AppSpacing.lg,
              ),
              children: <Widget>[
                if (_querying)
                  const AppLoadingState(message: '正在读人物表')
                else if (!listReady || _readFailed)
                  AppErrorState(
                    title: '读不到人物表',
                    description: listReady ? '读取失败，请重试。' : '数据层还没就绪。',
                    onRetry: listReady ? _reload : _load,
                  )
                else if (_rows.isEmpty)
                  AppEmptyState(
                    compact: true,
                    title: '这一类还没有人',
                    description: '聊到的时候${PartnerCopy.pronoun}会记下来。',
                  )
                else
                  for (final row in _rows) ...[
                    if (row != _rows.first) const FolioRule(),
                    _buildRow(row),
                  ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 段内四类筛选：轻型横向胶囊（与「她的记忆」六类视觉统一，与顶层四段区分
  /// 层级）。key 仍是 [AutomationKeys.partnerPersonTabs]，语义仍是人/关系/宠物/地点。
  Widget _buildGraphFilters(BuildContext context) {
    return SingleChildScrollView(
      key: AutomationKeys.partnerPersonTabs,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.pageMargin,
        vertical: AppSpacing.xs,
      ),
      child: Row(
        spacing: AppSpacing.xs,
        children: <Widget>[
          for (final String segment in kPersonSegments)
            AppPill(
              label: kPersonSegmentWords[segment] ?? segment,
              tone: segment == _segment
                  ? AppPillTone.filterActive
                  : AppPillTone.filterIdle,
              onTap: () => _selectSegment(segment),
            ),
        ],
      ),
    );
  }

  /// 「可疑版本」计数（只读，取盘上现状）。数据层没就绪时抛，让设置段显示「读不到」。
  Future<List<MemoryRepairOutcome>> _loadKeptUnsnapshotted() async {
    final PartnerDataLayer? layer = _layer;
    final String? key = _personaKey;
    if (layer == null || key == null) {
      throw StateError('数据层还没就绪');
    }
    return layer.memoryStore.pendingKeptUnsnapshotted(key);
  }

  /// 直达伙伴自我认知面板（切断「档案 → 设置 → 记忆 → 档案」导航循环）。
  void _openPersonaPanel() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PersonaPanelPage(
          store: _layer?.memoryStore,
          personaKey: _personaKey,
        ),
      ),
    );
  }

  Future<void> _openKeptUnsnapshotted() async {
    final PartnerDataLayer? layer = _layer;
    final String? key = _personaKey;
    if (layer == null || key == null || !mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            KeptUnsnapshottedPage(store: layer.memoryStore, personaKey: key),
      ),
    );
  }

  Widget _buildRow(PersonRow row) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      key: ValueKey<String>(
        '${AutomationKeys.partnerPersonRowPrefix}${row.id}',
      ),
      selection: AppCardSelection.paper,
      inset: AppCardInset.none,
      onTap: () => _openPerson(row),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: FolioTokens.entrySpace),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(row.name, style: PartnerTypography.cardTitle(tokens)),
                  const SizedBox(height: AppSpacing.xs),
                  Wrap(
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.xs,
                    children: [
                      Text(
                        personRelationWord(row.relation),
                        style: FolioTokens.caption(tokens),
                      ),
                      Text(
                        '提过 ${row.mentionCount} 次',
                        style: FolioTokens.caption(tokens),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Icon(
              AppIcons.chevronRight,
              size: AppIconSize.xs,
              color: tokens.textTertiary,
            ),
          ],
        ),
      ),
    );
  }
}
