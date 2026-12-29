/// 掌控驾驶舱四色客观状态点、真实交付物直览胶囊与 0 秒快车道内联输入框。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/accessibility/motion_helper.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../ui/partner/partner_active_session_panel.dart'
    show RadialBreathingDot;
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../widgets/common/proof_preview_sheet.dart';
import '../../../../worker/mission_board_aggregator.dart';
import '../../../../worker/models/workpad_proof_models.dart';
import '../../../remote_workbench/preview/preview_format_classifier.dart'
    show previewBaseName;
import 'cockpit_file_preview_wiring.dart';

/// 掌控卡片点击真实交付物时发出的统一应用内文件直览请求（与 `PreviewEntryRequest` 字段对齐）。
@immutable
class CockpitFilePreviewRequest {
  const CockpitFilePreviewRequest({
    required this.sessionId,
    required this.path,
    this.hostId,
    this.displayName,
    this.label,
    this.mimeType,
    this.turn,
    this.revision,
    this.galleryPaths = const <String>[],
    this.initialGalleryIndex = 0,
  });

  final String sessionId;
  final String path;
  final String? hostId;
  final String? displayName;
  final String? label;
  final String? mimeType;
  final int? turn;
  final int? revision;
  final List<String> galleryPaths;
  final int initialGalleryIndex;

  /// 由根事项与单条交付物凭证构建统一文件预览请求（自动汇总同卡图片画廊）。
  factory CockpitFilePreviewRequest.fromProof(
    RootMissionItem mission,
    ProofItem proof, {
    List<ProofItem> siblings = const <ProofItem>[],
  }) {
    final String path = (proof.pathOrUrl ?? proof.value).trim();
    final List<String> imagePaths = <String>[
      for (final ProofItem item in siblings)
        if (item.kind == ProofKind.screenshot &&
            (item.pathOrUrl ?? item.value).trim().isNotEmpty)
          (item.pathOrUrl ?? item.value).trim(),
    ];
    final int idx = imagePaths.indexOf(path);
    return CockpitFilePreviewRequest(
      sessionId:
          mission.canonicalTargetSessionId ??
          mission.rootSessionId ??
          mission.id,
      path: path,
      hostId: mission.hostId,
      // 凭证的 `value` 允许是一整条路径（Worker 上报时常见），顶栏只该显示文件名。
      displayName: previewBaseName(proof.value),
      label: proof.label,
      mimeType: _inferMime(path, proof.kind),
      revision: mission.latestReportSeq > 0 ? mission.latestReportSeq : null,
      galleryPaths: imagePaths,
      initialGalleryIndex: idx >= 0 ? idx : 0,
    );
  }

  static String? _inferMime(String path, ProofKind kind) {
    final String lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.md')) return 'text/markdown';
    if (lower.endsWith('.html') || lower.endsWith('.htm')) return 'text/html';
    if (lower.endsWith('.xlsx')) {
      return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    }
    if (lower.endsWith('.zip')) return 'application/zip';
    if (kind == ProofKind.screenshot) return 'image/png';
    return null;
  }
}

/// 掌控卡片点击文件/截图交付物时的回调签名。
typedef CockpitOpenFilePreviewCallback = Future<void> Function(
  CockpitFilePreviewRequest request,
);

/// 进行中保留呼吸动效。等待拍板与执行出错分色，待验收和已停下保持中性。
class CockpitStatusDot extends StatelessWidget {
  const CockpitStatusDot({
    super.key,
    required this.status,
    this.dimmed = false,
    this.size = ActiveSessionPanelTokens.statusDotSize,
  });

  final MissionObjectiveStatus status;
  final bool dimmed;

  /// 状态点直径（dp）：卡片顶部按 [CockpitCardTokens.actionStatusDotSize] 取 6，
  /// 顶栏会话行沿用面板 8dp。
  final double size;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Widget dot = switch (status) {
      MissionObjectiveStatus.running => RadialBreathingDot(
        key: const ValueKey<String>('cockpit_dot_running'),
        color: SemanticColors.infoOf(context),
        coreSize: size,
        haloSize: size * 2,
      ),
      MissionObjectiveStatus.awaitingUser => _CockpitSolidDot(
        key: const ValueKey<String>('cockpit_dot_awaiting_ring'),
        color: tokens.primary,
        size: size,
      ),
      MissionObjectiveStatus.failed => _CockpitSolidDot(
        key: const ValueKey<String>('cockpit_dot_failed'),
        color: SemanticColors.errorOf(context),
        size: size,
      ),
      MissionObjectiveStatus.deliveryReady ||
      MissionObjectiveStatus.stoppedUnreported => _CockpitSolidDot(
        key: const ValueKey<String>('cockpit_dot_info'),
        color: tokens.textTertiary,
        size: size,
      ),
    };
    if (!dimmed) return dot;
    // 已读只压装饰元素，四种语义色在浅/深卡底上仍不低于 3:1。
    return Opacity(
      opacity: ActiveSessionPanelTokens.readStateTintOpacity,
      child: dot,
    );
  }
}

class _CockpitSolidDot extends StatelessWidget {
  const _CockpitSolidDot({super.key, required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(shape: BoxShape.circle, color: color),
    );
  }
}

/// 卡片顶部元信息行：6dp 客观状态点 + 单行次级文字（契约 `08` §8.19.1 第二段与第三段）。
///
/// 彩色微胶囊集合会让每张卡顶部固定占一行、并按颜色抢走正文注意力：来源、状态与
/// 时间收成一行 `·` 分隔的次级文字，状态语义只留在左侧 6dp 状态点
/// （`CockpitCardTokens.actionStatusDotSize`）。
class CockpitCardMetaLine extends StatelessWidget {
  const CockpitCardMetaLine({
    super.key,
    required this.status,
    required this.dimmed,
    required this.text,
  });

  final MissionObjectiveStatus status;
  final bool dimmed;
  final String text;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      children: <Widget>[
        CockpitStatusDot(
          status: status,
          dimmed: dimmed,
          size: CockpitCardTokens.actionStatusDotSize,
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: PartnerTypography.label,
              color: dimmed ? tokens.readBodyColor : tokens.textTertiary,
            ),
          ),
        ),
      ],
    );
  }
}

/// 卡片直挂的当轮真实交付物预览胶囊（直通应用内文件直览，废除假「复制电脑路径」弹层）。
class CockpitDeliverableChip extends StatelessWidget {
  const CockpitDeliverableChip({
    super.key,
    required this.mission,
    required this.proof,
    required this.siblings,
    this.onOpenFilePreview,
    this.onPaper = false,
    this.compact = false,
  });

  final RootMissionItem mission;
  final ProofItem proof;
  final List<ProofItem> siblings;
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  /// 看板本轮交付：纸面文件名可折行，图标保留文件色；收件箱仍用原胶囊。
  final bool onPaper;

  /// 单件交付在列表里保留一键预览，名称在预览页完整展示。
  final bool compact;

  static const double _tintAlpha = 0.14;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color infoColor = SemanticColors.infoOf(context);
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusSm);

    return AppTapTarget(
      borderRadius: radius,
      onTap: () {
        final CockpitFilePreviewRequest req =
            CockpitFilePreviewRequest.fromProof(
              mission,
              proof,
              siblings: siblings,
            );
        final CockpitOpenFilePreviewCallback? preview = onOpenFilePreview;
        if (preview != null) {
          unawaited(preview(req));
          return;
        }
        // 外部 HTTP(S) 链接回落凭证文本弹层；文件/截图等真实交付物默认直连 12 格式直览引擎。
        if (proof.kind == ProofKind.link && isExternalHttpProofUrl(req.path)) {
          unawaited(showProofPreviewSheet(context, proof));
          return;
        }
        unawaited(buildDefaultCockpitFilePreviewOpener(context)(req));
      },
      child: ConstrainedBox(
        constraints: onPaper
            ? const BoxConstraints(minHeight: CockpitCardTokens.actionTouchSize)
            : const BoxConstraints(
                maxWidth: CockpitCardTokens.proofChipMaxWidth,
              ),
        child: DecoratedBox(
          decoration: smoothDecoration(
            color: onPaper ? null : infoColor.withValues(alpha: _tintAlpha),
            borderRadius: radius,
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: onPaper ? AppSpacing.none : AppSpacing.s1_5,
              vertical: AppSpacing.xs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  proofKindIcon(proof.kind),
                  size: onPaper ? AppIconSize.sm : AppIconSize.xxs,
                  color: infoColor,
                ),
                const SizedBox(width: AppSpacing.xs),
                Flexible(
                  child: Text(
                    compact
                        ? '1 个附件'
                        : proof.label == proof.value
                        ? proof.value
                        : '${proof.label} · ${proof.value}',
                    maxLines: onPaper ? null : 1,
                    overflow: onPaper
                        ? TextOverflow.clip
                        : TextOverflow.ellipsis,
                    style: PartnerTypography.monoNum(
                      compact ? infoColor : tokens.textPrimary,
                      size: onPaper
                          ? PartnerTypography.bodySmall
                          : PartnerTypography.label,
                      weight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Icon(
                  AppIcons.arrowUpRight,
                  size: AppIconSize.xxs,
                  color: tokens.textTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 卡片底部单行图标动作钮：36dp 线框圆钮 + 48dp 命中区（令牌取 `CockpitCardTokens`）。
///
/// `key` 落在 48dp 命中区上，`surfaceKey` 落在 36dp 可视圆钮上，布局断言各自取值。
class CockpitIconActionButton extends StatelessWidget {
  const CockpitIconActionButton({
    super.key,
    required this.icon,
    required this.semanticLabel,
    required this.onPressed,
    this.surfaceKey,
    this.selected = false,
    this.filled = false,
  });

  final IconData icon;

  /// 无障碍与长按提示用的动作名（如「发指令」「问伙伴」「停止」）。
  final String semanticLabel;
  final VoidCallback? onPressed;
  final Key? surfaceKey;

  /// 展开态（例如「发指令」输入条已展开）。
  final bool selected;

  /// 实心主色圆钮（快车道发送键）；默认是线框图标钮。
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final PartnerTokenColors tokens = context.tokenColors;
    final bool enabled = onPressed != null;
    final Color iconColor = filled
        ? theme.colorScheme.onPrimary
        : (enabled ? tokens.iconSecondary : tokens.textTertiary);
    final BorderRadius pebbleRadius = BorderRadius.circular(
      context.shape.drawerIconPebble,
    );
    final Widget buttonSurface = DecoratedBox(
      key: surfaceKey,
      decoration: smoothDecoration(
        color: filled
            ? theme.colorScheme.primary
            : (selected ? tokens.primaryTint1 : null),
        borderRadius: pebbleRadius,
        borderColor: filled ? null : tokens.dividerLine,
        borderWidth: CockpitCardTokens.cardBorderWidth,
      ),
      child: SizedBox(
        width: CockpitCardTokens.actionIconSize,
        height: CockpitCardTokens.actionIconSize,
        child: Center(
          child: Icon(icon, size: AppIconSize.sm, color: iconColor),
        ),
      ),
    );
    return Semantics(
      label: semanticLabel,
      enabled: enabled,
      child: Tooltip(
        message: semanticLabel,
        child: AppTapTarget(
          onTap: onPressed,
          borderRadius: pebbleRadius,
          child: SizedBox(
            width: CockpitCardTokens.actionTouchSize,
            height: CockpitCardTokens.actionTouchSize,
            child: Center(child: buttonSurface),
          ),
        ),
      ),
    );
  }
}

/// 左滑动作底板：跟手左移时在卡尾露出动作图标与文案（契约 `08` §8.19.1 第二段与第三段）。
class CockpitSwipeActionBackground extends StatelessWidget {
  const CockpitSwipeActionBackground({
    super.key,
    required this.icon,
    required this.label,
    this.tint,
  });

  final IconData icon;
  final String label;
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color foreground = tint ?? tokens.textSecondary;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: CockpitCardTokens.cardPadH,
      ),
      child: Align(
        alignment: Alignment.centerRight,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: AppIconSize.sm, color: foreground),
            const SizedBox(width: AppSpacing.xs),
            Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: PartnerTypography.label,
                fontWeight: FontWeight.w500,
                color: foreground,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 按需展开的单行输入条容器：默认态高度归零，展开与收起都带中间帧。
///
/// 这里不用 AnimatedSize：输入框获得焦点或出现清除钮时会在本轮布局内改变自身高度，
/// 触发 RenderAnimatedSize 重入布局断言；改用高度系数过渡，行为等价且完全自持。
class CockpitExpandingSheet extends StatelessWidget {
  const CockpitExpandingSheet({
    super.key,
    required this.expanded,
    required this.child,
  });

  /// 是否展开。
  final bool expanded;

  /// 展开态内容；收起态传空占位，保证卡内零输入框。
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: expanded ? 1 : 0),
      duration: MotionHelper.effectiveDuration(context, PartnerTheme.normal),
      curve: PartnerTheme.curveStandard,
      builder: (BuildContext context, double factor, Widget? inner) {
        if (factor <= 0.001) {
          // 收起态零高度零占位：卡内保持零输入框。
          return const SizedBox.shrink();
        }
        return ClipRect(
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: factor,
            child: inner,
          ),
        );
      },
      child: expanded ? child : const SizedBox.shrink(),
    );
  }
}

/// 0 秒快车道内联指令输入条（替代令人发怵的 `[打回修改]` 按钮）。
///
/// 输入框上方明确显示目标会话标题；若已发生续跑换壳，显式标注已切至最新续跑会话。
class CockpitFastTrackInputBar extends StatefulWidget {
  const CockpitFastTrackInputBar({
    super.key,
    required this.item,
    required this.busy,
    required this.onSubmit,
    this.autofocus = false,
  });

  final RootMissionItem item;
  final bool busy;
  final Future<bool> Function(String instruction) onSubmit;
  final bool autofocus;

  @override
  State<CockpitFastTrackInputBar> createState() =>
      _CockpitFastTrackInputBarState();
}

class _CockpitFastTrackInputBarState extends State<CockpitFastTrackInputBar> {
  final TextEditingController _controller = TextEditingController();
  String? _errorText;
  bool _sending = false;

  bool get _isBusy => widget.busy || _sending;

  @override
  void didUpdateWidget(covariant CockpitFastTrackInputBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id) {
      _controller.clear();
      _errorText = null;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isBusy) return;
    final String text = _controller.text.trim();
    if (text.isEmpty) {
      setState(() => _errorText = '请先输入修改意见或下一步指令');
      return;
    }
    setState(() {
      _errorText = null;
      _sending = true;
    });
    try {
      final bool ok = await widget.onSubmit(text);
      if (ok && mounted) {
        _controller.clear();
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final RootMissionItem item = widget.item;
    final String targetTitle =
        (item.canonicalTargetTitle?.trim().isNotEmpty ?? false)
        ? item.canonicalTargetTitle!.trim()
        : item.title;
    final String targetHint = item.isHandoffRerouted
        ? '已自动切至最新续跑会话：$targetTitle'
        : '发送至：$targetTitle';

    // 紧致单行：只有交棒改投时才多占一行显式标注目标会话，其余情况一行输入条 + 内嵌小圆发送键。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (item.isHandoffRerouted) ...<Widget>[
          Text(
            targetHint,
            key: ValueKey<String>('cockpit_fast_track_target_${item.id}'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: PartnerTypography.label,
              color: SemanticColors.infoOf(context),
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[
            Expanded(
              child: AppInput(
                key: ValueKey<String>('cockpit_fast_track_input_${item.id}'),
                controller: _controller,
                hint: item.isRemote
                    ? '直接给电脑发修改意见或下一步指令...'
                    : '直接发修改意见或下一步指令...',
                errorText: _errorText,
                minLines: 1,
                maxLines: 1,
                isDense: true,
                autofocus: widget.autofocus,
                onSubmitted: (_) => unawaited(_submit()),
                onChanged: (_) {
                  if (_errorText != null) {
                    setState(() => _errorText = null);
                  }
                },
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            CockpitIconActionButton(
              key: ValueKey<String>('cockpit_fast_track_send_${item.id}'),
              surfaceKey: ValueKey<String>(
                'cockpit_fast_track_send_surface_${item.id}',
              ),
              icon: AppIcons.send,
              semanticLabel: '发送指令',
              filled: true,
              onPressed: _isBusy ? null : () => unawaited(_submit()),
            ),
          ],
        ),
      ],
    );
  }
}

/// 识别「已在电脑端或别处处理」的并发竞态异常，避免对用户误报故障。
bool isAskAlreadyHandledError(Object error) {
  final String text = error.toString().toLowerCase();
  for (final String marker in const <String>[
    'already_resolved',
    'already_answered',
    'already_handled',
    'not_found',
    'request_not_found',
    'expired',
    'cancelled',
    'canceled',
    'stale',
    'gone',
    'no pending',
  ]) {
    if (text.contains(marker)) return true;
  }
  return false;
}
