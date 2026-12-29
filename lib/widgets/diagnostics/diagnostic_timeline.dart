part of 'diagnostic_page.dart';

class _DiagnosticFrame extends StatelessWidget {
  const _DiagnosticFrame({required this.title, required this.children});
  final String title;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: context.tokenColors.surfaceBase,
    body: SafeArea(
      child: Column(
        children: [
          AppTopBar(
            title: title,
            centerTitleWhenPossible: true,
            leading: AppTopBarButton.back(context),
          ),
          Expanded(
            child: SingleChildScrollView(
              key: const ValueKey('logs.scroll'),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      AppSpacing.sm,
                      AppSpacing.lg,
                      AppSpacing.section,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: children,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: context.tokenColors.surfaceCard,
      borderRadius: BorderRadius.circular(context.shape.radiusLg),
      border: Border.all(color: context.tokenColors.dividerLine),
    ),
    child: Padding(padding: const EdgeInsets.all(AppSpacing.lg), child: child),
  );
}

class _EventRow extends StatelessWidget {
  const _EventRow(this.event, {required this.showDevice, this.focused = false});
  final bool focused;
  final DiagnosticEvent event;
  final bool showDevice;
  String _two(int n) => n.toString().padLeft(2, '0');
  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final at = DateTime.fromMillisecondsSinceEpoch(event.t);
    final time = '${_two(at.hour)}:${_two(at.minute)}:${_two(at.second)}';
    final small = context.textTheme.bodySmall?.copyWith(
      color: ink.textSecondary,
    );
    final problem = event.state.problem;
    final device = event.source == DiagnosticSource.phone ? '手机' : '电脑';
    final due = event.due == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(event.due!);
    final caption = <String>[
      if (focused) '报告中心',
      if (event.entry != null) event.entry!.label,
      if (event.step != null) '步骤 ${event.step}',
      if (due != null)
        '应响 ${_two(due.month)}/${_two(due.day)} ${_two(due.hour)}:${_two(due.minute)}',
      if (event.count != null && event.count! > 1) '${event.count} 项',
      '${_two(at.month)}/${_two(at.day)} $time',
      if (event.ms > 0) '${event.ms} ms',
      if (event.link != null) event.link!,
      if (event.timing?['firstMs'] != null) '首包 ${event.timing!['firstMs']} ms',
      if (event.ref.length >= 6) '#${event.ref.substring(0, 6)}',
    ];
    return Container(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: ink.dividerSubtle)),
      ),
      child: Row(
        children: [
          Icon(
            event.state == DiagnosticState.marked
                ? AppIcons.bookmarkAdd
                : problem
                ? AppIcons.warning
                : event.source == DiagnosticSource.phone
                ? AppIcons.smartphone
                : AppIcons.monitor,
            size: AppIconSize.lg,
            color: problem ? ink.statusWarning : ink.textSecondary,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${showDevice ? '$device · ' : ''}${event.area.label}',
                  style: context.textTheme.bodyMedium,
                ),
                if (event.code != null &&
                    event.code != DiagnosticCode.logRecord &&
                    event.code != DiagnosticCode.manualMark)
                  Text(
                    event.description,
                    style: context.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                const SizedBox(height: AppSpacing.xs),
                Text(caption.join('  ·  '), style: small),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            event.state.label,
            style: context.textTheme.labelLarge?.copyWith(
              color: problem ? ink.statusWarning : ink.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
