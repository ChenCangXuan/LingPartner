part of 'partner_collection.dart';

/// 仅供 PartnerCollection 的已核实结果区。按原件保持位置，展开与打开互相独立。
class _CollectionResults extends StatefulWidget {
  const _CollectionResults({
    super.key,
    required this.entries,
    required this.all,
    required this.revision,
    required this.canRead,
    required this.onOpen,
    required this.openRemote,
    this.inlineFocus,
    this.inlineSelection,
  });
  final List<CollectionEntry> entries, all;
  final int revision;
  final bool Function(CollectionOriginal)? canRead;
  final CollectionOpen? onOpen;
  final RemoteCollectionOpen? openRemote;
  final VoidCallback? inlineFocus;
  final bool? inlineSelection;

  @override
  State<_CollectionResults> createState() => _CollectionResultsState();
}

class _CollectionResultsState extends State<_CollectionResults>
    with AutomaticKeepAliveClientMixin {
  int _index = 0;
  bool _expanded = false;
  bool _hasSelection = false;
  bool _hover = false;
  bool _cancelled = false;
  double _distance = 0;
  Object? _opening;
  final _issues = <Object, CollectionOpenResult>{};

  int get _count => widget.entries.length;
  @override
  bool get wantKeepAlive => _expanded || _index != 0 || _opening != null;

  @override
  void didUpdateWidget(_CollectionResults oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.entries[_index];
    final next = widget.entries.indexWhere(
      (e) => e.slot == old.slot && e.item.original == old.item.original,
    );
    // 首次形成卡组时从第一份开始。已横滑或正在打开的卡组按原件保留位置。
    if (next < 0) _hasSelection = false;
    _index = _hasSelection ? next : 0;
    if (_count == 1) _expanded = false;
    if (oldWidget.revision != widget.revision) _issues.clear();
    updateKeepAlive();
  }

  void _select(int index) {
    if (index < 0 || index >= _count || index == _index) return;
    setState(() {
      _hasSelection = true;
      _index = index;
    });
    updateKeepAlive();
  }

  Object _identity(CollectionEntry entry) =>
      entry.item.original ?? (entry.item.acknowledgement, entry.slot);

  OriginalAccess _access(CollectionEntry entry) {
    final item = entry.item;
    if (item.acknowledgement != null) {
      if (widget.openRemote == null) return OriginalAccess.unavailable;
    } else {
      if (item.access != OriginalAccess.allowed) return item.access;
      final canRead = widget.canRead;
      if (canRead == null || widget.onOpen == null) {
        return OriginalAccess.unavailable;
      }
      try {
        if (!canRead(item.original!)) return OriginalAccess.denied;
      } catch (_) {
        return OriginalAccess.denied;
      }
    }
    return switch (_issues[_identity(entry)]) {
      CollectionOpenResult.denied => OriginalAccess.denied,
      CollectionOpenResult.missing => OriginalAccess.missing,
      CollectionOpenResult.unavailable => OriginalAccess.unavailable,
      _ => OriginalAccess.allowed,
    };
  }

  Future<void> _open(CollectionEntry entry) async {
    if (!mounted || _opening != null) return;
    final target = _identity(entry);
    final index = widget.entries.indexWhere((e) => _identity(e) == target);
    if (index < 0) return;
    final revision = widget.revision;
    bool current() =>
        mounted &&
        widget.revision == revision &&
        widget.entries.any(
          (e) => _identity(e) == target && _access(e) == OriginalAccess.allowed,
        );
    if (!current()) {
      setState(() {});
      return;
    }
    widget.inlineFocus?.call();
    setState(() {
      _hasSelection = true;
      _index = index;
      _opening = target;
      _issues.remove(target);
    });
    updateKeepAlive();
    CollectionOpenResult result;
    try {
      final original = entry.item.original;
      result = original == null
          ? await widget.openRemote!(context, entry.slot, current)
          : await widget.onOpen!(context, original, current);
    } catch (_) {
      result = CollectionOpenResult.failed;
    }
    if (!mounted) return;
    setState(() {
      _opening = null;
      if (widget.revision == revision &&
          result != CollectionOpenResult.closed) {
        _issues[target] = result;
      }
    });
    updateKeepAlive();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (widget.inlineFocus != null) return _entry(0);
    if (_count == 1) return PartnerCardSurface(child: _entry(0));
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: CallbackShortcuts(
        bindings: {
          if (!_expanded && _index > 0)
            const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                _select(_index - 1),
          if (!_expanded && _index + 1 < _count)
            const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                _select(_index + 1),
        },
        child: Focus(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!_expanded)
                _stack()
              else
                PartnerCardSurface(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < _count; i++) ...[
                        if (i > 0) const CollectionDivider(),
                        _entry(i),
                      ],
                    ],
                  ),
                ),
              _controls(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _entry(int index) {
    final entry = widget.entries[index];
    final item = entry.item;
    final target = _identity(entry);
    final access = _access(entry);
    final missing = access == OriginalAccess.missing;
    final opening = _opening == target;
    final enabled = access == OriginalAccess.allowed && _opening == null;
    final colors = context.tokenColors;
    final selected = widget.inlineSelection ?? (_expanded && _index == index);
    final label = item.phase == CollectionPhase.reused
        ? (missing ? '曾沿用已有资料' : '沿用已有资料')
        : (missing ? '曾收藏到资料库' : '已收藏到资料库');
    final hint = switch (access) {
      OriginalAccess.denied => '无权查看原件',
      OriginalAccess.missing => '找不到原件',
      OriginalAccess.offline => '连接已断开，暂时无法查看原件',
      OriginalAccess.unavailable when item.acknowledgement != null =>
        '可在电脑资料库查看',
      OriginalAccess.unavailable => '暂时无法查看原件',
      OriginalAccess.allowed when opening => '正在打开…',
      OriginalAccess.allowed
          when _issues[target] == CollectionOpenResult.offline =>
        '连接已断开，恢复后点此重试',
      OriginalAccess.allowed when _issues.containsKey(target) => '暂时打不开，点此重试',
      OriginalAccess.allowed => '',
    };
    final style = PartnerTypography.monoNum(
      colors.textSecondary,
      size: PartnerTypography.bodySmall,
    );
    final content = Ink(
      color: selected ? colors.primaryTint1 : null,
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpacing.s1_5,
        children: [
          Row(
            children: [
              Expanded(
                child: PartnerCardLabel(
                  icon: missing ? AppIcons.warning : AppIcons.checkCircleBold,
                  color: missing ? colors.statusWarning : colors.statusSuccess,
                  child: Text(missing ? '找不到原件' : label, style: style),
                ),
              ),
              if (enabled)
                Icon(
                  AppIcons.chevronRight,
                  size: AppIconSize.sm,
                  color: colors.textSecondary,
                ),
            ],
          ),
          CollectionFileLine(
            entry: entry,
            all: widget.all,
            hideSummary: access == OriginalAccess.denied,
          ),
          if (hint.isNotEmpty)
            Semantics(
              liveRegion: true,
              child: PartnerCardLabel(
                icon: access == OriginalAccess.denied
                    ? AppIcons.lock
                    : AppIcons.info,
                color: colors.textSecondary,
                child: Text(missing ? label : hint, style: style),
              ),
            ),
        ],
      ),
    );
    return Semantics(
      key: ValueKey<Object>(target),
      selected: widget.inlineSelection ?? (_expanded ? selected : null),
      button: enabled ? true : null,
      onTapHint: enabled ? '查看原件' : null,
      child: enabled
          ? InkWell(onTap: () => _open(entry), child: content)
          : content,
    );
  }

  Widget _stack() {
    final colors = context.tokenColors;
    final layers = _count > 2 ? 2 : 1;
    return Listener(
      onPointerCancel: (_) => _cancelled = true,
      child: GestureDetector(
        onHorizontalDragStart: (_) {
          _cancelled = false;
          _distance = 0;
        },
        onHorizontalDragUpdate: (event) => _distance += event.delta.dx,
        onHorizontalDragEnd: (event) {
          final velocity = event.primaryVelocity ?? 0;
          if (_cancelled ||
              (_distance.abs() < AppSpacing.xl && velocity.abs() < 250)) {
            return;
          }
          final movement = _distance.abs() < AppSpacing.xl
              ? velocity
              : _distance;
          _select(_index + (movement < 0 ? 1 : -1));
        },
        child: Stack(
          children: [
            for (var i = layers; i > 0; i--)
              Positioned.fill(
                left: i * AppSpacing.sm,
                right: i * AppSpacing.sm,
                top: i * AppSpacing.xs,
                bottom: (layers - i) * AppSpacing.xs,
                child: DecoratedBox(
                  decoration: smoothDecoration(
                    color: i == 1 ? colors.surfaceSunken : colors.surfaceCard,
                    borderRadius: BorderRadius.circular(context.shape.card),
                    borderColor: colors.borderHairline,
                    borderWidth: AppSpacing.hairline,
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.only(bottom: layers * AppSpacing.xs),
              child: PartnerCardSurface(child: _entry(_index)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controls() => LayoutBuilder(
    builder: (context, bounds) {
      final previous = !_expanded && _index > 0
          ? () => _select(_index - 1)
          : null;
      final next = !_expanded && _index + 1 < _count
          ? () => _select(_index + 1)
          : null;
      String position(int i) => '第 ${i + 1} 张，共 $_count 张';
      return Row(
        children: [
          Expanded(
            child: Semantics(
              value: _expanded ? '共 $_count 份' : position(_index),
              onIncrease: next,
              onDecrease: previous,
              increasedValue: next == null ? null : position(_index + 1),
              decreasedValue: previous == null ? null : position(_index - 1),
              excludeSemantics: true,
              child: Text(
                _expanded ? '共 $_count 份' : '${_index + 1} / $_count',
                style: PartnerTypography.monoNum(
                  context.tokenColors.textSecondary,
                  size: PartnerTypography.bodySmall,
                ),
              ),
            ),
          ),
          if (!_expanded && _hover && bounds.maxWidth >= 270) ...[
            AppButton.iconButton(
              iconData: AppIcons.chevronLeft,
              semanticLabel: '上一张',
              onPressed: previous,
            ),
            AppButton.iconButton(
              iconData: AppIcons.chevronRight,
              semanticLabel: '下一张',
              onPressed: next,
            ),
          ],
          Semantics(
            expanded: _expanded,
            child: AppButton(
              size: AppButtonSize.small,
              variant: AppButtonVariant.neutralText,
              label: _expanded ? '收起' : '全部展开',
              onPressed: () {
                setState(() {
                  _hasSelection = true;
                  _expanded = !_expanded;
                });
                updateKeepAlive();
              },
            ),
          ),
        ],
      );
    },
  );
}
