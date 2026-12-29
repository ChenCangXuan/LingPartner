import 'dart:async';

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/present_result.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_button.dart';
import '../../writechain/resolve_ui.dart';
import '../partner_write_flow.dart' show ConfirmCardPhase, ConfirmCardState;
import 'partner_card_parts.dart';
import 'partner_chat_view_models.dart';
import 'partner_collection.dart';
import 'partner_collection_items.dart'
    show CollectionDivider, CollectionEntry, CollectionFileLine;
import 'partner_delivery_stack.dart';
import 'partner_present_cards.dart';
import 'partner_todo_list.dart';

/// 同轮独立决定，按原消息顺序展示已核实的对象。调用方按整组消息给稳定的 key。
class PartnerMixedDelivery extends StatefulWidget {
  const PartnerMixedDelivery({
    super.key,
    required this.parts,
    required this.onConfirm,
    required this.onCancel,
    this.onOpenResult,
    this.openCollection,
    this.canOpenCollection,
    this.openRemoteCollection,
    this.receiptAction,
  });

  final List<PartnerMessage> parts;
  final ValueChanged<String> onConfirm, onCancel;
  final ValueChanged<PresentResult>? onOpenResult;
  final CollectionOpen? openCollection;
  final bool Function(CollectionOriginal)? canOpenCollection;
  final RemoteCollectionOpen? openRemoteCollection;
  final Widget? receiptAction;

  @override
  State<PartnerMixedDelivery> createState() => _PartnerMixedDeliveryState();
}

typedef _Tile = Widget Function(bool selected, VoidCallback focus);

class _PartnerMixedDeliveryState extends State<PartnerMixedDelivery> {
  // 回调不返回处理状态。这里只防连点，是否还能操作由当前消息决定。
  Timer? _decisionGuard;
  final _expanded = <String>{};

  @override
  void dispose() {
    _decisionGuard?.cancel();
    super.dispose();
  }

  void _decide(String id, bool confirm) {
    if (!mounted || id.trim().isEmpty || _decisionGuard != null) {
      return;
    }
    setState(() {
      _decisionGuard = Timer(kDoubleTapTimeout, () {
        if (mounted) {
          setState(() => _decisionGuard = null);
        }
      });
    });
    (confirm ? widget.onConfirm : widget.onCancel)(id);
  }

  @override
  Widget build(BuildContext context) {
    final results = <Object, _Tile>{};
    final pending = <Widget>[];
    final notices = <Widget>[];
    var failed = 0;
    var tasks = 0;
    for (final part in widget.parts) {
      if (!part.fromPartner || part.kind != PartnerMessageKind.finalReply) {
        continue;
      }
      final presented = part.presented;
      for (final result in presented) {
        if (results.containsKey(result.identity)) {
          continue;
        }
        if (result.kind == PresentKind.task) {
          tasks++;
        }
        results[result.identity] = (selected, focus) => Builder(
          builder: (context) => PartnerPresentCards.resultEntry(
            context,
            result,
            selected,
            focus,
            widget.onOpenResult,
          ),
        );
      }

      final cards = part.effectiveCards;
      for (final card in cards) {
        final summary = card.summary;
        final task =
            card.todoBatch != null ||
            summary.targetKind == 'task' ||
            summary.targetKind == '待办';
        final kind = task ? '待办' : '笔记';
        final title = summary.title;
        switch (card.phase) {
          case ConfirmCardPhase.pending:
            if (card.planId.trim().isNotEmpty && card.results.isEmpty) {
              pending.add(_proposal(card, task, primary: pending.isEmpty));
              continue;
            }
            notices.add(_notice('$kind · 等待核实结果', title, AppIcons.clock));
          case ConfirmCardPhase.confirming:
            notices.add(_notice('$kind · 正在核对', title, AppIcons.clock));
          case ConfirmCardPhase.cancelled:
            notices.add(_notice('已取消$kind', title, AppIcons.close));
          case ConfirmCardPhase.failed:
            final expected = summary.stepCount - summary.hiddenEngineStepCount;
            final committed = card.receipt?.committedSteps ?? 0;
            final done =
                summary.hiddenEngineStepCount == 0 &&
                    committed > card.results.length
                ? committed
                : card.results.length;
            if (expected > done) {
              failed += expected - done;
            }
            final reason = card.failureCode != null || card.receipt != null
                ? ResolveUi.failureHeadline(
                    card.receipt,
                    failureCode: card.failureCode,
                  )
                : part.text.trim();
            notices.add(
              _notice(
                '未完成 · $kind · $title',
                reason.isEmpty ? '请先核对原记录。' : reason,
                AppIcons.warning,
              ),
            );
          case ConfirmCardPhase.committed:
            if (presented.isEmpty) {
              notices.add(
                _notice(
                  title,
                  part.text.trim().isEmpty ? '请先核对原记录。' : part.text,
                ),
              );
            }
        }
      }

      final collection = part.collection;
      if (collection != null) {
        failed += _collect(collection, results, pending, notices);
      } else if (cards.isEmpty &&
          presented.isEmpty &&
          part.text.trim().isNotEmpty) {
        // 未核实、已撤销等只有文字的回执原样展示，不由措辞推断动作或数量。
        notices.add(_notice(part.text.trim()));
      }
    }
    final ids = results.keys.toList(growable: false);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpacing.sm,
      children: [
        if (ids.isNotEmpty || failed > 0)
          PartnerDeliveryStack(
            identities: ids,
            failed: failed,
            itemBuilder: (context, index, selected, focus) =>
                results[ids[index]]!(selected, focus),
          ),
        if (tasks > 0 && widget.receiptAction != null)
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('本次新增 $tasks 条待办', style: _small(context)),
              widget.receiptAction!,
            ],
          ),
        if (pending.isNotEmpty)
          PartnerCardSurface(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    AppSpacing.s2_5,
                    AppSpacing.md,
                    0,
                  ),
                  child: Text(
                    '待确认 · ${pending.length} 项',
                    style: _small(context)
                        .copyWith(color: context.tokenColors.primaryText),
                  ),
                ),
                for (final (index, decision) in pending.indexed) ...[
                  if (index > 0) const CollectionDivider(),
                  decision,
                ],
              ],
            ),
          ),
        ...notices,
      ],
    );
  }

  Widget _notice(
    String label, [
    String detail = '',
    IconData icon = AppIcons.info,
  ]) {
    final colors = context.tokenColors;
    return Semantics(
      liveRegion: true,
      child: PartnerCardLabel(
        icon: icon,
        color: icon == AppIcons.warning
            ? colors.statusWarning
            : colors.textSecondary,
        child: Text(
          detail.isEmpty ? label : '$label\n$detail',
          style: _small(context),
        ),
      ),
    );
  }

  Widget _proposal(ConfirmCardState card, bool task, {required bool primary}) {
    final batch = card.todoBatch;
    final summary = card.summary;
    final id = card.planId;
    final body = card.bodyText.trim();
    final showBody = batch == null && body.isNotEmpty && body != summary.title;
    final expanded = _expanded.contains(id);
    final details = <String>{
      if (batch == null) ?summary.when,
      ?summary.where ?? summary.folderOrList,
      ?summary.hierarchyHint,
      ?summary.touchesExisting,
      ?summary.keyDifference,
      ?summary.differenceNotice,
    }.join(' · ');
    return _decision(
      id,
      primary: primary,
      label: task ? '加入待办' : '写入笔记',
      heading: batch != null
          ? '${batch.items.length} 条待办'
          : task
          ? '待办'
          : '笔记',
      expandable: showBody,
      children: [
        if (batch != null)
          PartnerTodoList(batch: batch)
        else
          PartnerCardLabel(
            icon: task ? AppIcons.listChecks : AppIcons.noteDoc,
            color: context.tokenColors.textSecondary,
            child: PartnerCardEntry(
              title: summary.title,
              detail: details.isEmpty
                  ? null
                  : Text(details, style: _small(context)),
            ),
          ),
        if (batch != null && details.isNotEmpty)
          Text(details, style: _small(context)),
        if (showBody && expanded)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Text(body, style: _small(context)),
          ),
      ],
    );
  }

  Widget _decision(
    String id, {
    required bool primary,
    required String label,
    required String heading,
    required List<Widget> children,
    bool expandable = false,
    bool canConfirm = true,
  }) {
    final expanded = _expanded.contains(id);
    final locked = _decisionGuard != null;
    return Padding(
      key: ValueKey(id),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.sm,
        AppSpacing.md,
        AppSpacing.half,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpacing.xs,
        children: [
          ...children,
          Wrap(
            alignment: expandable
                ? WrapAlignment.spaceBetween
                : WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (expandable)
                Semantics(
                  expanded: expanded,
                  label: '查看$heading',
                  child: AppButton(
                    size: AppButtonSize.small,
                    variant: AppButtonVariant.neutralText,
                    icon: expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                    label: expanded ? '收起' : '展开',
                    onPressed: () => setState(() {
                      if (!_expanded.remove(id)) {
                        _expanded.add(id);
                      }
                    }),
                  ),
                ),
              Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AppSpacing.xs,
                children: [
                  Semantics(
                    label: '取消$heading',
                    child: AppButton(
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.neutralText,
                      label: '取消',
                      onPressed: locked ? null : () => _decide(id, false),
                    ),
                  ),
                  if (canConfirm)
                    AppButton(
                      size: AppButtonSize.small,
                      variant: primary
                          ? AppButtonVariant.primary
                          : AppButtonVariant.secondary,
                      label: label,
                      onPressed: locked ? null : () => _decide(id, true),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _filePreview(
    CollectionEntry entry,
    List<CollectionEntry> all, {
    required bool expanded,
  }) {
    final info = entry.item.visibleSummary;
    if (expanded || info == null) {
      return CollectionFileLine(entry: entry, all: all);
    }
    final sameName = all.where(
      (other) =>
          other.item.visibleSummary?.name.trim().toLowerCase() ==
          info.name.trim().toLowerCase(),
    );
    if (sameName.length == 1) {
      return PartnerCardEntry(title: info.name);
    }
    final origin = info.origin.trim();
    final unique =
        origin.isNotEmpty &&
        sameName
                .where((e) => e.item.visibleSummary?.origin.trim() == origin)
                .length ==
            1;
    final source = unique ? origin : '附件 ${entry.slot}';
    return PartnerCardEntry(title: '$source · ${info.name}');
  }

  int _collect(
    CollectionMessage message,
    Map<Object, _Tile> results,
    List<Widget> pending,
    List<Widget> notices,
  ) {
    // 沿用收藏卡的原件核验和顺序。结果只读，按原槽位打开，不能对其中一份再次确认。
    final source = PartnerCollection(
      request: message.request,
      revision: message.revision,
      requestedSlots: message.items.keys.toSet(),
      items: message.items,
      canRead: widget.canOpenCollection,
      onOpen: widget.openCollection,
      openRemote: widget.openRemoteCollection,
    );
    final entries = source.entries;
    if (message.canDecide &&
        entries.every((e) => e.item.phase == CollectionPhase.pending)) {
      final id = source.request.requestId;
      final known = entries.every((e) => e.item.visibleSummary != null);
      pending.add(
        _decision(
          id,
          primary: pending.isEmpty,
          heading: '收藏到资料库',
          label: entries.length == 1 ? '确认收藏' : '收藏这 ${entries.length} 份',
          canConfirm: known,
          expandable: known,
          children: [
            for (final entry in entries)
              PartnerCardLabel(
                icon: AppIcons.bookmarkAdd,
                color: context.tokenColors.textSecondary,
                child: _filePreview(
                  entry,
                  entries,
                  expanded: !known || _expanded.contains(id),
                ),
              ),
            if (!known) Text('无法核对全部文件，暂不能确认。', style: _small(context)),
          ],
        ),
      );
      return 0;
    }

    final rest = <int>{};
    var failed = 0;
    for (final entry in entries) {
      switch (entry.item.phase) {
        case CollectionPhase.saved || CollectionPhase.reused:
          final id = entry.item.original ?? (source.request, entry.slot);
          results[id] = (selected, focus) =>
              source.resultEntry(entry.slot, selected, focus);
        case CollectionPhase.failed ||
            CollectionPhase.disconnected ||
            CollectionPhase.sourceMissing ||
            CollectionPhase.denied:
          rest.add(entry.slot);
          failed++;
        default:
          rest.add(entry.slot);
      }
    }
    if (rest.isNotEmpty) {
      notices.add(
        rest.length == entries.length
            ? source
            : PartnerCollection(
                request: source.request,
                revision: source.revision,
                requestedSlots: rest,
                items: message.items,
              ),
      );
    }
    return failed;
  }
}

TextStyle _small(BuildContext context) => PartnerTypography.monoNum(
  context.tokenColors.textSecondary,
  size: PartnerTypography.bodySmall,
);
