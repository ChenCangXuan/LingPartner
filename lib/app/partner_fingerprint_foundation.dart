import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_radius.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/folio_tokens.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../core/utils/task_date_utils.dart';
import '../data/memory/memory_store.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../partner/l0_anchor_reader.dart';
import '../partner/persona_prompt.dart';
import '../partner/self_state_reader.dart';
import '../partner/self_state_renderer.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_info_pill.dart';
import 'partner_home_folio.dart';
import 'partner_settings_sections.dart';

/// 「底色与状态」段：只读 L0/L2 投影与折叠维护入口。
class PartnerFingerprintFoundationSection extends StatefulWidget {
  const PartnerFingerprintFoundationSection({
    super.key,
    required this.personaKey,
    required this.layer,
    required this.tableReady,
    required this.foundationReady,
    required this.onRetry,
    required this.selfState,
    required this.anchor,
    required this.clearNote,
    required this.readAsset,
    required this.onClearMemory,
    required this.loadKeptUnsnapshotted,
    required this.onOpenKeptUnsnapshotted,
    required this.onOpenPersonaPanel,
  });

  final String? personaKey;
  final PartnerDataLayer? layer;
  final bool tableReady;
  final bool foundationReady;
  final Future<void> Function() onRetry;
  final SelfStateReadResult? selfState;
  final L0AnchorReadResult? anchor;
  final String? clearNote;
  final Future<String?> Function(String path)? readAsset;
  final Future<String?> Function() onClearMemory;
  final Future<List<MemoryRepairOutcome>> Function() loadKeptUnsnapshotted;
  final Future<void> Function() onOpenKeptUnsnapshotted;
  final VoidCallback onOpenPersonaPanel;

  @override
  State<PartnerFingerprintFoundationSection> createState() =>
      _PartnerFingerprintFoundationSectionState();
}

class _PartnerFingerprintFoundationSectionState
    extends State<PartnerFingerprintFoundationSection> {
  final Set<int> _collapsedAnchorSections = <int>{};
  bool _maintenanceExpanded = true;
  bool _retrying = false;

  Future<void> _retry() async {
    if (_retrying) return;
    setState(() => _retrying = true);
    try {
      await widget.onRetry();
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: PageStorageKey(('partner.home.foundation', widget.personaKey)),
      primary: false,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        if (widget.foundationReady && widget.personaKey == null)
          _unavailable(context)
        else ...[
          _buildStateCard(context),
          const SizedBox(height: AppSpacing.xl),
          _buildAnchorCard(context),
        ],
        const SizedBox(height: AppSpacing.xl),
        _buildMaintenance(context),
      ],
    );
  }

  // 尚未确定人格时两份资料均未发起读取，不能分别报成文件缺失。
  Widget _unavailable(BuildContext context) {
    final tokens = context.tokenColors;
    return AppCard(
      key: AutomationKeys.partnerFingerprintState,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FolioHeading(
            '档案暂时无法读取',
            action: AppButton(
              label: _retrying ? '读取中' : '重试',
              icon: AppIcons.refresh,
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              onPressed: _retrying ? null : _retry,
            ),
          ),
          _note(tokens, kSettingsNotReadyNote),
          const SizedBox(height: AppSpacing.md),
          const FolioRule(),
          const SizedBox(height: AppSpacing.md),
          _anchorBadge(tokens, key: AutomationKeys.partnerFingerprintAnchor),
        ],
      ),
    );
  }

  Widget _anchorBadge(PartnerTokenColors tokens, {Key? key}) => Wrap(
    key: key,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: AppSpacing.xs,
    children: <Widget>[
      Icon(AppIcons.lock, size: AppIconSize.xs, color: tokens.textTertiary),
      Text('出厂锚点 · 永不漂移', style: FolioTokens.caption(tokens)),
    ],
  );

  Widget _buildStateCard(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<Widget> rows = <Widget>[];
    final SelfStateReadResult? result = widget.selfState;
    if (!widget.foundationReady) {
      rows.add(_note(tokens, '正在读状态快照…'));
    } else if (widget.layer == null) {
      rows.add(_note(tokens, '暂时无法读取关系与基调'));
    } else if (result == null) {
      rows.add(_note(tokens, '读不到状态快照'));
    } else if (result.status == SelfStateReadStatus.missing) {
      rows.add(_note(tokens, '尚未产生每日整理快照'));
      rows.add(_note(tokens, '完成一次每日整理后出现'));
    } else if (result.status == SelfStateReadStatus.unreadable) {
      rows.add(_note(tokens, '状态快照读不出来'));
      rows.add(_note(tokens, '文件在，但内容不是${PartnerCopy.pronoun}能读懂的样子。'));
    } else {
      final SelfStateView view = result.view!;
      rows.add(
        _metricRow(context, label: '关系深度', value: view.relationshipDepth),
      );
      rows.add(_metricRow(context, label: '信任', value: view.trust));
      rows.add(_toneRow(context, view));
    }
    return AppCard(
      key: AutomationKeys.partnerFingerprintState,
      selection: AppCardSelection.paper,
      inset: AppCardInset.none,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const FolioHeading('关系与基调'),
          const SizedBox(height: AppSpacing.sm),
          ...rows,
        ],
      ),
    );
  }

  Widget _metricRow(
    BuildContext context, {
    required String label,
    required double? value,
  }) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String text = value == null ? '暂未算出' : value.toStringAsFixed(2);
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: Text(label, style: FolioTokens.caption(tokens))),
              Text(
                text,
                style: value == null
                    ? FolioTokens.caption(tokens)
                    : FolioTokens.number(tokens.primaryText),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s1_5),
          if (value != null)
            ClipSmoothRect(
              borderRadius: AppRadius.borderFull,
              child: LinearProgressIndicator(
                value: value.clamp(0, 1).toDouble(),
                minHeight: AppSpacing.xs,
                color: tokens.primary,
                backgroundColor: tokens.primaryTint2,
              ),
            ),
        ],
      ),
    );
  }

  Widget _toneRow(BuildContext context, SelfStateView view) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<String> meta = <String>['样本量 ${view.sampleSize} 条'];
    if (view.computedAt != null) {
      meta.add('算于 ${view.computedAt!.toUiDateTime()}');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        FolioLine(
          caption: Text('当前基调', style: FolioTokens.caption(tokens)),
          actions: <Widget>[
            AppInfoPill(
              label: SelfStateRenderer.toneLabel(view.tone),
              tone: AppInfoPillTone.primary,
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.s1_5),
        Text(meta.join(' · '), style: FolioTokens.caption(tokens)),
      ],
    );
  }

  Widget _buildAnchorCard(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<Widget> children = <Widget>[_anchorBadge(tokens)];
    final L0AnchorReadResult? anchor = widget.anchor;
    if (!widget.foundationReady) {
      children.add(const SizedBox(height: AppSpacing.sm));
      children.add(_note(tokens, '正在读人格资产…'));
    } else if (anchor == null || !anchor.ok) {
      final PersonaParseFailure failure =
          anchor?.failure ?? PersonaParseFailure.missing;
      children.add(const SizedBox(height: AppSpacing.sm));
      children.add(_note(tokens, l0AnchorFailureWord(failure)));
    } else {
      final L0AnchorView view = anchor.view!;
      children.add(const SizedBox(height: AppSpacing.xs));
      children.add(
        Text('${view.charCount} 字', style: FolioTokens.caption(tokens)),
      );
      for (int i = 0; i < view.sections.length; i++) {
        if (i > 0) {
          children.add(const FolioRule());
        } else {
          children.add(const SizedBox(height: AppSpacing.sm));
        }
        children.add(_anchorSection(context, i, view.sections[i]));
      }
    }
    return AppCard(
      key: AutomationKeys.partnerFingerprintAnchor,
      selection: AppCardSelection.paper,
      inset: AppCardInset.none,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _anchorSection(
    BuildContext context,
    int index,
    L0AnchorSection section,
  ) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool collapsed = _collapsedAnchorSections.contains(index);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        InkWell(
          customBorder: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(context.shape.radiusSm),
          ),
          onTap: () {
            setState(() {
              if (collapsed) {
                _collapsedAnchorSections.remove(index);
              } else {
                _collapsedAnchorSections.add(index);
              }
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Row(
              children: <Widget>[
                Icon(
                  collapsed ? AppIcons.chevronRight : AppIcons.chevronDown,
                  size: AppIconSize.xs,
                  color: tokens.textSecondary,
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    section.title,
                    style: PartnerTypography.cardTitle(
                      tokens,
                      size: PartnerTypography.bodySmall,
                      color: tokens.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (!collapsed)
          Padding(
            padding: const EdgeInsets.only(
              left: AppSpacing.lg,
              top: AppSpacing.xs,
              bottom: AppSpacing.xs,
            ),
            child: Text(
              section.body,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                height: AppSpacing.textLineHeightRelaxed,
                color: tokens.textSecondary,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMaintenance(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        InkWell(
          key: AutomationKeys.partnerFingerprintMaintenance,
          customBorder: SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(context.shape.radiusSm),
          ),
          onTap: () =>
              setState(() => _maintenanceExpanded = !_maintenanceExpanded),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Row(
              children: <Widget>[
                Icon(
                  _maintenanceExpanded
                      ? AppIcons.chevronDown
                      : AppIcons.chevronRight,
                  size: AppIconSize.xs,
                  color: tokens.textSecondary,
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(child: Text('维护', style: FolioTokens.heading(tokens))),
                AppInfoPill(
                  label: _maintenanceExpanded ? '收起' : '展开',
                  tone: AppInfoPillTone.tertiary,
                  compact: true,
                ),
              ],
            ),
          ),
        ),
        if (_maintenanceExpanded)
          PartnerSettingsSections(
            dataReady:
                widget.layer != null &&
                widget.tableReady &&
                widget.personaKey != null,
            personaKey: widget.personaKey,
            layer: widget.layer,
            readAsset: widget.readAsset,
            clearNote: widget.clearNote,
            onClearMemory: widget.onClearMemory,
            keptUnsnapshottedLoader: widget.loadKeptUnsnapshotted,
            onOpenKeptUnsnapshotted: widget.onOpenKeptUnsnapshotted,
            onOpenPersonaPanel: widget.onOpenPersonaPanel,
          ),
      ],
    );
  }

  Widget _note(PartnerTokenColors tokens, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Text(
        text,
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          height: AppSpacing.textLineHeightCompact,
          color: tokens.textSecondary,
        ),
      ),
    );
  }
}
