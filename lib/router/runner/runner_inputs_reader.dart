/// 伙伴对话每轮的上下文输入读取器与注意力收件箱协调器。
///
/// 职责：
/// - 读取 Core Memory 索引（代际感知优先）、L0 正文、L1 叙事段与装配输入；
/// - 管理观察段队列与跨来源注意力收件箱的抽水、延后回队与上限丢弃留痕；
/// - 将可选的界面事项引用锚点解析并拼装到本轮用户侧输入。
library;

import '../../core/logging/app_logger.dart';
import '../../observe/care/care_presentation_binding.dart';
import '../../observe/observation_segment_inbox.dart';
import '../../partner/persona_renderer.dart';
import '../../ui/partner/partner_context_anchor.dart';
import '../assembly_inputs_source.dart';
import '../attention_inbox.dart';
import '../event_batch.dart';
import '../partner_context_anchor_resolver.dart';

/// 每轮对话的输入组装读取器与注意力队列协作者。
class RunnerInputsReader {
  RunnerInputsReader({
    this._coreMemoryIndexReader,
    this._coreMemoryIndexForGeneration,
    this._l0BodyReader,
    this._narrativeReader,
    this._inputsSource,
    this.inbox,
    this.attentionInbox,
    this.personaKey,
    this.contextAnchorResolver,
    this.onCarePresentationReady,
    this.onCareDecisionClosed,
  });

  /// 主动关怀候选真正进入模型本轮可见上下文前调用（展示前复查）。
  ///
  /// 返回 false 表示候选已失效（过期/改期/已恢复/暂停/免打扰），不应注入。
  final bool Function(String decisionId)? onCarePresentationReady;

  /// 关怀候选因模型沉默、延后超上限或回合后撤回而未展示时关闭（不计打扰）。
  final void Function(String decisionId, String reason)? onCareDecisionClosed;

  /// 同一条目连续被延后多少次后丢弃（丢弃必须留痕）。
  static const int maxDeferAttempts = 3;

  /// 延后计数表的上限（防无限增长的 Map 泄漏）。
  static const int maxDeferFailureKeys = 200;

  final Future<String> Function()? _coreMemoryIndexReader;
  final Future<String> Function(String generation)? _coreMemoryIndexForGeneration;
  final Future<String> Function()? _l0BodyReader;
  final Future<List<NarrativeSegment>> Function()? _narrativeReader;
  final AssemblyInputsSource? _inputsSource;

  /// 观察段队列（可为 null）。
  final ObservationSegmentInbox? inbox;

  /// 跨来源注意力收件箱（可为 null）。
  final AttentionInbox? attentionInbox;

  /// 本 Runner 所属人格。空值保持旧调用方的全量消费行为。
  final String? personaKey;

  /// 可选的界面事项引用锚点实时解析器。
  final PartnerContextAnchorResolver? contextAnchorResolver;

  final Map<String, int> _deferFailures = <String, int>{};
  final Map<String, AttentionItem> _inFlightCare = <String, AttentionItem>{};
  int _deferredDropped = 0;

  /// 因连续延后达到上限而被丢弃的条数（诊断用）。
  int get deferredDropped => _deferredDropped;

  /// 是否已注入 L0 正文读取器（用于人格输入可观测日志）。
  bool get hasL0BodyReader => _l0BodyReader != null;

  /// 读 Core Memory 段正文。失败退回空串，不阻断对话。
  ///
  /// 优先用代际感知的读取器，保证同代际内反复读逐字节一致。
  Future<String> readCoreMemoryIndex(String generationLabel) async {
    final Future<String> Function(String generation)? byGeneration =
        _coreMemoryIndexForGeneration;
    if (byGeneration != null) {
      try {
        return await byGeneration(generationLabel);
      } catch (error) {
        AppLogger.instance.w(
          'Core Memory 索引读取失败（代际感知） type=${error.runtimeType}',
          tag: LogTag.router,
        );
        return '';
      }
    }
    final Future<String> Function()? reader = _coreMemoryIndexReader;
    if (reader == null) return '';
    try {
      return await reader();
    } catch (error) {
      AppLogger.instance.w(
        'Core Memory 索引读取失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return '';
    }
  }

  /// 读 L0 锚点正文。失败退回空串，不阻断对话。
  Future<String> readL0Body() async {
    final Future<String> Function()? reader = _l0BodyReader;
    if (reader == null) return '';
    try {
      return await reader();
    } catch (error) {
      AppLogger.instance.w(
        'L0 正文读取失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return '';
    }
  }

  /// 读 L1 active 段。失败退回空表，不阻断对话。
  Future<List<NarrativeSegment>> readNarrative() async {
    final Future<List<NarrativeSegment>> Function()? reader = _narrativeReader;
    if (reader == null) return const <NarrativeSegment>[];
    try {
      return await reader();
    } catch (error) {
      AppLogger.instance.w(
        'L1 段读取失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return const <NarrativeSegment>[];
    }
  }

  /// 读装配期输入。失败或未注入时退回 [TurnInputs.empty]。
  Future<TurnInputs> readInputs({
    required DateTime now,
    required String request,
    required String generationLabel,
  }) async {
    final AssemblyInputsSource? source = _inputsSource;
    if (source == null) return TurnInputs.empty;
    try {
      return await source.read(
        now: now,
        request: request,
        generation: generationLabel,
      );
    } catch (error) {
      AppLogger.instance.w(
        '装配输入读取失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return TurnInputs.empty;
    }
  }

  /// 记录本轮已注入的召回记忆 ID（去重表按代际隔离）。
  void recordInjected({
    required String generationLabel,
    required List<String> ids,
  }) {
    _inputsSource?.recordInjected(generation: generationLabel, ids: ids);
  }

  /// 换代或显式开启新对话时清空已注入去重台账。
  void clearInputsLedger() {
    _inputsSource?.ledger.clear();
  }

  /// 取观察段队列的最新紧急对齐状态。
  String? latestUrgentAlignmentStatus() =>
      inbox?.latestUrgentAlignmentStatus();

  /// 从观察段队列与跨来源注意力收件箱取本轮条目，并翻成 Router 的 [AttentionItem]。
  ///
  /// 观察段在前、混合收件箱在后，保持既有优先级语义。
  List<AttentionItem> drainAttentionItems() {
    final ObservationSegmentInbox? box = inbox;
    final AttentionInbox? mixed = attentionInbox;
    if (box == null && mixed == null) return const <AttentionItem>[];
    return <AttentionItem>[
      if (box != null)
        for (final ObservationQueueEntry entry in box.drain())
          if (_admitObservationEntry(entry))
            _trackInFlight(_toAttentionItem(entry)),
      if (mixed != null)
        for (final AttentionItem item
            in (personaKey == null ? mixed.drain() : mixed.drainFor(personaKey!)))
          if (_admitAttentionItem(item)) item,
    ];
  }

  bool _admitAttentionItem(AttentionItem item) {
    if (!item.hasCareDecision) return true;
    if (!_admitByCarePresentation(item.careDecisionId!)) return false;
    _inFlightCare[item.id] = item;
    return true;
  }

  AttentionItem _trackInFlight(AttentionItem item) {
    if (item.hasCareDecision) _inFlightCare[item.id] = item;
    return item;
  }

  /// 关怀候选未展示而关闭（模型沉默、被其它回合顶替或延后丢弃），不计打扰。
  void closeCareDecisions(Iterable<AttentionItem> items, String reason) {
    final void Function(String, String) close =
        onCareDecisionClosed ??
        (String id, String reason) =>
            CarePresentationBinding.current?.closeUnpresented(id, reason);
    for (final AttentionItem item in items) {
      if (item.hasCareDecision) {
        _inFlightCare.remove(item.id);
        close(item.careDecisionId!, reason);
      }
    }
  }

  /// 已完成回合内交接（交展示面确认或工具气泡已确认）的候选，移出在途账本。
  void releaseInFlightCare(Iterable<AttentionItem> items) {
    for (final AttentionItem item in items) {
      _inFlightCare.remove(item.id);
    }
  }

  /// 回合失败或写回失败时，把本轮尚未展示的关怀候选退回注意力收件箱重试。
  ///
  /// 退回前不确认展示；下次取出时仍会先经 [onCarePresentationReady] 复查有效期与当前状态。
  void requeueCareForRetry(Iterable<AttentionItem> items) {
    final AttentionInbox? mixed = attentionInbox;
    final Set<String> existing = <String>{
      for (final AttentionItem item
          in mixed?.pendingItems ?? const <AttentionItem>[])
        item.id,
    };
    final List<AttentionItem> care = <AttentionItem>[
      for (final AttentionItem item in <AttentionItem>[
        ..._inFlightCare.values,
        ...items,
      ])
        if (item.hasCareDecision && existing.add(item.id)) item,
    ];
    _inFlightCare.clear();
    if (care.isEmpty) return;
    if (mixed != null) {
      mixed.requeue(care);
    } else {
      inbox?.requeueCareByIds(<String>[for (final AttentionItem c in care) c.id]);
    }
  }

  bool _admitObservationEntry(ObservationQueueEntry entry) {
    final String? decisionId = entry.decisionId;
    if (decisionId == null || decisionId.isEmpty) return true;
    return _admitByCarePresentation(decisionId);
  }

  bool _admitByCarePresentation(String decisionId) {
    final bool Function(String) check =
        onCarePresentationReady ??
        (String id) =>
            CarePresentationBinding.current?.checkPresentation(id) ?? true;
    return check(decisionId);
  }

  static AttentionItem _toAttentionItem(ObservationQueueEntry entry) {
    final String? decisionId = entry.decisionId;
    final bool isCare = decisionId != null && decisionId.isNotEmpty;
    return AttentionItem(
      id: entry.id,
      kind: AttentionKind.observationSegment,
      text: entry.text,
      arrivedAt: entry.arrivedAt,
      urgent: entry.urgent,
      careDecisionId: isCare ? decisionId : null,
      carePlanVersion: isCare ? (entry.planVersion ?? 1) : null,
      careOccurrenceId: isCare ? entry.taskIdRef : null,
    );
  }

  /// 把本轮没进上下文的条目放回收件箱；连续延后达到上限时丢弃并留痕。
  ///
  /// 普通条目与报告在调用时同步完成并返回 null；只有确实需要等待承诺
  /// 结算回调时才返回 Future，避免普通对话凭空多让出一个微任务。
  Future<void>? requeueDeferred(BatchResult batch) {
    releaseInFlightCare(batch.deferred);
    final List<AttentionItem> obsBack = <AttentionItem>[
      for (final AttentionItem item in batch.deferred)
        if (item.kind == AttentionKind.observationSegment) item,
    ];
    if (obsBack.isNotEmpty && attentionInbox != null) {
      final Set<String> keepIds = <String>{};
      for (final AttentionItem item in obsBack) {
        final int attempts = (_deferFailures[item.id] ?? 0) + 1;
        if (attempts > maxDeferAttempts) {
          _deferredDropped++;
          _deferFailures.remove(item.id);
          if (item.hasCareDecision) {
            attentionInbox?.forget(item.id);
            final void Function(String, String) close =
                onCareDecisionClosed ??
                (String id, String reason) =>
                    CarePresentationBinding.current?.closeUnpresented(
                      id,
                      reason,
                    );
            close(item.careDecisionId!, 'defer-limit');
          }
        } else {
          _deferFailures[item.id] = attempts;
          keepIds.add(item.id);
        }
      }
      attentionInbox!.requeue(<AttentionItem>[
        for (final AttentionItem item in obsBack)
          if (keepIds.contains(item.id)) item,
      ]);
    }
    final AttentionInbox? mixed = attentionInbox;
    if (mixed == null) return null;
    final List<AttentionItem> back = <AttentionItem>[
      for (final AttentionItem item in batch.deferred)
        if (item.kind != AttentionKind.observationSegment) item,
    ];
    if (back.isEmpty) return null;
    final List<AttentionItem> keep = <AttentionItem>[];
    final List<AttentionItem> settlements = <AttentionItem>[];
    for (final AttentionItem item in back) {
      final int attempts = (_deferFailures[item.id] ?? 0) + 1;
      if (attempts > maxDeferAttempts) {
        _deferredDropped++;
        _deferFailures.remove(item.id);
        AppLogger.instance.w(
          '注意力条目连续延后 $maxDeferAttempts 次后丢弃 id=${item.id} '
          'kind=${item.kind.wire} attempts=${attempts - 1}',
          tag: LogTag.router,
        );
        // 承诺不随普通条目静默丢弃：交回结算回调释放去重键并按退避重试。
        if (item.hasDeliverySettlement && !item.requeueOnFailure) {
          settlements.add(item);
        }
        continue;
      }
      if (_deferFailures.length >= maxDeferFailureKeys) {
        _deferFailures.clear();
      }
      _deferFailures[item.id] = attempts;
      keep.add(item);
    }
    void requeueKeep() {
      if (keep.isNotEmpty) mixed.requeue(keep);
    }
    if (settlements.isEmpty) {
      requeueKeep();
      return null;
    }
    return _notifySuppressed(
      settlements,
      logLabel: '延后丢弃结算回调异常',
      after: requeueKeep,
    );
  }

  /// 回合失败或被打断时，把带持久待投引用的报告退回同一收件箱。
  ///
  /// 只处理已有持久交付语义的条目；普通观察段与即时提醒维持原有生命周期。
  /// 与 [requeueDeferred] 同口径：无承诺结算回调时同步完成并返回 null。
  Future<void>? requeueDeliveryItems(Iterable<AttentionItem> items) {
    requeueCareForRetry(items);
    final AttentionInbox? mixed = attentionInbox;
    if (mixed == null) return null;
    final Set<String> pendingKeys = <String>{
      for (final AttentionItem item in mixed.pendingItems)
        _deliveryItemKey(item),
    };
    final List<AttentionItem> keep = <AttentionItem>[];
    final List<AttentionItem> settlements = <AttentionItem>[];
    for (final AttentionItem item in items) {
      if (!item.hasDeliverySettlement) continue;
      if (!item.requeueOnFailure) {
        settlements.add(item);
        continue;
      }
      if (pendingKeys.add(_deliveryItemKey(item))) keep.add(item);
    }
    void requeueKeep() {
      if (keep.isNotEmpty) mixed.requeue(keep);
    }
    if (settlements.isEmpty) {
      requeueKeep();
      return null;
    }
    return _notifySuppressed(
      settlements,
      logLabel: '交付失败结算回调异常',
      after: requeueKeep,
    );
  }

  Future<void> _notifySuppressed(
    List<AttentionItem> items, {
    required String logLabel,
    required void Function() after,
  }) async {
    try {
      for (final AttentionItem item in items) {
        try {
          await item.notifySettled(ReportSettlement.suppressed);
        } catch (error) {
          AppLogger.instance.w(
            '$logLabel type=${error.runtimeType}',
            tag: LogTag.router,
          );
        }
      }
    } finally {
      after();
    }
  }

  static String _deliveryItemKey(AttentionItem item) =>
      '${item.reportHostId?.trim() ?? ''}\u0000'
      '${item.personaKey?.trim() ?? ''}\u0000${item.id}';

  /// 若本轮携带 `@[Quote]` 界面事项锚点，在用户侧输入前实时拼装最新仓储详情。
  Future<String> resolveEffectiveUserText({
    required String text,
    required PartnerContextAnchor? effectiveAnchor,
  }) async {
    if (effectiveAnchor == null) return text;
    final PartnerContextAnchorResolver? resolver = contextAnchorResolver;
    final String anchorContext = resolver != null
        ? await resolver.resolve(effectiveAnchor)
        : PartnerContextAnchorResolver.formatFallback(effectiveAnchor);
    return text.trim().isEmpty ? anchorContext : '$anchorContext\n\n$text';
  }
}
