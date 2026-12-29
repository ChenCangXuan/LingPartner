part of 'partner_memory_browser.dart';

/// 记忆详情半页：正文、溯源与「移入回收站」入口。
///
/// 详情打开那一刻的人格、库与来源代际被固定下来，中途换人不会拿旧条目的路径
/// 去动新人的库。
///
/// 必须挂在 [_PartnerMemoryBrowserState] 的 extension 上：part 文件里的顶层函数
/// 不会自动成为类的成员，`_store` / `_personaKey` / `_formatTime` / `_forget`
/// 这些私有成员在顶层函数里根本解析不到。
extension _MemoryDetailUi on _PartnerMemoryBrowserState {
  Future<void> _openDetail(BuildContext context, _MemoryEntry entry) {
    final MemoryDocument document = entry.document;
    final body = memoryDisplayBody(document);
    // 打开那一刻的人和库固定下来：详情里的复制、移入回收站都只对这个人有效，
    // 中途换了伙伴也不会拿旧条目的相对路径去动新人的库。
    final MemoryStore? openedStore = _store;
    final String? openedPersona = _personaKey;
    // 代际而不是人名：A→B→A 换回来时人名相同，只有代际能说明「这不是同一次」。
    final int openedEpoch = _sourceEpoch;
    Route<dynamic>? openedRoute;
    final Future<void> closing = AppCenterDialog.showWithTitle<void>(
      context,
      title: memoryTypeWord(document.type?.wire ?? ''),
      subtitle:
          '${memoryStatusWord(document.status?.wire ?? '')} · 更新于 ${_formatTime(entry.mtimeMs)}',
      maxHeightFraction: AppCenterDialog.heightDetail,
      child: Builder(
        builder: (BuildContext dialogContext) {
          // 记下这一层浮层自己的路由：换人时按路由精确移除，不按栈批量 pop，
          // 用户自己在详情之上开的页不会被一起弹掉。
          openedRoute = ModalRoute.of(dialogContext);
          _ownedNavigator = Navigator.of(dialogContext);
          _trackOwnedRoute(openedRoute);
          final PartnerTokenColors tokens = dialogContext.tokenColors;
          final List<String> sources = document.sources ?? const <String>[];
          final counts = <String, int>{};
          for (final source in sources) {
            final label = memorySourceWord(source);
            counts[label] = (counts[label] ?? 0) + 1;
          }
          return Column(
            key: AutomationKeys.partnerMemoryDetail,
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (body.isEmpty)
                Text(
                  '（没有正文）',
                  style: TextStyle(
                    fontSize: PartnerTypography.uiBase,
                    color: tokens.textSecondary,
                  ),
                )
              else
                partnerRichMarkdownText(
                  dialogContext,
                  body,
                  selectable: true,
                  style: TextStyle(
                    fontSize: PartnerTypography.uiBase,
                    color: tokens.textPrimary,
                    height: AppSpacing.textLineHeightRelaxed,
                  ),
                ),
              Divider(
                height: AppSpacing.xl,
                thickness: AppSpacing.dividerWidth,
                color: tokens.dividerLine,
              ),
              Text(
                '溯源',
                style: PartnerTypography.sectionTitleOf(
                  tokens,
                  size: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              if (sources.isEmpty)
                Text(
                  '这条没有溯源记录',
                  style: TextStyle(
                    fontSize: PartnerTypography.uiSmall,
                    color: tokens.textSecondary,
                  ),
                )
              else
                Wrap(
                  spacing: AppSpacing.s1_5,
                  runSpacing: AppSpacing.s1_5,
                  children: <Widget>[
                    for (final source in counts.entries)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.sm,
                          vertical: AppSpacing.xs,
                        ),
                        decoration: smoothDecoration(
                          color: tokens.primaryTint1,
                          radius: dialogContext.shape.radiusSm,
                          borderColor: tokens.dividerLine,
                          borderWidth: AppSpacing.dividerWidth,
                        ),
                        child: Text(
                          source.value == 1
                              ? source.key
                              : '${source.key} × ${source.value}',
                          style: PartnerTypography.monoNum(
                            tokens.textSecondary,
                            size: PartnerTypography.label,
                          ),
                        ),
                      ),
                  ],
                ),
              const SizedBox(height: AppSpacing.lg),
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  if (body.isNotEmpty) ...<Widget>[
                    AppButton(
                      label: '复制正文',
                      icon: AppIcons.copy,
                      variant: AppButtonVariant.secondary,
                      corner: AppButtonCorner.dialog,
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: body));
                        if (!dialogContext.mounted) return;
                        AppToast.show(
                          dialogContext,
                          message: '已复制正文',
                          type: ToastType.success,
                        );
                      },
                    ),
                    // 破坏性项靠 1dp 分隔线与常规入口分开（契约 08 §8.12b.1）：
                    // 入口保持中性色，红色只留给
                    // 二次确认弹窗的最终执行按钮。
                    const _ButtonDivider(),
                  ],
                  AppButton(
                    label: '移入回收站',
                    variant: AppButtonVariant.neutralText,
                    corner: AppButtonCorner.dialog,
                    onPressed: () => unawaited(
                      _forget(
                        dialogContext,
                        entry,
                        store: openedStore,
                        personaKey: openedPersona,
                        epoch: openedEpoch,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
    // 详情正常关掉时只注销自己这一层，免得下次换人误关别的浮层。
    return closing.whenComplete(() {
      _untrackOwnedRoute(openedRoute);
    });
  }

  /// 删除成功后收掉发起这次删除的那一层详情，别人的页一概不碰。
  ///
  /// - 原详情已经退场（用户手动关掉、又开了别的详情）：什么都不做；
  /// - 原详情还在最上层：正常 `pop`，保留返回动效；
  /// - 原详情被用户压了一页在下面：按路由精确移除，用户退回来时不会再看到
  ///   已经删掉的旧详情，压在上面的那一页也不受影响。
  void _closeDetailAfterForget(Route<dynamic>? route) {
    if (route == null || !route.isActive) return;
    final NavigatorState? navigator = route.navigator;
    if (navigator == null || !navigator.mounted) return;
    if (route.isCurrent) {
      navigator.pop();
      return;
    }
    navigator.removeRoute(route);
  }
}
