import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/composer_attachment_tray.dart';
import '../../widgets/common/micro_chip.dart';
import '../../widgets/common/min_touch_target.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'remote_composer_attachments_bar.dart';

/// 远控输入栏的四形态（闭集）。
///
/// - [canSend]：空闲，发送键是实心箭头，按下即发。
/// - [generating]：电脑端正在生成，发送键变方形停止键。
/// - [queued]：生成中且已排了下一句，发送键仍是停止键，旁边多一枚排队标记。
/// - [disabled]：未连接或只读，整条输入栏留在原位但不接收输入。
enum RemoteComposerShape { canSend, generating, queued, disabled }

/// 附件草稿的两种来源。
enum RemoteComposerAttachmentKind { image, workspaceFile }

/// 附件上传状态。工作区文件上传失败时停在 [failed]，可原地重试。
enum RemoteAttachmentUploadState { ready, uploading, failed }

/// 输入区缩略图的解码缓存：一枚附件只解一次，之后每次重建都直接读。
///
/// 为什么要单独一个类：输入区在击键期间会反复重建，若在 build 里解码，
/// 每敲一个字就把每张图重解一遍，缓存里的图像实例也跟着涨。把解码收进
/// 这里以后，[decodeCount] 只随新挂的附件增长，[liveCount] 只随附件增减
/// 变化，与击键次数无关——这两条正是回归测试盯的东西。
class RemoteAttachmentPreviewCache {
  final Map<String, Uint8List> _decoded = <String, Uint8List>{};

  /// 真正做过 base64 解码的次数（测试观察用，产品不读）。
  int decodeCount = 0;

  /// 当前存活的自解码缓存条数（测试观察用）。
  int get liveCount => _decoded.length;

  /// 取这枚附件的缩略图字节；取不到返回 null（画占位图）。
  Uint8List? resolve(RemoteAttachmentDraft att) {
    final Uint8List? ready = att.previewBytes ?? att.bytes;
    if (ready != null) {
      return ready;
    }
    final Uint8List? hit = _decoded[att.id];
    if (hit != null) {
      return hit;
    }
    final PromptImage? image = att.image;
    if (image == null) {
      return null;
    }
    final Uint8List bytes = base64Decode(image.base64Data);
    decodeCount += 1;
    _decoded[att.id] = bytes;
    return bytes;
  }

  /// 附件被删掉时同步清缓存，避免已移除的图一直占着内存。
  void retainOnly(Iterable<String> ids) {
    final Set<String> keep = ids.toSet();
    _decoded.removeWhere((String id, _) => !keep.contains(id));
  }
}

/// 输入栏里一枚附件草稿（图片或已上传到工作区文件）。
///
/// 图片走 [image]（内联给 prompt）；工作区文件走 [workspacePath]（正文里以
/// `@路径` 引用），两者互斥。上传失败的草稿保留 [bytes] 以便重试，但
/// [bytes] 只在本次进程内有效——重启后界面不再假称可重试。
class RemoteAttachmentDraft {
  const RemoteAttachmentDraft({
    required this.id,
    required this.kind,
    required this.name,
    this.image,
    this.workspacePath,
    this.bytes,
    this.previewBytes,
    this.state = RemoteAttachmentUploadState.ready,
    this.errorText,
    this.instant = false,
    this.reusedInSession = false,
    this.ownerId,
    this.sha256,
  });

  final String id;
  final RemoteComposerAttachmentKind kind;
  final String name;
  final PromptImage? image;
  final String? workspacePath;

  /// 原始字节，仅用于失败重试；重启后为 null。
  final Uint8List? bytes;

  /// 已解码的缩略图字节：挂附件时解一次并缓存在这里。
  ///
  /// 输入区在击键期间会反复重建，缩略条每次都要画图；解码只做一次，
  /// 渲染直接读这份字节，不在 build 里再 base64 解码一遍。
  final Uint8List? previewBytes;

  final RemoteAttachmentUploadState state;
  final String? errorText;

  /// 是否命中秒传（同内容复用，未重复传输正文）。
  final bool instant;

  /// 是否复用了当前会话上传目录中原本就存在的文件（草稿移除时不得误删旧文件）。
  final bool reusedInSession;

  /// 这项上传的归属凭证：移除时凭它证明「删的就是这次选的那一份」。
  ///
  /// 空表示这次上传没有拿到归属（旧电脑不支持，或还没传上去），
  /// 此时只能从草稿里移除，不能要求电脑回收。
  final String? ownerId;

  /// 上传内容摘要，与 [ownerId] 一起作为撤销凭证。
  final String? sha256;

  /// 是否具备让电脑按凭证回收的完整条件。
  bool get canRevokeRemote =>
      workspacePath != null &&
      (ownerId ?? '').isNotEmpty &&
      (sha256 ?? '').isNotEmpty &&
      !reusedInSession;

  RemoteAttachmentDraft copyWith({
    String? id,
    RemoteComposerAttachmentKind? kind,
    String? name,
    PromptImage? image,
    String? workspacePath,
    Uint8List? bytes,
    Uint8List? previewBytes,
    RemoteAttachmentUploadState? state,
    String? errorText,
    bool? instant,
    bool? reusedInSession,
    String? ownerId,
    String? sha256,
    bool clearError = false,
    bool clearBytes = false,
  }) {
    final RemoteComposerAttachmentKind resolvedKind = kind ?? this.kind;
    return RemoteAttachmentDraft(
      id: id ?? this.id,
      kind: resolvedKind,
      name: name ?? this.name,
      image: image ?? this.image,
      workspacePath: workspacePath ?? this.workspacePath,
      bytes: clearBytes ? null : (bytes ?? this.bytes),
      previewBytes: previewBytes ??
          (clearBytes && resolvedKind != RemoteComposerAttachmentKind.image
              ? null
              : this.previewBytes),
      state: state ?? this.state,
      errorText: clearError ? null : (errorText ?? this.errorText),
      instant: instant ?? this.instant,
      reusedInSession: reusedInSession ?? this.reusedInSession,
      ownerId: ownerId ?? this.ownerId,
      sha256: sha256 ?? this.sha256,
    );
  }
}

/// 一条会话的输入栏草稿：正文 + 附件 + 发送档位。
///
/// 草稿按 `sessionId` 隔离保存在页面级状态里，切会话再切回来不丢；
/// 进程内有效即可，不落盘（正文可能含用户隐私内容）。
class RemoteComposerDraft {
  const RemoteComposerDraft({
    this.text = '',
    this.attachments = const <RemoteAttachmentDraft>[],
    this.mode = PromptMode.steer,
    this.agentPreset,
  });

  static const RemoteComposerDraft empty = RemoteComposerDraft();

  final String text;
  final List<RemoteAttachmentDraft> attachments;

  /// 发送档位：只有引导（steer）与排队（queue）两档。
  ///
  /// **默认引导**：生成中追加一句，意图几乎一定是立刻纠正方向或补信息；
  /// 排队要等它把这一整轮做完（长回合里可能是半小时后），只该在显式选择时用。
  final PromptMode mode;

  /// 这条会话当前生效的智能体预设 id。
  ///
  /// 可空，且只在宿主确实持有预设能力时才有值：空表示「宿主没说」，
  /// 输入栏此时按清单里的默认预设回显，不当成用户选过。
  /// 真源仍由宿主持有，输入栏只是读它、写回它。
  final String? agentPreset;

  bool get isEmpty => text.trim().isEmpty && attachments.isEmpty;

  RemoteComposerDraft copyWith({
    String? text,
    List<RemoteAttachmentDraft>? attachments,
    PromptMode? mode,
    String? agentPreset,
  }) {
    return RemoteComposerDraft(
      text: text ?? this.text,
      attachments: attachments ?? this.attachments,
      mode: mode ?? this.mode,
      agentPreset: agentPreset ?? this.agentPreset,
    );
  }
}

/// 输入栏形态的唯一判定入口：优先级 disabled > queued > generating > canSend。
abstract final class RemoteComposerShapeResolver {
  static RemoteComposerShape of({
    required bool connected,
    required bool running,
    required int queuedCount,
    String? disabledReason,
  }) {
    if (!connected || disabledReason != null) {
      return RemoteComposerShape.disabled;
    }
    if (running) {
      return queuedCount > 0
          ? RemoteComposerShape.queued
          : RemoteComposerShape.generating;
    }
    return RemoteComposerShape.canSend;
  }
}

/// @ 文件候选面板。
class RemoteMentionPanel extends StatelessWidget {
  const RemoteMentionPanel({
    super.key,
    required this.candidates,
    required this.loading,
    required this.onPick,
    this.maxHeight,
  });

  final List<FileReferenceCandidate> candidates;
  final bool loading;
  final ValueChanged<FileReferenceCandidate> onPick;

  /// 浮层限高；为空时按内容自然高度（旧行为）。
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    return RemoteComposerPanel(
      title: '工作区文件引用',
      maxHeight: maxHeight,
      children: <Widget>[
        if (loading)
          const RemoteComposerPanelHint(text: '正在找匹配的文件…')
        else if (candidates.isEmpty)
          const RemoteComposerPanelHint(text: '没有匹配的文件')
        else
          for (final FileReferenceCandidate candidate in candidates)
            RemoteComposerPanelRow(
              icon: candidate.isDirectory ? AppIcons.folder : AppIcons.fileText,
              title: candidate.name,
              subtitle: candidate.parent.isEmpty ? null : candidate.parent,
              tooltip: candidate.isDirectory ? '进入这个目录' : '选择这个文件',
              onTap: () => onPick(candidate),
            ),
      ],
    );
  }
}

/// / 指令候选面板。
class RemoteSlashPanel extends StatelessWidget {
  const RemoteSlashPanel({
    super.key,
    required this.commands,
    required this.loading,
    required this.onPick,
    this.maxHeight,
  });

  final List<RemoteSlashCommand> commands;
  final bool loading;
  final ValueChanged<RemoteSlashCommand> onPick;

  /// 浮层限高；为空时按内容自然高度（旧行为）。
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    return RemoteComposerPanel(
      title: '斜杠指令',
      maxHeight: maxHeight,
      children: <Widget>[
        if (loading)
          const RemoteComposerPanelHint(text: '正在读取指令…')
        else if (commands.isEmpty)
          const RemoteComposerPanelHint(text: '这台电脑没有可用指令')
        else
          for (final RemoteSlashCommand command in commands)
            RemoteComposerPanelRow(
              icon: AppIcons.terminal,
              title: '/${command.name}',
              subtitle: command.description,
              tooltip: '使用这个指令',
              onTap: () => onPick(command),
            ),
      ],
    );
  }
}

/// 候选面板外壳（标题 + 若干行）。
class RemoteComposerPanel extends StatelessWidget {
  const RemoteComposerPanel({
    super.key,
    required this.title,
    required this.children,
    this.maxHeight,
  });

  final String title;
  final List<Widget> children;

  /// 面板内容区限高；为空时按内容自然高度（旧行为）。
  ///
  /// 传值后内容区走 [ConstrainedBox] + [SingleChildScrollView]：键盘顶起时
  /// 面板不会把输入胶囊挤出屏幕，超高部分在面板内部滚动。
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final double? scrollMax = maxHeight;
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        radius: context.shape.card,
        borderColor: tokens.dividerLine,
        borderWidth: AppSpacing.hairline,
      ),
      padding: const EdgeInsets.all(AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Text(
              title,
              style: PartnerTypography.chatBody(tokens).copyWith(
                fontSize: PartnerTypography.label,
                fontWeight: FontWeight.w600,
                color: tokens.textTertiary,
              ),
            ),
          ),
          if (scrollMax == null)
            ...children
          else
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: scrollMax),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: children,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 面板里的一行候选。
class RemoteComposerPanelRow extends StatelessWidget {
  const RemoteComposerPanelRow({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.tooltip,
    this.semanticsLabel,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;

  /// 命中区与语义标签用的动作说明；缺省时退化为标题。
  final String? tooltip;

  /// 显式读屏标签；为空时沿用 [MinTouchTarget] 的语义（只有 tooltip 通道）。
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final String? sub = subtitle;
    final String? label = semanticsLabel;
    final Widget row = MinTouchTarget(
      tooltip: tooltip ?? title,
      child: InkWell(
        onTap: onTap,
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.listItemRadius),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.s1_5,
          ),
          child: Row(
            children: <Widget>[
              // 候选行图标用中性色（契约 §8.12g.8）：候选是清单，不是行动号召。
              ExcludeSemantics(
                child: Icon(
                  icon,
                  size: AppIconSize.xs,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PartnerTypography.chatBody(tokens).copyWith(
                        fontSize: PartnerTypography.bodySmall,
                        color: tokens.textPrimary,
                      ),
                    ),
                    if (sub != null && sub.isNotEmpty)
                      Text(
                        sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PartnerTypography.chatBody(tokens).copyWith(
                          fontSize: PartnerTypography.label,
                          color: tokens.textTertiary,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (label == null) {
      return row;
    }
    return Semantics(container: true, button: true, label: label, child: row);
  }
}

/// 面板里的一行说明（加载中 / 没有匹配 / 没有指令）。
class RemoteComposerPanelHint extends StatelessWidget {
  const RemoteComposerPanelHint({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.s1_5,
      ),
      child: Text(
        text,
        style: PartnerTypography.chatBody(tokens).copyWith(
          fontSize: PartnerTypography.label,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 输入栏浮层限高与预设快切（P6 支线 D）
// ---------------------------------------------------------------------------

/// 预设胶囊行的键（自动化与测试定位）。
const Key remotePresetStripKey = ValueKey<String>(
  'remote.composer.preset.strip',
);

/// 预设选择器浮层的键。
const Key remotePresetPickerKey = ValueKey<String>(
  'remote.composer.preset.picker',
);

/// 预设微胶囊的视觉高度：单行紧凑 26dp，触控区由 [MinTouchTarget] 补足至 48dp。
const double _presetChipHeight = 26;

/// 输入栏上浮层的几何真源：键盘顶起时浮层最多能占多高。
///
/// 单独成类的原因：面板限高与测试判读必须走同一条公式，字面量只写一次，
/// 页面与输入栏都不再自带第二份数字。
abstract final class RemoteComposerOverlayMetrics {
  /// 浮层限高上限（dp）。
  static const double panelMaxHeightCap = 240;

  /// 浮层占「去掉键盘后的可用高度」的比例上限。
  static const double panelMaxHeightFactor = 0.45;

  /// 辅助条与预设微胶囊行高度：26dp 极简紧凑条（点区由 MinTouchTarget 扩展至 48dp）。
  static const double presetStripHeight = _presetChipHeight;

  /// 预设选择器浮层的紧凑限高。
  static const double presetPickerMaxHeight = 200;

  /// 浮层可用高度：父约束高度减掉键盘占位，且不为负。
  ///
  /// 为什么不从屏幕高算：工作台 Scaffold 没有关掉 resizeToAvoidBottomInset，
  /// 键盘弹起时 body 已经被压过一次。这里再减一次键盘高度是刻意留的余量——
  /// 宁可浮层矮一点，也不能把输入胶囊顶出去。
  static double availableHeight({
    required double parentHeight,
    required double keyboardInset,
  }) {
    final double raw = parentHeight - keyboardInset;
    return raw > 0 ? raw : 0;
  }

  /// 面板标题行的固定预留（标题一行 + 面板内边距）。
  ///
  /// 算候选列表限高时先扣掉它，整块浮层才不会超出 [overlayBudget] 的预算。
  static const double panelHeaderAllowance = 34;

  /// 浮层总预算：min([panelMaxHeightCap], 可用高度 × [panelMaxHeightFactor])，
  /// 且不为负。
  static double overlayBudget({
    required double parentHeight,
    required double keyboardInset,
  }) {
    final double factored =
        availableHeight(
          parentHeight: parentHeight,
          keyboardInset: keyboardInset,
        ) *
        panelMaxHeightFactor;
    final double limited = factored < panelMaxHeightCap
        ? factored
        : panelMaxHeightCap;
    return limited > 0 ? limited : 0;
  }

  /// 候选列表区限高：浮层总预算减掉标题预留，且不为负。
  ///
  /// 面板里标题行固定不动，只有候选列表在这个高度内滚动。
  static double panelMaxHeight({
    required double parentHeight,
    required double keyboardInset,
  }) {
    final double list =
        overlayBudget(
          parentHeight: parentHeight,
          keyboardInset: keyboardInset,
        ) -
        panelHeaderAllowance;
    return list > 0 ? list : 0;
  }
}

/// 输入胶囊上方的紧凑预设微胶囊（单枚平面触发器，点按弹出竖向底栏选择器）。
///
/// 只在电脑端持有预设清单时挂载：清单为空时不渲染、不占高度。
/// 视觉为 26dp 单枚紧凑平面微胶囊，避免横排一长排大胶囊堆砌在输入栏上方。
class RemotePresetStrip extends StatelessWidget {
  const RemotePresetStrip({
    super.key,
    required this.presets,
    required this.selected,
    required this.open,
    required this.locked,
    required this.busy,
    required this.onToggle,
    required this.onPick,
  });

  final List<AgentPresetInfo> presets;

  /// 当前回显的预设（草稿里的 id，或清单里的默认预设）。
  final AgentPresetInfo? selected;

  /// 兼容旧接口的展开态标记（竖向选择器已收拢至底栏弹层）。
  final bool open;

  /// 会话已开始（非空白）时上游不允许切换，本微胶囊只读。
  final bool locked;

  /// 正在等电脑端回执：微胶囊暂时不响应点击。
  final bool busy;

  final VoidCallback onToggle;

  /// 点了某个预设（是否真能切换由调用点判定）。
  final ValueChanged<AgentPresetInfo> onPick;

  @override
  Widget build(BuildContext context) {
    final AgentPresetInfo? current =
        selected ?? (presets.isEmpty ? null : presets.first);
    if (current == null) {
      return const SizedBox.shrink();
    }
    return _presetChip(context, current);
  }

  Widget _presetChip(BuildContext context, AgentPresetInfo preset) {
    final String label = labelAgentPreset(preset);
    final String tooltip = locked ? '该会话已开始，预设不可切换' : '切换预设：$label';
    final String semanticLabel = locked ? '预设 $label，只读' : '预设 $label，当前已选';
    // 几何与命中区统一走 MicroChip：视觉 26dp、触控 48dp 无位移扩区都在那里定死，
    // 这里只决定文案与只读语义，不再自备第二套数字与第二套扩区实现。
    return MicroChip(
      label: label,
      icon: locked ? AppIcons.lock : AppIcons.aiSpark,
      showChevron: !locked,
      tooltip: tooltip,
      semanticLabel: semanticLabel,
      selected: !locked,
      readOnly: locked,
      onTap: busy ? null : onToggle,
    );
  }
}
