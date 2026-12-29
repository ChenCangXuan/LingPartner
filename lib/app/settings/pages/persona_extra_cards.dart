/// 「形象与人格」页里的陪伴状态卡（契约 R4 / R7 / R9）。
///
/// ## 为什么单独成文件
///
/// 这张卡有自己的一套状态：当前待法、按时归位、临时露面，还要订阅全局
/// 陪伴控制器。留在人格页里，页面就得为它多带一个订阅、一个字段和一套
/// 弹窗选项，页面本身已经接近行数上限。抽出来之后，卡自己订阅自己刷新，
/// 人格页只留一行挂载。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/partner/partner_copy.dart';
import '../../../devtest/automation_keys.dart';
import '../../../present/overlay_presence_control.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 悬浮窗陪伴状态卡。
class PersonaOverlayPresenceCard extends StatefulWidget {
  const PersonaOverlayPresenceCard({super.key});

  @override
  State<PersonaOverlayPresenceCard> createState() =>
      _PersonaOverlayPresenceCardState();
}

class _PersonaOverlayPresenceCardState
    extends State<PersonaOverlayPresenceCard> {
  /// 与全局控制器同一份，订阅后随原生快照刷新。
  OverlayPresenceState _presence = overlayPresenceController.value;

  @override
  void initState() {
    super.initState();
    // 谁用谁启动：这张卡是陪伴状态的入口，由它拉第一次快照（幂等）。
    overlayPresenceController.listenable.addListener(_onPresenceChanged);
    unawaited(ensureOverlayPresenceListening());
  }

  @override
  void dispose() {
    overlayPresenceController.listenable.removeListener(_onPresenceChanged);
    super.dispose();
  }

  void _onPresenceChanged() {
    if (!mounted) return;
    setState(() => _presence = overlayPresenceController.value);
  }

  Future<void> _pickPresence() async {
    final List<_OverlayPresenceChoice> choices = _presenceChoices();
    final _OverlayPresenceChoice? picked =
        await AppCenterDialog.showWithTitle<_OverlayPresenceChoice>(
          context,
          title: '悬浮窗陪伴状态',
          subtitle: '选一种${PartnerCopy.pronoun}在这台手机上的待法，随时可以改回来',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final _OverlayPresenceChoice choice in choices)
                SettingsChoiceRow(
                  title: choice.title,
                  subtitle: choice.subtitle,
                  selected: !choice.isRecall && choice.mode == _presence.mode,
                  onTap: () => Navigator.of(context).pop(choice),
                ),
            ],
          ),
        );
    if (picked == null) return;
    if (picked.isRecall) {
      await _recallPresence();
      return;
    }
    await overlayPresenceController.setPresence(
      picked.mode!,
      durationMinutes: picked.durationMinutes,
    );
  }

  Future<void> _recallPresence() async {
    await overlayPresenceController.recall();
  }

  Future<void> _setTempPeek(bool enabled) async {
    await overlayPresenceController.setTempPeekOnMessage(enabled);
  }

  /// 召回行文案按状态分流（R4）：安静待着是「恢复冒泡」，收起是「叫出来」。
  String get _recallTitle {
    switch (_presence.mode) {
      case OverlayPresenceMode.quiet:
        return '恢复冒泡';
      case OverlayPresenceMode.hiddenTimed:
      case OverlayPresenceMode.hiddenManual:
        return '叫出来';
      case OverlayPresenceMode.companion:
        // 陪在屏边时这一行不绘制（R4），保留字面仅供穷尽分支。
        return '恢复冒泡';
    }
  }

  @override
  Widget build(BuildContext context) {
    final OverlayPresenceState presence = _presence;
    final bool canRecall = presence.mode != OverlayPresenceMode.companion;
    final String until = presence.untilLabel;
    final String presenceValue = until.isEmpty
        ? presence.mode.label
        : '${presence.mode.label} $until';
    return SettingsCard(
      key: const ValueKey<String>('partnerSettingsOverlayPresence'),
      title: '悬浮窗陪伴状态',
      footnote: '收起期间${PartnerCopy.pronoun}仍会在通知里回你，只是不弹气泡。',
      rows: <Widget>[
        SettingsRow(
          icon: AppIcons.circleDot,
          title: '现在怎么待着',
          subtitle: presence.mode.description,
          value: presenceValue,
          rowKey: AutomationKeys.settingsPersonaOverlayPresence,
          onTap: _pickPresence,
        ),
        SettingsSwitchRow(
          key: AutomationKeys.settingsPersonaOverlayTempPeek,
          icon: AppIcons.bellRing,
          title: '有消息时临时露面',
          subtitle: '悬浮窗收起期间，来消息短暂露出，处理完自动退回',
          value: presence.allowTempPeekOnMessage,
          onChanged: _setTempPeek,
        ),
        // R4：陪在屏边时本来就在场，不显示召回行。
        if (canRecall)
          SettingsRow(
            icon: AppIcons.observation,
            title: _recallTitle,
            subtitle: '让${PartnerCopy.pronoun}回到屏边',
            rowKey: AutomationKeys.settingsPersonaOverlayRecall,
            onTap: _recallPresence,
          ),
      ],
    );
  }

  /// 弹窗里可选的全部待法（R9：四态全给，三档时长 + 明早 8 点）。
  List<_OverlayPresenceChoice> _presenceChoices() {
    final int morning = _minutesUntilMorning();
    return <_OverlayPresenceChoice>[
      const _OverlayPresenceChoice.recall(
        title: '立即叫回屏边',
        subtitle: '马上回到屏边，恢复弹气泡',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.companion,
        title: '陪在屏边',
        subtitle: '一直留在屏边，可以弹气泡',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.quiet,
        durationMinutes: 30,
        title: '安静待着 30 分钟',
        subtitle: '人在屏边，暂不弹气泡',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.quiet,
        durationMinutes: 60,
        title: '安静待着 1 小时',
        subtitle: '人在屏边，暂不弹气泡',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.quiet,
        durationMinutes: 120,
        title: '安静待着 2 小时',
        subtitle: '人在屏边，暂不弹气泡',
      ),
      _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.quiet,
        durationMinutes: morning,
        title: '安静待着到明早 8 点',
        subtitle: '到点自己恢复冒泡',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.hiddenTimed,
        durationMinutes: 30,
        title: '先躲起来 30 分钟',
        subtitle: '收起悬浮窗，到点自己回来',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.hiddenTimed,
        durationMinutes: 60,
        title: '先躲起来 1 小时',
        subtitle: '收起悬浮窗，到点自己回来',
      ),
      const _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.hiddenTimed,
        durationMinutes: 120,
        title: '先躲起来 2 小时',
        subtitle: '收起悬浮窗，到点自己回来',
      ),
      _OverlayPresenceChoice.set(
        mode: OverlayPresenceMode.hiddenManual,
        title: '关闭悬浮窗',
        subtitle: '一直收起，直到你叫${PartnerCopy.pronoun}出来',
      ),
    ];
  }
}

/// 「明早 8 点」折算成分钟：取下一个 8:00，最多不到一整天。
///
/// 早上 8 点前点选就是今早 8 点（不跨过一整天去睡 25 小时），
/// 其余时刻是明早 8 点。宁可早归位，也不让人以为「怎么一直不回来」。
int _minutesUntilMorning() {
  final DateTime now = DateTime.now();
  DateTime target = DateTime(now.year, now.month, now.day, 8);
  if (!target.isAfter(now)) {
    target = target.add(const Duration(days: 1));
  }
  final int minutes = target.difference(now).inMinutes;
  return minutes < 1 ? 1 : minutes;
}

/// 陪伴弹窗里的一个选项：要么是「立即叫回屏边」，要么是某个状态 + 时长。
class _OverlayPresenceChoice {
  const _OverlayPresenceChoice.set({
    required OverlayPresenceMode this.mode,
    this.durationMinutes,
    required this.title,
    this.subtitle,
  }) : isRecall = false;

  const _OverlayPresenceChoice.recall({required this.title, this.subtitle})
    : isRecall = true,
      mode = null,
      durationMinutes = null;

  /// true = 这一项是召回动作，没有状态与时长。
  final bool isRecall;

  /// 目标状态；[isRecall] 为真时为 null。
  final OverlayPresenceMode? mode;

  /// 按时归位的分钟数；null = 不按时间归位（陪在屏边 / 关闭悬浮窗）。
  final int? durationMinutes;

  final String title;
  final String? subtitle;
}
