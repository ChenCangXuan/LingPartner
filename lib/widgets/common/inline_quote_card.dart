/// 已发用户消息气泡内的紧凑蓝色内联引用卡（双端共用，支柱六第 2 条）。
///
/// 供伙伴对话页 [PartnerMessageBubble] 与远控工作台 `RemoteUserMessageBubble` /
/// `RemotePendingEcho` 共用：
/// - [parseBubbleQuoteSegments] 将消息文本中的独立 `> ` Markdown 引用块拆为有序的
///   引用段与正文段，支持同一条消息内穿插多段引用；
/// - [InlineQuoteCard] 默认折叠展示 1–2 行，轻点弹出完整原文对话框，可选提供
///   「定位原消息」回调用于滚回原气泡。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_center_dialog.dart';
import 'quote_aware_text_editing_controller.dart' show inlineQuotePreviewLine;

/// 已发用户消息拆分出的片段（引用段或普通正文段）。
sealed class BubbleContentSegment {
  const BubbleContentSegment();
}

/// 一段独立的 `> ` 引用原文。
final class BubbleQuoteSegment extends BubbleContentSegment {
  const BubbleQuoteSegment(this.quote);

  final String quote;
}

/// 一段普通正文。
final class BubbleTextSegment extends BubbleContentSegment {
  const BubbleTextSegment(this.text);

  final String text;
}

final RegExp _quoteLinePattern = RegExp(r'^ {0,3}> ?');
final RegExp _fenceOpenPattern = RegExp(r'^(`{3,}|~{3,})\s*$');

/// 将已发用户消息拆为有序的引用段与正文段。
///
/// 支持同一条消息中任意数量、任意位置的独立 `> ` 引用块；若整条消息不含独立引用块，
/// 返回单条 [BubbleTextSegment]（不触发任何额外卡片渲染）。
List<BubbleContentSegment> parseBubbleQuoteSegments(String raw) {
  final String normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (!normalized.contains('>')) {
    return normalized.isEmpty
        ? const <BubbleContentSegment>[]
        : <BubbleContentSegment>[BubbleTextSegment(normalized)];
  }
  final List<String> lines = normalized.split('\n');
  final List<BubbleContentSegment> segments = <BubbleContentSegment>[];
  final List<String> plainBuffer = <String>[];
  final List<String> quoteBuffer = <String>[];
  bool inCodeFence = false;
  String? fenceMarker;

  void flushPlain() {
    if (plainBuffer.isEmpty) return;
    final String joined = plainBuffer.join('\n').trim();
    plainBuffer.clear();
    if (joined.isNotEmpty) {
      segments.add(BubbleTextSegment(joined));
    }
  }

  void flushQuote() {
    if (quoteBuffer.isEmpty) return;
    final String unwrapped = _unwrapProtectiveFence(quoteBuffer.join('\n').trim());
    quoteBuffer.clear();
    if (unwrapped.isNotEmpty) {
      segments.add(BubbleQuoteSegment(unwrapped));
    }
  }

  for (final String line in lines) {
    final String trimmed = line.trim();
    if (quoteBuffer.isEmpty) {
      if (!inCodeFence && (trimmed.startsWith('```') || trimmed.startsWith('~~~'))) {
        inCodeFence = true;
        fenceMarker = trimmed.startsWith('```') ? '```' : '~~~';
        plainBuffer.add(line);
        continue;
      }
      if (inCodeFence) {
        plainBuffer.add(line);
        if (fenceMarker != null && trimmed.startsWith(fenceMarker)) {
          inCodeFence = false;
          fenceMarker = null;
        }
        continue;
      }
    }

    if (_quoteLinePattern.hasMatch(line)) {
      flushPlain();
      quoteBuffer.add(line.replaceFirst(_quoteLinePattern, ''));
    } else {
      flushQuote();
      plainBuffer.add(line);
    }
  }
  flushQuote();
  flushPlain();

  final bool hasQuote = segments.any(
    (BubbleContentSegment s) => s is BubbleQuoteSegment,
  );
  if (!hasQuote) {
    return normalized.isEmpty
        ? const <BubbleContentSegment>[]
        : <BubbleContentSegment>[BubbleTextSegment(normalized)];
  }
  return segments;
}

/// 若发送序列化时为保护内嵌围栏在外层包了一层更长反引号围栏，展示时优雅剥除最外层保护壳。
String _unwrapProtectiveFence(String raw) {
  final List<String> lines = raw.split('\n');
  if (lines.length < 3) return raw;
  final RegExpMatch? first = _fenceOpenPattern.firstMatch(lines.first.trim());
  if (first == null) return raw;
  final String fence = first.group(1)!;
  if (lines.last.trim() != fence) return raw;
  final String inner = lines.sublist(1, lines.length - 1).join('\n');
  // 只有内部确实含较短代码围栏时才认定外层为序列化保护壳。
  if (RegExp(r'^\s*(?:`{3,}|~{3,})', multiLine: true).hasMatch(inner)) {
    return inner;
  }
  return raw;
}

/// 已发用户气泡内的紧凑蓝色内联引用卡。
///
/// 默认折叠 1–2 行。调用方给 [onTap] 时轻点直接走该行为（伙伴对话页即滚回并高亮
/// 被引原消息）；未给时回落到弹窗查看完整原文，弹窗内可再提供 [onJumpToSource]。
class InlineQuoteCard extends StatelessWidget {
  const InlineQuoteCard({
    super.key,
    required this.quote,
    this.onTap,
    this.onJumpToSource,
  });

  /// 完整引用原文。
  final String quote;

  /// 自定义点击行为；为空时默认弹出完整原文查看框。
  final VoidCallback? onTap;

  /// 可选「定位原消息」回调（在完整原文弹窗内呈现）。
  final VoidCallback? onJumpToSource;

  Future<void> _showFullQuoteDialog(BuildContext context) async {
    final PartnerTokenColors tokens = context.tokenColors;
    final VoidCallback? jump = onJumpToSource;
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '引用原文',
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Flexible(
              child: SingleChildScrollView(
                child: SelectionArea(
                  child: Text(
                    quote,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodyMedium,
                      height: AppSpacing.textLineHeightRelaxed,
                      color: tokens.textPrimary,
                    ),
                  ),
                ),
              ),
            ),
            if (jump != null) ...<Widget>[
              const SizedBox(height: AppSpacing.md),
              Align(
                alignment: Alignment.centerRight,
                child: GestureDetector(
                  key: const ValueKey<String>('inline_quote_jump_to_source'),
                  onTap: () {
                    Navigator.of(context).pop();
                    jump();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.md,
                      vertical: AppSpacing.xs,
                    ),
                    decoration: smoothDecoration(
                      color: tokens.chartAccentBlue.withValues(alpha: 0.14),
                      radius: AppRadius.panel,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          AppIcons.cornerUpLeft,
                          size: AppIconSize.sm,
                          color: tokens.chartAccentBlue,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Text(
                          '定位原消息',
                          style: TextStyle(
                            fontSize: PartnerTypography.bodySmall,
                            fontWeight: FontWeight.w500,
                            color: tokens.chartAccentBlue,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color accent = tokens.chartAccentBlue;
    final String preview = inlineQuotePreviewLine(quote);
    return Semantics(
      button: true,
      label: onTap == null ? '引用内容：$preview，轻点查看全文' : '引用内容：$preview，轻点定位原消息',
      child: GestureDetector(
        onTap: onTap ?? () => _showFullQuoteDialog(context),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          decoration: smoothDecoration(
            color: accent.withValues(alpha: 0.10),
            radius: AppRadius.panel,
            borderColor: accent.withValues(alpha: 0.24),
            borderWidth: AppSpacing.hairline,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: AppSpacing.half + AppSpacing.hairline,
                height: AppSpacing.md,
                margin: const EdgeInsets.only(top: AppSpacing.half),
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: AppRadius.borderMicro,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Flexible(
                child: Text(
                  preview.isEmpty ? quote : preview,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    height: AppSpacing.textLineHeightCompact,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
