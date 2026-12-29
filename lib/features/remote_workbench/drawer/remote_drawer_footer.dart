/// 远控工作台会话抽屉的底部状态条（契约 08 §8.17.2「底部状态条」）。
library;

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_radius.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../remote/host_link.dart';
import '../../../widgets/common/app_info_pill.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';

import 'remote_drawer_brand_workspace.dart';

/// 底部状态条：左侧电脑名（点进切换与管理电脑）、后台任务（带运行数微标）、
/// 主机管理、连接详情，右侧固定 56dp 连通方式胶囊（点进连接详情）。
///
/// 契约 §8.17.2「底部状态条」。两处取舍：
/// 1. 「停止全部在途任务」不放底栏——它是全局破坏性动作，已在顶栏右槽「更多」
///    菜单垫底，底栏再放一个会让每屏都悬着一个红色动作。
/// 2. 抽屉宽 = 屏宽 × 0.86，窄幅下三个入口只留图标（tooltip + Semantics 兜底），
///    见 [kRemoteDrawerFooterLabelBreakpoint]；胶囊宽度恒为 56dp，切换零晃动。
class RemoteDrawerFooter extends StatelessWidget {
  const RemoteDrawerFooter({
    super.key,
    required this.hostName,
    required this.connected,
    required this.linkState,
    required this.networkPath,
    required this.liveJobCount,
    required this.onOpenJobs,
    required this.onOpenHosts,
    required this.onOpenConnectionDetails,
  });

  /// 电脑名；读不到时底栏如实显示「未连接电脑」，不编造主机名。
  final String? hostName;

  /// 链路是否活着（真实往返，不看 Host 的 online 字段）。
  final bool connected;

  /// 链路状态：重连中要显式说「重连中」，不冒充已连接。
  final HostLinkState linkState;

  /// 已测到的传输路径（lan / p2p / turn / relay），未测到为 null。
  final String? networkPath;

  final int? liveJobCount;
  final VoidCallback onOpenJobs;
  final VoidCallback onOpenHosts;
  final VoidCallback? onOpenConnectionDetails;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final VoidCallback details = onOpenConnectionDetails ?? onOpenHosts;
    final bool hasLiveJobs = liveJobCount != null && liveJobCount! > 0;
    final String badge = hasLiveJobs ? '$liveJobCount' : '';
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            color: tokens.dividerSubtle,
            width: AppSpacing.dividerWidth,
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final bool showLabels =
                constraints.maxWidth >= kRemoteDrawerFooterLabelBreakpoint;
            return SizedBox(
              height: kRemoteDrawerControlHeight,
              child: Row(
                children: <Widget>[
                  Expanded(child: _buildHostEntry(context, tokens)),
                  if (showLabels) ...<Widget>[
                    _FooterAction(
                      actionKey: const ValueKey<String>(
                        'remote.drawer.entry.jobs',
                      ),
                      icon: AppIcons.terminal,
                      label: '后台任务',
                      badge: hasLiveJobs ? badge : null,
                      onTap: onOpenJobs,
                    ),
                    _FooterAction(
                      icon: AppIcons.monitor,
                      label: '主机管理',
                      onTap: onOpenHosts,
                    ),
                    _FooterAction(
                      icon: AppIcons.activity,
                      label: '连接详情',
                      onTap: details,
                    ),
                  ] else ...<Widget>[
                    _FooterIconAction(
                      actionKey: const ValueKey<String>(
                        'remote.drawer.entry.jobs',
                      ),
                      icon: AppIcons.terminal,
                      tooltip: hasLiveJobs ? '后台任务（$badge）' : '后台任务',
                      badge: hasLiveJobs ? badge : null,
                      onTap: onOpenJobs,
                    ),
                    _FooterIconAction(
                      icon: AppIcons.monitor,
                      tooltip: '主机管理',
                      onTap: onOpenHosts,
                    ),
                    _FooterIconAction(
                      icon: AppIcons.activity,
                      tooltip: '连接详情',
                      onTap: details,
                    ),
                  ],
                  const SizedBox(width: AppSpacing.xs),
                  _buildConnectivityCapsule(context, tokens, details),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildHostEntry(BuildContext context, PartnerTokenColors tokens) {
    final String raw = (hostName ?? '').trim();
    final String name = raw.isEmpty ? '未连接电脑' : raw;
    return Semantics(
      label: '当前电脑 $name，点按切换与管理电脑',
      button: true,
      child: MinTouchTarget(
        tooltip: '切换与管理电脑',
        centerAlign: false,
        child: InkWell(
          key: const ValueKey<String>('remote.drawer.entry.hostName'),
          onTap: onOpenHosts,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
            child: Row(
              children: <Widget>[
                ExcludeSemantics(
                  child: Icon(
                    AppIcons.monitor,
                    size: AppIconSize.xs,
                    color: tokens.textTertiary,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.textTheme.labelSmall?.copyWith(
                      color: raw.isEmpty
                          ? tokens.textTertiary
                          : tokens.textSecondary,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 固定 56dp 全圆角连通胶囊：已连接柔和绿底绿字，未连接中性灰，宽度不随文案抖动。
  Widget _buildConnectivityCapsule(
    BuildContext context,
    PartnerTokenColors tokens,
    VoidCallback details,
  ) {
    final String label = _connectivityLabel();
    final Color bg = connected
        ? tokens.statusSuccessTint
        : tokens.surfaceRaised;
    final Color fg = connected
        ? SemanticColors.successOf(context)
        : tokens.textTertiary;
    return Semantics(
      label: '连接详情，当前 $label',
      button: true,
      child: MinTouchTarget(
        tooltip: '连接详情',
        child: InkWell(
          key: const ValueKey<String>('remote.drawer.entry.connectivity'),
          borderRadius: AppRadius.borderFull,
          onTap: details,
          child: SizedBox(
            width: kRemoteDrawerConnectivityCapsuleWidth,
            height: kRemoteDrawerControlHeight,
            child: Center(
              child: Container(
                width: kRemoteDrawerConnectivityCapsuleWidth,
                height: AppSpacing.lg + AppSpacing.half,
                alignment: Alignment.center,
                decoration: smoothDecoration(
                  color: bg,
                  borderRadius: AppRadius.borderFull,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.xs,
                    ),
                    child: Text(
                      label,
                      maxLines: 1,
                      softWrap: false,
                      style: PartnerTypography.monoNum(
                        fg,
                        size: PartnerTypography.tiny,
                        weight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 五态文案：重连中 > 未连接 > 已测到的路径 > 未测量。
  ///
  /// 已连接但还没测出路径时给「未测量」而不是编一个 LAN，守住契约 07「禁止未测量
  /// 冒充具体路径」。
  String _connectivityLabel() {
    if (linkState == HostLinkState.reconnecting) return '重连中';
    if (!connected) return '未连接';
    return formatRemotePathBadge(networkPath);
  }
}

/// 底栏「图标 + 文字」入口（宽幅足够时用）。

class _FooterAction extends StatelessWidget {
  const _FooterAction({
    this.actionKey,
    required this.icon,
    required this.label,
    this.badge,
    required this.onTap,
  });

  final Key? actionKey;
  final IconData icon;
  final String label;
  final String? badge;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return MinTouchTarget(
      tooltip: label,
      child: InkWell(
        key: actionKey,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(
                  icon,
                  size: AppIconSize.xs,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                label,
                style: context.textTheme.labelSmall?.copyWith(
                  color: tokens.textSecondary,
                  fontWeight: FontWeight.w400,
                ),
              ),
              if (badge != null) ...<Widget>[
                const SizedBox(width: AppSpacing.xs),
                AppInfoPill(
                  label: badge!,
                  tone: AppInfoPillTone.primary,
                  compact: true,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 底栏纯图标入口（0.86 宽幅下的默认形态）：固定 40dp 占位，命中区 ≥48dp，
/// 语义与 tooltip 由 [MinTouchTarget] 提供，绝不靠缩小字号塞文字。
class _FooterIconAction extends StatelessWidget {
  const _FooterIconAction({
    this.actionKey,
    required this.icon,
    required this.tooltip,
    this.badge,
    required this.onTap,
  });

  final Key? actionKey;
  final IconData icon;
  final String tooltip;
  final String? badge;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Semantics(
      label: tooltip,
      button: true,
      child: MinTouchTarget(
        tooltip: tooltip,
        child: InkWell(
          key: actionKey,
          onTap: onTap,
          child: SizedBox(
            width: kRemoteDrawerFooterIconActionWidth,
            height: kRemoteDrawerControlHeight,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                ExcludeSemantics(
                  child: Icon(
                    icon,
                    size: AppIconSize.sm,
                    color: tokens.textSecondary,
                  ),
                ),
                if (badge != null) ...<Widget>[
                  const SizedBox(width: AppSpacing.hairline),
                  Text(
                    badge!,
                    maxLines: 1,
                    softWrap: false,
                    style: PartnerTypography.monoNum(
                      tokens.primaryText,
                      size: PartnerTypography.tiny,
                      weight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
