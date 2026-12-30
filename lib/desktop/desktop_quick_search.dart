part of 'desktop_directory.dart';

/// 搜索和常驻目录共享当前连接与跳转，打开搜索不改目录的展开状态。
class _QuickSearch extends StatefulWidget {
  const _QuickSearch({
    required this.actions,
    required this.work,
    required this.people,
    required this.pending,
    required this.unavailable,
  });
  final DesktopDirectory actions;
  final List<RpcValues> work;
  final List<Lead> people;
  final bool pending, unavailable;
  @override
  State<_QuickSearch> createState() => _QuickSearchState();
}

typedef _Hit = ({
  String title,
  String detail,
  IconData icon,
  VoidCallback open,
  Key? key,
});

class _QuickSearchState extends State<_QuickSearch> {
  String _query = '';
  int _active = 0;
  final _scroll = ScrollController();
  static const _row = AppSpacing.space12;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<_Hit> get _results {
    final a = widget.actions;
    final hits = <_Hit>[];
    void add(
      String title,
      String detail,
      IconData icon,
      VoidCallback open, {
      Key? key,
    }) {
      if ('$title $detail'.toLowerCase().contains(_query)) {
        hits.add((
          title: title,
          detail: detail,
          icon: icon,
          open: open,
          key: key,
        ));
      }
    }

    add('交办的事', '事项', AppIcons.layers, () => a.onWork(null));
    add(
      '负责人',
      '会话',
      AppIcons.users,
      () => a.onLeads(null),
      key: const ValueKey('desktop.leads.open'),
    );
    add(
      '工作区',
      '会话',
      AppIcons.folder,
      a.onWorkspaces,
      key: const ValueKey('desktop.workspaces.open'),
    );
    for (final item in widget.work) {
      final id = item['workId'], title = item['title'];
      if (id is String && title is String && item['group'] != 'history') {
        add(title, '交办的事', AppIcons.fileText, () => a.onWork(id));
      }
    }
    final actions = a.actions;
    final ids = <String>{};
    void person(String id, String name, String detail) {
      if (!ids.add(id)) return;
      add(name, detail, AppIcons.users, () {
        if (actions?.openLead case final open?) {
          a.close?.call();
          open(id, null);
        } else {
          a.onLeads(id);
        }
      });
    }

    if (actions?.openLead != null) {
      for (final lead in actions!.leads) {
        person(lead.id, lead.name, '负责人');
      }
    }
    if (actions?.openGroup case final open?) {
      final seen = <String>{};
      for (final group in actions!.groups) {
        if (seen.add(group.id)) {
          add(group.name, '群聊', AppIcons.messages, () {
            a.close?.call();
            open(group.id);
          });
        }
      }
    }
    for (final lead in widget.people) {
      if (!lead.isRetired) {
        person(lead.id, lead.name, lead.mandate);
      }
    }
    return hits;
  }

  void _step(int amount, int count) {
    if (count == 0 || !_scroll.hasClients) return;
    setState(() => _active = (_active + amount) % count);
    final bottom = (_active + 1) * _row - _scroll.position.viewportDimension;
    if (_active * _row < _scroll.offset) {
      _scroll.jumpTo(_active * _row);
    } else if (bottom > _scroll.offset) {
      _scroll.jumpTo(bottom);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final hits = _results;
    final active = hits.isEmpty ? 0 : _active.clamp(0, hits.length - 1);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: PartnerLayout.compact + AppSpacing.space16,
            maxHeight: PartnerLayout.compact - AppSpacing.space12,
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: Material(
              color: c.surfaceCard,
              clipBehavior: Clip.antiAlias,
              shape: SmoothRectangleBorder(
                borderRadius: BorderRadius.circular(context.shape.radius3xl),
                side: BorderSide(
                  color: c.dividerLine,
                  width: AppSpacing.dividerWidth,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    child: CallbackShortcuts(
                      bindings: {
                        const SingleActivator(
                          LogicalKeyboardKey.arrowDown,
                        ): () =>
                            _step(1, hits.length),
                        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                            _step(-1, hits.length),
                      },
                      child: DesktopDialogInput(
                        key: const ValueKey('desktop.search.query'),
                        autofocus: true,
                        prefixIcon: AppIcons.search,
                        hint: '找人、交办的事',
                        suffixIcon: AppButton(
                          variant: AppButtonVariant.neutralText,
                          size: AppButtonSize.small,
                          onPressed: () => Navigator.of(context).maybePop(),
                          label: 'Esc',
                        ),
                        onChanged: (value) {
                          setState(() {
                            _query = value.trim().toLowerCase();
                            _active = 0;
                          });
                          if (_scroll.hasClients) _scroll.jumpTo(0);
                        },
                        onSubmitted: (_) {
                          if (hits.isNotEmpty) hits[active].open();
                        },
                      ),
                    ),
                  ),
                  if (hits.isEmpty || widget.unavailable)
                    Flexible(
                      child: SingleChildScrollView(
                        primary: false,
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.xl,
                          AppSpacing.sm,
                          AppSpacing.xl,
                          AppSpacing.xl,
                        ),
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            widget.unavailable
                                ? '部分内容暂时无法读取'
                                : widget.pending
                                ? '正在查找…'
                                : '没有找到相关的人或事',
                            style: context.textTheme.bodyMedium?.copyWith(
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (hits.isNotEmpty)
                    Flexible(
                      flex: 3,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.sm,
                          0,
                          AppSpacing.sm,
                          AppSpacing.sm,
                        ),
                        child: ListView.builder(
                          shrinkWrap: true,
                          controller: _scroll,
                          itemExtent: _row,
                          itemCount: hits.length,
                          itemBuilder: (context, i) {
                            final hit = hits[i];
                            final on = i == active;
                            return Semantics(
                              selected: on,
                              button: true,
                              child: Material(
                                color: on ? c.iconHoverBg : Colors.transparent,
                                shape: SmoothRectangleBorder(
                                  borderRadius: BorderRadius.circular(
                                    context.shape.radiusLg,
                                  ),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  key: hit.key,
                                  onTap: hit.open,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppSpacing.md,
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          hit.icon,
                                          size: AppIconSize.lg,
                                          color: c.textSecondary,
                                        ),
                                        const SizedBox(width: AppSpacing.md),
                                        Expanded(
                                          flex: 2,
                                          child: Text(
                                            hit.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: context.textTheme.bodyMedium
                                                ?.copyWith(
                                                  color: c.textPrimary,
                                                ),
                                          ),
                                        ),
                                        const SizedBox(width: AppSpacing.sm),
                                        Expanded(
                                          child: Text(
                                            hit.detail,
                                            textAlign: TextAlign.end,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: context.textTheme.bodySmall
                                                ?.copyWith(
                                                  color: c.textSecondary,
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
