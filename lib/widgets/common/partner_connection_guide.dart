import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import 'partner_surface.dart';

/// 电脑配置一次，手机复用当面确认的授权。这里只说明可用路径，不能当作实时连接状态。
class PartnerConnectionGuide extends StatelessWidget {
  const PartnerConnectionGuide({super.key});

  static const _paths = [
    ('不用服务器 · 局域网直连', '在同一个可互访的网络里，扫码就能连接。离开这个网络后，仍能看手机上的内容。'),
    ('配置自建服务 · 外出直连', '电脑登录自建服务，手机扫码取得设置。外出时服务帮两台设备找到彼此。P2P 连通后，内容直接在两端传输。'),
    (
      '直连受阻 · 自动中转',
      '另配 TURN 可以穿过更多受限网络。没有 TURN 或无法连通时，使用自建服务的 Relay 中继。两种中转都占用服务器流量和带宽。',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final secondary = text.bodyMedium?.copyWith(
      color: context.tokenColors.textSecondary,
    );
    return PartnerDisclosure(
      title: '外出连接为什么需要服务器？',
      icon: AppIcons.remoteHost,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (title, body) in _paths) ...[
            Text(title, style: text.titleSmall),
            const SizedBox(height: AppSpacing.xs),
            Text(body, style: secondary),
            const SizedBox(height: AppSpacing.md),
          ],
          Text('外出前请让电脑保持开机、联网，灵伙伴可以留在托盘。', style: secondary),
        ],
      ),
    );
  }
}
