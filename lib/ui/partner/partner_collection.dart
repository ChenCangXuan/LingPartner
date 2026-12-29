import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/app_button.dart';
import 'partner_card_parts.dart';
import 'partner_collection_detail.dart';
import 'partner_collection_items.dart';

export 'partner_collection_detail.dart';
export 'partner_collection_items.dart'
    show
        CollectionRequest,
        CollectionMessage,
        CollectionOriginal,
        CollectionItem,
        CollectionPhase,
        OriginalAccess,
        CollectionSummary;

part 'partner_collection_results.dart';

typedef CollectionSelection = ({
  CollectionRequest request,
  int revision,
  List<int> slots,
});

/// 完成 Future 只表示回调结束。实际状态、重新授权及重试资格只认上层的新快照。
typedef CollectionAction = Future<void> Function(CollectionSelection selection);

Widget collectionCard(
  CollectionMessage collection,
  ValueChanged<String> confirm,
  ValueChanged<String> cancel,
  bool Function(CollectionOriginal)? canRead,
  CollectionOpen? open,
  RemoteCollectionOpen? openRemote,
) => PartnerCollection(
  key: ValueKey(collection.request),
  request: collection.request,
  revision: collection.revision,
  requestedSlots: collection.items.keys.toSet(),
  items: collection.items,
  onConfirm: collection.canDecide
      ? (selection) async => confirm(selection.request.requestId)
      : null,
  onCancel: collection.canDecide
      ? (selection) async => cancel(selection.request.requestId)
      : null,
  canRead: canRead,
  onOpen: open,
  openRemote: openRemote,
);

/// 在原消息的正文宽度内使用。显式收藏的槽位来自原提交入口，不能来自模型输出。
class PartnerCollection extends StatelessWidget {
  PartnerCollection({
    super.key,
    required this.request,
    required this.revision,
    required Set<int> requestedSlots,
    required Map<int, CollectionItem> items,
    this.onConfirm,
    this.onCancel,
    this.onRetry,
    this.onCheck,
    this.canRead,
    this.onOpen,
    this.openRemote,
  }) : entries = List.unmodifiable([
         for (final slot
             in (requestedSlots.where((s) => s > 0).toList()..sort()))
           (
             slot: slot,
             item:
                 items[slot]?.checked(request, slot) ??
                 const CollectionItem(phase: CollectionPhase.unknown),
           ),
       ]);

  final CollectionRequest request;
  final int revision;
  final List<CollectionEntry> entries;
  final CollectionAction? onConfirm, onCancel, onRetry, onCheck;
  final bool Function(CollectionOriginal)? canRead;
  final CollectionOpen? onOpen;
  final RemoteCollectionOpen? openRemote;

  /// 混合结果卡沿用相同的回执、原件核验和失效处理，只由外层卡组管理翻页。
  Widget resultEntry(int slot, bool selected, VoidCallback focus) {
    final found = entries.where((e) => e.slot == slot).singleOrNull;
    if (found == null ||
        (found.item.phase != CollectionPhase.saved &&
            found.item.phase != CollectionPhase.reused)) {
      return const SizedBox.shrink();
    }
    return _CollectionResults(
      key: ValueKey((request, slot)),
      entries: [found],
      all: entries,
      canRead: canRead,
      onOpen: onOpen,
      openRemote: openRemote,
      revision: revision,
      inlineFocus: focus,
      inlineSelection: selected,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty ||
        revision < 0 ||
        request.scope.trim().isEmpty ||
        request.messageId.trim().isEmpty ||
        request.requestId.trim().isEmpty) {
      return const SizedBox.shrink();
    }
    final saved = <CollectionEntry>[];
    final pending = <CollectionEntry>[];
    final rest = <CollectionEntry>[];
    for (final entry in entries) {
      switch (entry.item.phase) {
        case CollectionPhase.saved || CollectionPhase.reused:
          saved.add(entry);
        case CollectionPhase.pending:
          pending.add(entry);
        default:
          rest.add(entry);
      }
    }
    final colors = context.tokenColors;
    final groups = <Widget>[
      if (saved.isNotEmpty)
        _CollectionResults(
          key: ValueKey(request),
          entries: saved,
          all: entries,
          canRead: canRead,
          onOpen: onOpen,
          openRemote: openRemote,
          revision: revision,
        ),
      if (saved.isNotEmpty && saved.length < entries.length)
        Semantics(
          liveRegion: true,
          child: Text(
            '已完成 ${saved.length} 项 · ${entries.length - saved.length} 项未完成',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: colors.textSecondary),
          ),
        ),
      if (rest.isNotEmpty)
        PartnerCardSurface(
          key: ValueKey(('rest', request)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (index, entry) in rest.indexed) ...[
                if (index != 0) const CollectionDivider(),
                _unresolved(context, entry),
              ],
            ],
          ),
        ),
      if (pending.isNotEmpty) _pending(context, pending),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: AppSpacing.sm,
      children: groups,
    );
  }

  Widget _pending(BuildContext context, List<CollectionEntry> pending) {
    final colors = context.tokenColors;
    final canIdentify = pending.every((e) => e.item.visibleSummary != null);
    return PartnerCardSurface(
      key: ValueKey(('pending', request)),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpacing.sm,
          children: [
            PartnerCardLabel(
              icon: AppIcons.bookmarkAdd,
              color: colors.primaryText,
              child: Text(
                '待确认 · 收藏到资料库',
                style: PartnerTypography.cardTitle(colors),
              ),
            ),
            for (final entry in pending)
              CollectionFileLine(entry: entry, all: entries),
            if (!canIdentify || onConfirm == null || onCancel == null)
              Text(
                !canIdentify ? '无法核对全部文件，暂不能确认。' : '暂时无法确认收藏。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            _actions(
              pending,
              label: pending.length == 1 ? '确认收藏' : '收藏这 ${pending.length} 份',
              action: canIdentify && onCancel != null ? onConfirm : null,
              cancel: onCancel,
            ),
          ],
        ),
      ),
    );
  }

  Widget _unresolved(BuildContext context, CollectionEntry entry) {
    final colors = context.tokenColors;
    final phase = entry.item.phase;
    final (icon, label, hint) = switch (phase) {
      CollectionPhase.cancelled => (AppIcons.close, '已取消收藏请求', ''),
      CollectionPhase.saving => (AppIcons.clock, '正在收藏…', ''),
      CollectionPhase.unknown => (AppIcons.clock, '收藏结果待核实', '请稍后再查看收藏结果。'),
      CollectionPhase.sourceMissing => (
        AppIcons.warning,
        '未收藏 · 找不到原件',
        '请重新发送这份文件。',
      ),
      CollectionPhase.denied => (AppIcons.lock, '无权收藏这份文件', ''),
      CollectionPhase.disconnected => (
        AppIcons.warning,
        '未收藏 · 连接已断开',
        '恢复连接后再试。',
      ),
      CollectionPhase.failed => (AppIcons.warning, '未收藏 · 保存失败', '请稍后再试。'),
      _ => throw StateError('Unexpected collection phase'),
    };
    final check = phase == CollectionPhase.unknown;
    final retry =
        phase == CollectionPhase.failed ||
        phase == CollectionPhase.disconnected;
    final action = check
        ? onCheck
        : retry && entry.item.visibleSummary != null
        ? onRetry
        : null;
    final style = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: colors.textSecondary);
    return Padding(
      key: ValueKey(entry.slot),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpacing.s1_5,
        children: [
          PartnerCardLabel(
            icon: icon,
            color: retry || phase == CollectionPhase.sourceMissing
                ? colors.statusWarning
                : colors.textSecondary,
            child: Text(label, style: style),
          ),
          CollectionFileLine(entry: entry, all: entries),
          if (hint.isNotEmpty && action == null) Text(hint, style: style),
          if (action != null)
            _actions(
              [entry],
              label: check ? '核对结果' : '重试这份',
              action: action,
              readOnly: check,
            ),
        ],
      ),
    );
  }

  Widget _actions(
    List<CollectionEntry> group, {
    required String label,
    required CollectionAction? action,
    CollectionAction? cancel,
    bool readOnly = false,
  }) {
    final slots = List<int>.unmodifiable(group.map((entry) => entry.slot));
    return _CollectionActions(
      key: ValueKey((
        request,
        revision,
        group.first.item.phase,
        slots.join(','),
      )),
      selection: (request: request, revision: revision, slots: slots),
      label: label,
      action: action,
      cancel: cancel,
      check: onCheck,
      readOnly: readOnly,
    );
  }
}

class _CollectionActions extends StatefulWidget {
  const _CollectionActions({
    required super.key,
    required this.selection,
    required this.label,
    required this.action,
    required this.cancel,
    required this.check,
    required this.readOnly,
  });
  final CollectionSelection selection;
  final String label;
  final CollectionAction? action, cancel, check;
  final bool readOnly;

  @override
  State<_CollectionActions> createState() => _CollectionActionsState();
}

class _CollectionActionsState extends State<_CollectionActions> {
  bool _busy = false;
  bool _sent = false;
  bool _error = false;

  Future<void> _run(CollectionAction action, {bool check = false}) async {
    if (!mounted || _busy || (_sent && !check)) return;
    setState(() {
      _busy = true;
      if (!check) _sent = true;
    });
    var failed = false;
    try {
      await action(widget.selection);
    } catch (_) {
      failed = true;
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _error = failed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final action = widget.action;
    final cancel = widget.cancel;
    final check = widget.check;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_busy || _sent || _error)
          Semantics(
            liveRegion: true,
            child: Text(
              _busy
                  ? '正在等待结果…'
                  : _error
                  ? '暂时无法核实结果。'
                  : '等待最新结果。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        if (!_busy)
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.xs,
            children: [
              if (!_sent && cancel != null)
                AppButton(
                  label: '取消',
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.neutralText,
                  onPressed: () => _run(cancel),
                ),
              if (!_sent && action != null)
                AppButton(
                  label: widget.label,
                  size: AppButtonSize.small,
                  variant: cancel == null
                      ? AppButtonVariant.text
                      : AppButtonVariant.primary,
                  onPressed: () => _run(action, check: widget.readOnly),
                ),
              if (_sent && check != null)
                AppButton(
                  label: '核对结果',
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.text,
                  onPressed: () => _run(check, check: true),
                ),
            ],
          ),
      ],
    );
  }
}
