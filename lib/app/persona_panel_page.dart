import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:path/path.dart' as p;

import '../core/extensions/context_extension.dart';
import '../core/logging/app_logger.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../core/theme/smooth_corner.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart' show BackingMode, MemoryType;
import '../data/memory/portrait_types.dart' show portraitDateKey;
import '../devtest/automation_keys.dart';
import '../partner/persona_panel.dart';
import '../widgets/common/app_bottom_sheet.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../widgets/common/app_empty_state.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'persona_panel_chrome.dart';
part 'persona_panel_revision.dart';

/// 十段标准自我认知键的优雅中文标题映射（未知键回退原键，保持兼容性）。
const Map<String, String> _kNarrativeSectionTitles = <String, String>{
  'identity': '自我认知',
  'voice': '说话风格',
  'relationship': '相处默契',
  'working_style': '协作方式',
  'values': '看重的事',
  'boundaries': '边界与分寸',
  'current_focus': '近期关注',
  'recent_growth': '近期成长',
  'open_questions': '待厘清的事',
  'commitments': '许下的承诺',
};

String _narrativeSectionTitle(String sectionKey) =>
    _kNarrativeSectionTitles[sectionKey] ?? sectionKey;

/// 人格面板（契约 `03` §3.7.1–§3.7.4、`07` §7.6；验收 G13、G14）。
///
/// ## 这一页要回答三件事
///
/// 1. **伙伴现在认为自己是什么样**（§3.7.1 可读）——
///    每段显示 `status` / `revision` / `updated_at` / 正文 / `evidence_refs`；
/// 2. **每条引用能点回原始 L3 记录并看到 revision**——
///    §3.7.1 硬要求：「做不到点回证据的可见不算可见」；
/// 3. **用户可以改，但走修订提案**（§3.7.3）——
///    带读取时基线，基线过期给稳定冲突，不静默覆盖。
///
/// ## 两条呈现纪律（§3.7.1 额外展示）
///
/// - `stale` 段**以可见标记呈现而非隐藏**：用户有权知道伙伴对自己哪部分没把握；
/// - `retracted` 段**进入历史列表而非消失**（规则六）。
class PersonaPanelPage extends StatefulWidget {
  const PersonaPanelPage({
    super.key,
    this.sections,
    this.store,
    this.personaKey,
    this.onEditSection,
    this.embedded = false,
  });

  /// 静态注入的分段（测试用；生产模式传 null 并改由 [store] 实时读取）。
  final List<NarrativeSection>? sections;

  /// 本地心智存储（生产入口：从 `self_narrative/` 读取并支持点开 L3 证据与修订）。
  final MemoryStore? store;

  /// 当前人格 key（与 [store] 成对传入）。
  final String? personaKey;

  /// 用户点「修改这一段」时的外部回调；不提供时使用独立修订页。
  final void Function(NarrativeSection section)? onEditSection;

  /// 内嵌于记忆档案页时为真：不画自己的顶栏与 Scaffold，由父级给有界高度。
  final bool embedded;

  @override
  State<PersonaPanelPage> createState() => _PersonaPanelPageState();
}

class _LoadedSectionMeta {
  const _LoadedSectionMeta({required this.relativePath, required this.doc});

  final String relativePath;
  final MemoryDocument doc;
}

class _EvidenceLookupResult {
  const _EvidenceLookupResult({required this.relativePath, required this.doc});

  final String relativePath;
  final MemoryDocument doc;
}

class _PersonaPanelPageState extends State<PersonaPanelPage> {
  static const List<MemoryArea> _l3LookupAreas = <MemoryArea>[
    MemoryArea.episodes,
    MemoryArea.impressions,
    MemoryArea.beliefs,
    MemoryArea.workContext,
    MemoryArea.environmentFacts,
    MemoryArea.actionExperience,
    MemoryArea.selfNarrative,
  ];

  List<NarrativeSection> _sections = const <NarrativeSection>[];
  Map<String, _LoadedSectionMeta> _metaByKey =
      const <String, _LoadedSectionMeta>{};
  bool _loading = false;
  String? _loadError;
  int _loadGeneration = 0;

  /// 来源代际：换人 / 换库时自增，正在打开的编辑页据此判断草稿还属不属于当前来源。
  final _SourceEpoch _sourceEpoch = _SourceEpoch();

  bool get _hasBackingStore =>
      widget.sections == null &&
      widget.store != null &&
      (widget.personaKey ?? '').isNotEmpty;

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void dispose() {
    // 面板卸载等于来源消失：代际当场失效，挂在根路由上的编辑页即使还活着，
    // 也不能再把草稿提交给一个已经不存在于眼前的来源。
    //
    // 这里**不销毁**通知器、也不立即通知：销毁会让编辑页之后来移除监听时撞断言，
    // 立即通知会在卸载（可能正处在构建期）里触发它的 setState。失效是静默的，
    // 提示留到帧后；草稿本身留在输入框里，用户仍可复制。
    _sourceEpoch.bumpSilently();
    _notifyEpochAfterFrame();
    super.dispose();
  }

  /// 把「来源已变」的提示挪到帧后，避免在构建期触发监听者的 setState。
  void _notifyEpochAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sourceEpoch.notifyAgain();
    });
  }

  @override
  void didUpdateWidget(covariant PersonaPanelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sections != oldWidget.sections ||
        widget.store != oldWidget.store ||
        widget.personaKey != oldWidget.personaKey) {
      _syncSource();
    }
  }

  void _syncSource() {
    _loadGeneration++;
    // 代际在这里就失效：编辑页的保存会立刻被拒，不用等通知送达。
    _sourceEpoch.bumpSilently();
    // 监听者的 setState 不能同步跑（本方法由 didUpdateWidget 调用，仍在构建期），
    // 提示留到帧后刷新。
    _notifyEpochAfterFrame();
    if (widget.sections != null) {
      _sections = widget.sections!;
      _metaByKey = const <String, _LoadedSectionMeta>{};
      _loading = false;
      _loadError = null;
      return;
    }
    if (_hasBackingStore) {
      // 换源先清空：新源读取失败时不能把上一个来源的分段留在屏幕上，
      // 否则错误提示下面挂着的仍是别人的自我描述。
      _sections = const <NarrativeSection>[];
      _metaByKey = const <String, _LoadedSectionMeta>{};
      _loading = true;
      _loadError = null;
      unawaited(_reloadFromStore());
      return;
    }
    _sections = const <NarrativeSection>[];
    _metaByKey = const <String, _LoadedSectionMeta>{};
    _loading = false;
    _loadError = null;
  }

  Future<void> _reloadFromStore({bool showLoading = true}) async {
    final MemoryStore? store = widget.store;
    final String personaKey = widget.personaKey ?? '';
    if (store == null || personaKey.isEmpty) return;
    final int loadGeneration = ++_loadGeneration;
    if (mounted && showLoading) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final List<String> paths = await store.listArea(
        personaKey,
        MemoryArea.selfNarrative,
      );
      final List<NarrativeSection> loaded = <NarrativeSection>[];
      final Map<String, _LoadedSectionMeta> metas =
          <String, _LoadedSectionMeta>{};
      for (final String relPath in paths) {
        final String? raw = await store.readRaw(personaKey, relPath);
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) continue;
        final NarrativeSection? section = _sectionFromDoc(
          doc,
          fallbackPersonaKey: personaKey,
        );
        if (section == null) continue;
        loaded.add(section);
        metas[_metaKey(section)] = _LoadedSectionMeta(
          relativePath: relPath,
          doc: doc,
        );
      }
      if (!mounted || loadGeneration != _loadGeneration) return;
      setState(() {
        _sections = loaded;
        _metaByKey = metas;
        _loading = false;
        _loadError = null;
      });
    } on Object catch (error) {
      // 类型进日志，用户只看到一句可执行的话（W1-4 门禁）。
      AppLogger.instance.w(
        '读取人格分段失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
      if (!mounted || loadGeneration != _loadGeneration) return;
      setState(() {
        _loading = false;
        _loadError = '读取本地人格分段失败，请重试或重启应用';
      });
    }
  }

  static String _metaKey(NarrativeSection section) =>
      '${section.sectionKey}#${section.revision}';

  /// 保存失败的固定人话（[MemoryErrorCode] 五码闭集 -> 用户能执行的一句话）。
  ///
  /// 为什么不把 [MemoryWriteException.detail] 直接显示：detail 是给开发者的稳定
  /// 短标识（如 field_missing:sources），对用户没有可执行信息；但也不能因此把
  /// 不可重试的冲突静默当成可重试（04 §4.3.2 的处置差异必须保留）。
  static String _writeFailureWord(MemoryErrorCode code) => switch (code) {
    MemoryErrorCode.conflict => '保存修订失败：盘上和刚才读到的不一样，刷新后再试',
    MemoryErrorCode.unavailable => '保存修订失败：现在写不进去，稍后再试',
    MemoryErrorCode.storageFull => '保存修订失败：这台设备的空间不够了，清理后重试',
    MemoryErrorCode.invalid ||
    MemoryErrorCode.unknownCommit => '保存修订失败：内容或引用不合要求',
  };

  static NarrativeSection? _sectionFromDoc(
    MemoryDocument doc, {
    required String fallbackPersonaKey,
  }) {
    final String? sectionKey = doc.sectionKey;
    if (sectionKey == null || sectionKey.trim().isEmpty) return null;
    final NarrativeStatus status =
        NarrativeStatus.tryParse(doc.status?.wire) ?? NarrativeStatus.candidate;
    final List<EvidenceRef> refs = <EvidenceRef>[];
    for (final Map<String, Object?> rawRef
        in doc.evidenceRefs ?? const <Map<String, Object?>>[]) {
      final EvidenceRef? parsed = EvidenceRef.tryParse(rawRef);
      if (parsed != null) refs.add(parsed);
    }
    final Object? updatedRaw = doc.frontMatter['updated_at'];
    final DateTime updatedAt = updatedRaw is String
        ? (DateTime.tryParse(updatedRaw) ?? DateTime.now())
        : DateTime.now();
    final double confidence = doc.confidence ?? 0.5;
    final bool userEdited =
        doc.frontMatter['was_user_edited'] == true ||
        (doc.baselineRevision ?? 0) > 0;
    return NarrativeSection(
      personaKey: doc.personaKey ?? fallbackPersonaKey,
      sectionKey: sectionKey,
      status: status,
      revision: doc.revision ?? 0,
      updatedAt: updatedAt,
      body: doc.body.trimRight(),
      evidenceRefs: refs,
      confidenceMilli: (confidence * 1000).round().clamp(0, 1000),
      wasUserEdited: userEdited,
    );
  }

  Future<void> _openEvidence(EvidenceRef ref) async {
    final MemoryStore? store = widget.store;
    final String personaKey = widget.personaKey ?? '';
    if (store == null || personaKey.isEmpty) {
      AppToast.show(context, message: '打开 ${ref.deepLink}');
      return;
    }
    _EvidenceLookupResult? found;
    bool readFailed = false;
    try {
      found = await _lookupEvidenceDocument(
        store: store,
        personaKey: personaKey,
        evidenceRef: ref,
      );
    } on Object catch (error) {
      readFailed = true;
      AppLogger.instance.w(
        '人格引用读取异常 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
    if (!mounted ||
        !identical(widget.store, store) ||
        widget.personaKey != personaKey) {
      return;
    }
    final body = found?.doc.body.trim() ?? '';
    await AppBottomSheet.show<void>(
      context,
      title: '证据详情',
      actions: body.isEmpty
          ? null
          : Builder(
              builder: (sheetContext) => AppButton(
                label: '复制正文',
                icon: AppIcons.copy,
                variant: AppButtonVariant.secondary,
                width: AppButtonWidth.fill,
                corner: AppButtonCorner.dialog,
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: body));
                  if (!sheetContext.mounted) return;
                  AppToast.show(
                    sheetContext,
                    message: '已复制正文',
                    type: ToastType.success,
                  );
                },
              ),
            ),
      child: _EvidenceDetailSheet(
        evidenceRef: ref,
        result: found,
        readFailed: readFailed,
      ),
    );
  }

  Future<_EvidenceLookupResult?> _lookupEvidenceDocument({
    required MemoryStore store,
    required String personaKey,
    required EvidenceRef evidenceRef,
  }) async {
    final List<MemoryArea> preferred = switch (evidenceRef.kind) {
      'episode' => const <MemoryArea>[MemoryArea.episodes],
      'impression' => const <MemoryArea>[MemoryArea.impressions],
      'belief' => const <MemoryArea>[MemoryArea.beliefs],
      _ => const <MemoryArea>[
        MemoryArea.workContext,
        MemoryArea.environmentFacts,
        MemoryArea.selfNarrative,
      ],
    };
    final List<MemoryArea> searchOrder = <MemoryArea>[
      ...preferred,
      for (final MemoryArea area in _l3LookupAreas)
        if (!preferred.contains(area)) area,
    ];
    for (final MemoryArea area in searchOrder) {
      final String candidatePath = '${area.segment}/${evidenceRef.id}.md';
      final String? raw = await store.readRaw(personaKey, candidatePath);
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc != null) {
        return _EvidenceLookupResult(relativePath: candidatePath, doc: doc);
      }
    }
    for (final MemoryArea area in searchOrder) {
      final List<String> paths = await store.listArea(personaKey, area);
      for (final String relPath in paths) {
        final String? raw = await store.readRaw(personaKey, relPath);
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc != null && doc.id == evidenceRef.id) {
          return _EvidenceLookupResult(relativePath: relPath, doc: doc);
        }
      }
    }
    return null;
  }

  Future<void> _handleEditSection(NarrativeSection section) async {
    if (widget.onEditSection != null) {
      widget.onEditSection!(section);
      return;
    }
    final MemoryStore? store = widget.store;
    final String personaKey = widget.personaKey ?? '';
    if (store == null || personaKey.isEmpty) return;
    final _LoadedSectionMeta? meta = _metaByKey[_metaKey(section)];
    // 代际在**打开这一刻**固定：A→B→A 换回来时人名、库都对得上，只有代际能
    // 说明「这不是同一次」，所以在途的保存不会被当成眼前这位的。
    final int openedEpoch = _sourceEpoch.value;
    bool currentSource() =>
        mounted &&
        _sourceEpoch.value == openedEpoch &&
        identical(widget.store, store) &&
        widget.personaKey == personaKey;
    final int? revision = await Navigator.of(context, rootNavigator: true)
        .push<int>(
          MaterialPageRoute<int>(
            fullscreenDialog: true,
            builder: (_) => _SectionRevisionPage(
              title: _narrativeSectionTitle(section.sectionKey),
              section: section,
              sourceEpoch: _sourceEpoch,
              save: (String draft) => _saveSectionRevision(
                store: store,
                personaKey: personaKey,
                section: section,
                meta: meta,
                proposedBody: draft,
                currentSource: currentSource,
              ),
            ),
          ),
        );
    if (revision == null || !currentSource()) return;
    // The write and refresh are separate. A failing reload cannot retry a write,
    // close a new route, or replace the ListView and its scroll position.
    await _reloadFromStore(showLoading: false);
    if (!mounted || !currentSource()) return;
    AppToast.show(context, message: '已保存修订（第 $revision 版）');
  }

  static Future<_SectionSaveOutcome> _saveSectionRevision({
    required MemoryStore store,
    required String personaKey,
    required NarrativeSection section,
    required _LoadedSectionMeta? meta,
    required String proposedBody,
    required bool Function() currentSource,
  }) async {
    const _SectionSaveOutcome noSource = _SectionSaveOutcome.rejected(
      '来源已离开或切换。本次未保存，可先复制草稿。',
      needsFreshSource: true,
    );
    const _SectionSaveOutcome unreadable = _SectionSaveOutcome.rejected(
      '读不到原分段或它已改变。本次未保存，草稿还在。',
      needsFreshSource: true,
    );
    if (!currentSource() || section.personaKey != personaKey) return noSource;
    final String relPath =
        meta?.relativePath ?? 'self_narrative/sn_${section.sectionKey}.md';
    try {
      final String? latestRaw = await store.readRaw(personaKey, relPath);
      final MemoryDocument? latestDoc = latestRaw == null
          ? null
          : MemoryDocument.tryParse(latestRaw);
      // A real zero-revision section supplied by a caller may have no file yet.
      // An already-read section must never turn a missing/corrupt file into a create.
      final bool firstCreation =
          latestRaw == null && meta == null && section.revision == 0;
      final NarrativeSection currentOnDisk;
      if (firstCreation) {
        currentOnDisk = section;
      } else {
        if (latestDoc == null ||
            latestDoc.personaKey != personaKey ||
            latestDoc.sectionKey != section.sectionKey ||
            latestDoc.revision == null ||
            latestDoc.revision! < 1 ||
            latestDoc.id == null ||
            latestDoc.type != MemoryType.selfNarrative ||
            (meta != null && meta.doc.id != latestDoc.id)) {
          return unreadable;
        }
        final NarrativeSection? decoded = _sectionFromDoc(
          latestDoc,
          fallbackPersonaKey: personaKey,
        );
        if (decoded == null) return unreadable;
        currentOnDisk = decoded;
      }

      final DateTime now = DateTime.now();
      final RevisionProposal proposal = RevisionProposal(
        proposalId: 'user-rev-${now.microsecondsSinceEpoch}',
        personaKey: section.personaKey,
        sectionKey: section.sectionKey,
        baselineRevision: section.revision,
        proposedBody: proposedBody,
        createdAt: now,
      );
      final ProposalVerdict verdict = PersonaPanel.judgeProposal(
        proposal: proposal,
        current: currentOnDisk,
      );
      if (!verdict.accepted) {
        return _SectionSaveOutcome.rejected(
          verdict.conflictMessage,
          needsFreshSource: verdict.outcome == ProposalOutcome.baselineStale,
        );
      }

      final NarrativeSection next = PersonaPanel.acceptProposal(
        proposal: proposal,
        current: currentOnDisk,
        at: now,
      );
      final int diskRev = latestDoc?.revision ?? currentOnDisk.revision;
      final Map<String, Object?> nextFm = <String, Object?>{
        if (latestDoc != null) ...latestDoc.frontMatter,
        'id': latestDoc?.id ?? 'sn_${next.sectionKey}',
        'persona_key': next.personaKey,
        'type': MemoryType.selfNarrative.wire,
        'revision': diskRev + 1,
        'updated_at': next.updatedAt.toIso8601String(),
        'status': next.status.wire,
        'backing_mode': BackingMode.retiring.wire,
        'section_key': next.sectionKey,
        'baseline_revision': currentOnDisk.revision,
        'evidence_refs': <Map<String, Object?>>[
          for (final EvidenceRef ref in next.evidenceRefs) ref.toJson(),
        ],
      };
      final List<String> existingSources =
          latestDoc?.sources ?? const <String>[];
      if (existingSources.isEmpty) {
        nextFm['sources'] = <String>['day:${portraitDateKey(next.updatedAt)}'];
      } else {
        nextFm['sources'] = existingSources;
      }

      final Set<String> knownObjectIds = <String>{};
      for (final MemoryArea area in _l3LookupAreas) {
        final List<String> areaPaths = await store.listArea(personaKey, area);
        for (final String path in areaPaths) {
          knownObjectIds.add(p.basenameWithoutExtension(path));
          final String? raw = await store.readRaw(personaKey, path);
          if (raw == null) continue;
          final MemoryDocument? doc = MemoryDocument.tryParse(raw);
          final String? id = doc?.id;
          if (id != null && id.isNotEmpty) knownObjectIds.add(id);
        }
      }
      final Set<String> knownSessionIds = <String>{};
      final Set<String> knownCauseIds = <String>{};
      for (final String s in (nextFm['sources'] as List<String>)) {
        if (s.startsWith('session:')) {
          final String rest = s.substring('session:'.length);
          knownSessionIds.add(rest.split('@').first);
        } else if (s.startsWith('event:')) {
          knownCauseIds.add(s.substring('event:'.length));
        }
      }

      if (!currentSource()) return noSource;
      final MemoryWriteResult written = await store.write(
        personaKey: personaKey,
        relativePath: relPath,
        frontMatter: nextFm,
        body: next.body,
        existingRevision: diskRev,
        extra: MemoryValidationContextExtra(
          knownObjectIds: knownObjectIds,
          knownCauseIds: knownCauseIds,
          knownSessionIds: knownSessionIds,
        ),
        actorKind: 'user',
        note: 'user_revision',
      );
      return _SectionSaveOutcome.saved(written.revision);
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        '人格分段保存被拒 code=${error.code.wire} detail=${error.detail}',
        tag: LogTag.ui,
      );
      return _SectionSaveOutcome.rejected(
        _writeFailureWord(error.code),
        needsFreshSource: error.code == MemoryErrorCode.conflict,
      );
    } on Object catch (error) {
      AppLogger.instance.w(
        '人格分段保存异常 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
      return const _SectionSaveOutcome.rejected('无法完成修订，请确认原文仍可打开。草稿没有丢失。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final PersonaPanelView view = PersonaPanel.project(_sections);
    final bool canEdit =
        widget.onEditSection != null ||
        (widget.store != null && (widget.personaKey ?? '').isNotEmpty);

    final Widget content = Expanded(
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                widget.embedded ? AppSpacing.sm : AppSpacing.md,
                AppSpacing.pageMargin,
                AppSpacing.xl,
              ),
              children: <Widget>[
                if (_loadError != null)
                  _Banner(
                    icon: AppIcons.error,
                    text: _loadError!,
                    isWarning: true,
                  ),
                if (view.markedCount > 0)
                  _Banner(
                    icon: AppIcons.info,
                    text:
                        '有 ${view.markedCount} 处伙伴对自己没把握（标为「不确定」）。'
                        '这些段落仍然有效，只是可能与近期状态有出入。',
                    isWarning: true,
                  ),
                if (view.hasUnverifiableSections)
                  _Banner(
                    icon: AppIcons.unlink,
                    text:
                        '有 ${view.unverifiableSectionKeys.length} 段缺少可核验的证据引用'
                        '（${view.unverifiableSectionKeys.map(_narrativeSectionTitle).join('、')}）。'
                        '这几段无法点回原始记录。',
                    isWarning: true,
                  ),
                if (view.current.isEmpty)
                  const AppEmptyState(
                    size: EmptyStateSize.section,
                    showIcon: false,
                    title: '伙伴还没有形成任何自我描述。这需要一段时间的相处。',
                  ),
                for (final NarrativeSection s in view.current) ...<Widget>[
                  _SectionCard(
                    section: s,
                    onOpenEvidence: _openEvidence,
                    onEdit: canEdit ? () => _handleEditSection(s) : null,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (view.history.isNotEmpty) ...<Widget>[
                  Divider(
                    height: AppSpacing.section,
                    thickness: AppSpacing.dividerWidth,
                    color: tokens.dividerLine,
                  ),
                  Row(
                    children: <Widget>[
                      Text(
                        '历史',
                        style: PartnerTypography.sectionTitleOf(tokens),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AppInfoPill(
                        label: '${view.history.length} 段',
                        tone: AppInfoPillTone.tertiary,
                        compact: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    '已撤回的段落留在这里，不会被删除（规则六：撤销而非删除）。',
                    style: TextStyle(
                      fontSize: PartnerTypography.uiSmall,
                      color: tokens.textTertiary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  for (final NarrativeSection s in view.history) ...<Widget>[
                    _SectionCard(
                      section: s,
                      dimmed: true,
                      onOpenEvidence: _openEvidence,
                      onEdit: canEdit ? () => _handleEditSection(s) : null,
                    ),
                    const SizedBox(height: AppSpacing.md),
                  ],
                ],
              ],
            ),
    );

    if (widget.embedded) {
      return KeyedSubtree(
        key: AutomationKeys.personaPanel,
        child: Column(children: <Widget>[content]),
      );
    }

    return Scaffold(
      key: AutomationKeys.personaPanel,
      // 契约 08 §8.17.3：统一顶栏，右侧唯一「更多」。
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '伙伴眼中的自己',
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () => unawaited(_copyBody(view)),
              ),
              if (_hasBackingStore)
                AppOverflowMenuItem(
                  icon: AppIcons.refresh,
                  label: '刷新',
                  onTap: () => unawaited(_reloadFromStore()),
                ),
            ],
          ),
          content,
        ],
      ),
    );
  }

  Future<void> _copyBody(PersonaPanelView view) async {
    final StringBuffer buf = StringBuffer();
    for (final NarrativeSection section in <NarrativeSection>[
      ...view.current,
      ...view.history,
    ]) {
      final String body = section.body.trim();
      if (body.isEmpty) continue;
      if (buf.isNotEmpty) buf.writeln();
      buf
        ..writeln(_narrativeSectionTitle(section.sectionKey))
        ..writeln(body);
    }
    final String payload = buf.toString().trim();
    if (payload.isEmpty) {
      AppToast.show(context, message: '暂无可复制的正文内容', type: ToastType.warning);
      return;
    }
    await Clipboard.setData(ClipboardData(text: payload));
    if (!mounted) return;
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }
}

class _EvidenceDetailSheet extends StatelessWidget {
  const _EvidenceDetailSheet({
    required this.evidenceRef,
    required this.result,
    required this.readFailed,
  });

  final EvidenceRef evidenceRef;
  final _EvidenceLookupResult? result;
  final bool readFailed;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final MemoryDocument? doc = result?.doc;
    final String bodyText = doc?.body.trim() ?? '';
    final String? summary = doc?.summary?.trim();
    // 记录标识可能很长，随正文一起滚动，给标题和关闭按钮留出空间。
    return Column(
      key: const ValueKey<String>('persona.evidence.surface'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '${evidenceRef.kind} ${evidenceRef.id}',
          style: PartnerTypography.cardTitle(
            tokens,
            size: PartnerTypography.titleMedium,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          '引用版本 v${evidenceRef.revision} · ${evidenceRef.deepLink}',
          style: PartnerTypography.monoNum(
            tokens.textSecondary,
            size: PartnerTypography.uiSmall,
          ),
        ),
        if (doc != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            '文件 ${result!.relativePath}'
            ' · 当前 v${doc.revision ?? '-'}'
            ' · 状态 ${_friendlyNarrativeStatus(doc.status?.wire)}',
            style: PartnerTypography.monoNum(
              tokens.textTertiary,
              size: PartnerTypography.label,
            ),
          ),
          Divider(
            height: AppSpacing.xl,
            thickness: AppSpacing.dividerWidth,
            color: tokens.dividerLine,
          ),
          if (summary != null && summary.isNotEmpty) ...<Widget>[
            Text(
              '摘要',
              style: PartnerTypography.sectionTitleOf(
                tokens,
                size: PartnerTypography.uiSmall,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              summary,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                height: AppSpacing.textLineHeightRelaxed,
                color: tokens.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          partnerRichMarkdownText(
            context,
            bodyText.isEmpty ? '（该记录正文为空）' : bodyText,
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              height: AppSpacing.textLineHeightRelaxed,
              color: tokens.textPrimary,
            ),
          ),
        ] else ...<Widget>[
          Divider(
            height: AppSpacing.xl,
            thickness: AppSpacing.dividerWidth,
            color: tokens.dividerLine,
          ),
          Text(
            readFailed ? '当前无法读取这条记录，返回后可以重试。' : '未找到该条记录的本地文件，可能已被清理或尚未生成。',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ],
    );
  }

  static String _friendlyNarrativeStatus(String? wire) => switch (wire) {
    'active' => '生效中',
    'draft' => '草稿',
    'superseded' => '已更新',
    'archived' => '已归档',
    'retiring' => '待替换',
    _ => '未知',
  };
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.section,
    required this.onOpenEvidence,
    this.onEdit,
    this.dimmed = false,
  });

  final NarrativeSection section;
  final void Function(EvidenceRef ref) onOpenEvidence;
  final VoidCallback? onEdit;

  /// 历史段（`retracted`）的视觉弱化：**只弱化视觉，不减少信息**。
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color bodyColor = dimmed ? tokens.textSecondary : tokens.textPrimary;
    return AppCard(
      inset: AppCardInset.standard,
      selection: dimmed ? AppCardSelection.soft : AppCardSelection.none,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  _narrativeSectionTitle(section.sectionKey),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.titleMedium,
                    color: dimmed ? tokens.textSecondary : tokens.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              _StatusChip(status: section.status),
              const SizedBox(width: AppSpacing.xs),
              AppInfoPill(
                label: '第 ${section.revision} 版',
                tone: AppInfoPillTone.tertiary,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            section.body.trim().isEmpty ? '（本段无正文）' : section.body,
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              height: AppSpacing.textLineHeightCompact,
              color: bodyColor,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '更新于 ${_formatTime(section.updatedAt)}'
            ' · 置信度 ${(section.confidenceMilli / 10).toStringAsFixed(0)}%',
            style: PartnerTypography.monoNum(
              tokens.textTertiary,
              size: PartnerTypography.label,
            ),
          ),
          if (section.wasUserEdited)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.half),
                    child: Icon(
                      AppIcons.userCheck,
                      size: AppIconSize.xxs,
                      color: tokens.primaryText,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      '这段由你亲自改过，伙伴不会自动改写它。',
                      style: TextStyle(
                        fontSize: PartnerTypography.uiSmall,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Divider(
            height: AppSpacing.lg,
            thickness: AppSpacing.dividerWidth,
            color: tokens.dividerLine,
          ),
          _EvidenceList(
            refs: section.evidenceRefs,
            userEdited: section.wasUserEdited,
            onOpenEvidence: onOpenEvidence,
          ),
          if (onEdit != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                label: '修改这一段',
                icon: AppIcons.edit,
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: onEdit,
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _formatTime(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)} '
      '${_two(t.hour)}:${_two(t.minute)}';

  static String _two(int v) => v.toString().padLeft(2, '0');
}

class _EvidenceList extends StatelessWidget {
  const _EvidenceList({
    required this.refs,
    required this.userEdited,
    required this.onOpenEvidence,
  });

  final List<EvidenceRef> refs;
  final bool userEdited;
  final void Function(EvidenceRef ref) onOpenEvidence;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (refs.isEmpty) {
      return Text(
        userEdited
            ? '这段是你设定的，没有证据引用——这是允许的：你的裁定优先于证据要求。'
            : '这段没有证据引用（不符合「可核验」要求，应当报告为缺陷）。',
        style: TextStyle(
          fontSize: PartnerTypography.uiSmall,
          height: AppSpacing.textLineHeightCompact,
          color: userEdited
              ? tokens.textSecondary
              : SemanticColors.errorOf(context),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '依据',
          style: TextStyle(
            fontSize: PartnerTypography.label,
            fontWeight: FontWeight.w500,
            color: tokens.textTertiary,
          ),
        ),
        const SizedBox(height: AppSpacing.s1_5),
        Wrap(
          spacing: AppSpacing.s1_5,
          runSpacing: AppSpacing.s1_5,
          children: <Widget>[
            for (final EvidenceRef r in refs)
              AppInfoPill(
                icon: AppIcons.link,
                label: '${r.kind} ${r.id} v${r.revision}',
                tone: AppInfoPillTone.secondary,
                onTap: () => onOpenEvidence(r),
              ),
          ],
        ),
      ],
    );
  }
}

/// 来源代际：换人 / 换库 / 面板卸载时加一，让开着的编辑页知道草稿已经过期。
///
/// 为什么不用 [ValueNotifier]：它的 setter 会**同步**通知监听者，而这里的失效
/// 发生在 didUpdateWidget / dispose 里，正处在构建期；同步通知会让编辑页当场
/// setState，撞上「构建中改状态」。所以值存在自己的整型字段里，赋值只改数、
/// 一个监听者都不叫；要提示时由调用方在帧后调 [notifyAgain]。
///
/// 仍然 implements [ValueListenable]：编辑页只需要读值和收通知，不需要写。
///
/// 不销毁、也不清监听者：编辑页挂在根路由上，可能比面板活得久，它在自己的
/// dispose 里还会来移除一次；直接销毁 [ChangeNotifier] 会撞断言。
class _SourceEpoch extends ChangeNotifier implements ValueListenable<int> {
  int _epoch = 0;

  @override
  int get value => _epoch;

  /// 只把代际加一，**不通知任何监听者**。
  ///
  /// 调用点在 didUpdateWidget / dispose 里，同步通知会让编辑页在构建期 setState。
  /// 值先失效（保存立刻被拒），提示由 [notifyAgain] 在帧后刷新。
  void bumpSilently() {
    _epoch++;
  }

  /// 值不变，只叫醒一次监听者：用于把提示刷新挪到帧后。
  void notifyAgain() {
    notifyListeners();
  }
}

/// 修订提案编辑弹窗：自持 [TextEditingController]，随弹窗路由退出动画彻底卸除后再销毁。
