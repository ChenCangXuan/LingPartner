import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/work/work_types.dart';
import '../../../../widgets/common/app_top_bar.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/partner_surface.dart';
import '../../../../worker/work_query.dart';

typedef WorkResultResolver = VoidCallback? Function(
  WorkKey key,
  WorkDetailSnapshot detail,
  int requirementIndex,
);

/// Null means unverified, an empty collection means no associated sessions.
typedef WorkSessionLoader = Future<List<WorkSessionEntry>?> Function(
  WorkKey key,
  WorkDetailSnapshot detail,
);

class WorkSessionEntry {
  const WorkSessionEntry({
    required this.workKey,
    required this.id,
    required this.title,
    required this.status,
    required this.builder,
    this.executor,
    this.decision,
    this.authorized,
  });
  final WorkKey workKey;
  final String id, title, status;
  final String? executor;
  final WidgetBuilder builder;
  final WidgetBuilder? decision;
  final bool Function()? authorized;
}

class WorkSessionGroup {
  WorkSessionGroup({
    required this.workKey,
    required Iterable<WorkSessionEntry> sessions,
    required this.canRead,
    this.accessChanges,
    this.onReturn,
  }) : entries = List.unmodifiable(_unique(workKey, sessions));

  final WorkKey workKey;
  final List<WorkSessionEntry> entries;
  final bool Function() canRead;
  final Listenable? accessChanges;
  final Future<void> Function()? onReturn;

  static Iterable<WorkSessionEntry> _unique(
    WorkKey key,
    Iterable<WorkSessionEntry> sessions,
  ) sync* {
    final seen = <String>{};
    for (final item in sessions) {
      if (item.workKey == key &&
          item.id.trim().isNotEmpty &&
          seen.add(item.id)) {
        yield item;
      }
    }
  }

  bool get available =>
      canRead() && entries.every((item) => item.authorized?.call() ?? true);

  Future<void> open(
    BuildContext context,
    WorkSessionEntry item, {
    bool decision = false,
  }) async {
    if (!available || !entries.contains(item)) return;
    FocusScope.of(context).unfocus();
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            _SessionPage(group: this, initial: item, decision: decision),
      ),
    );
    if (context.mounted && canRead()) await onReturn?.call();
  }
}

class WorkSessionRows extends StatelessWidget {
  const WorkSessionRows({super.key, required this.group});
  final WorkSessionGroup group;

  @override
  Widget build(BuildContext context) {
    if (!group.available) return const SizedBox.shrink();
    return PartnerSection(
      title: '执行会话',
      trailing: Text(
        '${group.entries.length} 场',
        style: Theme.of(context).textTheme.bodySmall,
      ),
      child: Column(
        children: [
          for (final item in group.entries)
            PartnerActionRow(
              title: item.title,
              subtitle: [
                if (item.executor != null) item.executor!,
                item.status,
              ].join(' · '),
              icon: AppIcons.partnerWorkline,
              onTap: () => group.open(context, item),
            ),
        ],
      ),
    );
  }
}

/// A horizontal list opens a route from a discussion, or switches in place.
class WorkSessionStrip extends StatefulWidget {
  const WorkSessionStrip({
    super.key,
    required this.entries,
    required this.onSelect,
    this.selected,
  });
  final List<WorkSessionEntry> entries;
  final ValueChanged<WorkSessionEntry> onSelect;
  final WorkSessionEntry? selected;

  @override
  State<WorkSessionStrip> createState() => _WorkSessionStripState();
}

class _WorkSessionStripState extends State<WorkSessionStrip> {
  final _active = GlobalKey();
  @override
  void initState() {
    super.initState();
    _reveal();
  }

  @override
  void didUpdateWidget(WorkSessionStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected != widget.selected) _reveal();
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _active.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: .5);
    });
  }

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
      child: Row(
        children: [
          for (final item in widget.entries)
            Semantics(
              key: item == widget.selected ? _active : null,
              button: true,
              selected: item == widget.selected,
              child: InkWell(
                onTap: () => widget.onSelect(item),
                child: Container(
                  constraints: BoxConstraints(
                    maxWidth: MediaQuery.sizeOf(context).width * .55,
                    minHeight: kMinInteractiveDimension,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                  ),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        width: AppSpacing.half,
                        color: item == widget.selected
                            ? ink.textPrimary
                            : Colors.transparent,
                      ),
                    ),
                  ),
                  child: Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PartnerTypography.cardTitle(
                      ink,
                      size: PartnerTypography.bodyMedium,
                      color: item == widget.selected
                          ? ink.textPrimary
                          : ink.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SessionPage extends StatefulWidget {
  const _SessionPage({
    required this.group,
    required this.initial,
    required this.decision,
  });
  final WorkSessionGroup group;
  final WorkSessionEntry initial;
  final bool decision;
  @override
  State<_SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<_SessionPage> {
  late WorkSessionEntry _selected = widget.initial;
  late final _visited = <WorkSessionEntry>{_selected};
  late bool _deciding = widget.decision;

  void _select(WorkSessionEntry item) {
    FocusScope.of(context).unfocus();
    setState(() {
      _selected = item;
      _visited.add(item);
      _deciding = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final changes = widget.group.accessChanges;
    if (changes == null) return _content(context);
    return ListenableBuilder(
      listenable: changes,
      builder: (context, _) => _content(context),
    );
  }

  Widget _content(BuildContext context) {
    final group = widget.group;
    if (!group.available) {
      return Scaffold(
        body: Column(
          children: [
            AppTopBar(
              title: '执行会话',
              leading: AppTopBarButton.back(context),
              menuItems: const [],
            ),
            const Expanded(child: Center(child: Text('这场会话暂时无法查看，请返回事项刷新。'))),
          ],
        ),
      );
    }
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            if (group.entries.length > 1)
              WorkSessionStrip(
                entries: group.entries,
                selected: _selected,
                onSelect: _select,
              ),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [for (final entry in _visited) _pane(context, entry)],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // Lazy mounting prevents an unopened worker from registering a read.
  // Keep each visited worker's draft, scroll position and focus independent.
  Widget _pane(BuildContext context, WorkSessionEntry item) {
    final active = item == _selected;
    final decision = item.decision;
    final showDecision = _deciding && active && decision != null;
    return Offstage(
      key: ValueKey(item.id),
      offstage: !active,
      child: TickerMode(
        enabled: active,
        child: ExcludeFocus(
          excluding: !active,
          child: PrimaryScrollController.none(
            child: Column(
              children: [
                if (decision != null)
                  AppButton(
                    variant: AppButtonVariant.neutralText,
                    onPressed: () => setState(() => _deciding = !_deciding),
                    label: showDecision ? '看执行过程' : '查看待答问题',
                  ),
                Expanded(
                  child: IndexedStack(
                    index: showDecision ? 1 : 0,
                    sizing: StackFit.expand,
                    children: [
                      Builder(builder: item.builder),
                      if (decision != null)
                        Scaffold(
                          body: Column(
                            children: [
                              AppTopBar(
                                title: item.title,
                                leading: AppTopBarButton.back(context),
                                menuItems: const [],
                              ),
                              Expanded(
                                child: ListView(
                                  padding: const EdgeInsets.all(
                                    AppSpacing.pageMargin,
                                  ),
                                  children: [Builder(builder: decision)],
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
