import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/platform/quick_chat_wake_channel.dart';
import '../../../core/theme/app_icons.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../runtime/app_runtime_container.dart';
import '../settings_rows.dart';

/// 设备级开关。系统服务连接、试按通过、用户开启分别展示。
class QuickChatWakeCard extends StatefulWidget {
  const QuickChatWakeCard({super.key});

  @override
  State<QuickChatWakeCard> createState() => _QuickChatWakeCardState();
}

class _QuickChatWakeCardState extends State<QuickChatWakeCard>
    with WidgetsBindingObserver {
  final _mode = AppRuntimeContainer.instance.quickChatMode;
  Timer? _expiry;
  int _round = 0;
  bool _busy = false;
  bool _failed = false;
  Map<String, Object?>? _status;

  @override
  void initState() {
    super.initState();
    if (!QuickChatWakeChannel.supported) return;
    WidgetsBinding.instance.addObserver(this);
    _mode.addListener(_onOverlayChange);
    unawaited(_sync());
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _mode.removeListener(_onOverlayChange);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_sync());
  }

  void _onOverlayChange() {
    if (_mode.value == QuickChatHostMode.none) unawaited(_sync());
  }

  Future<void> _sync([String command = 'read', bool? enabled]) async {
    // 切回应用仍要重读，上一帧的点击不能在重读或写入期间再发一次。
    if (_busy && command != 'read') return;
    // 通过结果可能先于页面重绘到达。重新试按会清除验证，取消也不会恢复。
    if (command == 'startTrial' && _status?['verified'] == true) return;
    final round = ++_round;
    _expiry?.cancel();
    setState(() => _busy = true);
    try {
      final status = await QuickChatWakeChannel.settings(command, enabled);
      if (!mounted || round != _round) return;
      final remaining = status['remainingMs'] as int;
      setState(() {
        _status = status;
        _failed = false;
        _busy = false;
      });
      if (remaining > 0) {
        _expiry = Timer(Duration(milliseconds: remaining + 100), () {
          if (mounted && round == _round) unawaited(_sync());
        });
      }
    } catch (_) {
      if (mounted && round == _round) {
        setState(() {
          _busy = false;
          _failed = true;
        });
      }
    }
  }

  Future<void> _changeLocked(bool allow) async {
    if (allow) {
      final agreed = await AppConfirmDialog.show(
        context,
        title: '允许锁屏时打开伙伴对话？',
        content: '开启后，拿到手机的人也能查看你与当前伙伴的完整聊天记录、附件和回复，并以你的身份发送消息。只在你信任的环境中开启。',
        confirmLabel: '允许锁屏快聊',
      );
      if (agreed != true || !mounted) return;
    }
    await _sync('setLocked', allow);
  }

  String _summary(bool connected, bool verified, bool enabled) {
    if (!connected) {
      if (enabled) return '按键服务未连接，当前无法唤起。已保留开启设置。';
      if (verified) return '已关闭。按键服务连接后，可直接开启。';
      return '需先在系统中开启「快聊按键」，再回来试按。';
    }
    if (!enabled && verified) return '本机试按已通过，可直接开启。';
    return switch (_status?['step']) {
      'ARMED' => '60 秒内熄屏，同时短按两个音量键并松开。解锁后等键盘自动出现，输入一个字再收起，无需发送。',
      'PRESSED' => '收到双键，等待亮屏。',
      'LIT' => '已亮屏，请先解锁。',
      'UNLOCKED' => '已解锁，等待快聊打开。',
      'FOCUSED' => '已聚焦，等待键盘自动出现。',
      'KEYBOARD' => '键盘已出现，输入一个字再收起，无需发送。',
      'NO_KEYS' => '未收到息屏按键。系统可能保留了此快捷方式。',
      'NO_CHORD' => '收到音量键，但没识别到同时短按。',
      'NO_LIGHT' => '收到双键，未确认屏幕点亮。',
      'NO_UNLOCK' => '已亮屏，未完成解锁。',
      'NO_CHAT' => '已解锁，未确认快聊输入框聚焦。',
      'NO_KEYBOARD' => '输入框已聚焦，未确认键盘自动出现。',
      'NO_INPUT' => '键盘已出现，未确认完成输入。',
      'CANCELLED' => enabled ? '上次唤起已取消。' : '试按已取消。',
      _ when enabled =>
        _status?['allowLocked'] == true
            ? '同时短按两个音量键，直接打开当前伙伴对话。'
            : '同时短按两个音量键，解锁后进入快聊。',
      _ => '先试按一次，确认这台手机能唤起键盘并输入。',
    };
  }

  @override
  Widget build(BuildContext context) {
    if (!QuickChatWakeChannel.supported) return const SizedBox.shrink();
    final connected = _status?['connected'] == true;
    final enabled = _status?['enabled'] == true;
    final verified = _status?['verified'] == true;
    final trial = !enabled && ((_status?['remainingMs'] as int?) ?? 0) > 0;
    final unavailable = enabled && !connected;
    final summary = _summary(connected, verified, enabled);
    return SettingsCard(
      title: '快聊',
      rows: [
        if (_failed || _status == null)
          SettingsRow(
            icon: AppIcons.navConversation,
            title: '息屏按音量键唤起',
            subtitle: _failed ? '暂时无法确认状态，点按重试。' : '正在读取本机设置',
            onTap: _busy ? null : () => _sync(),
          )
        else ...[
          if (_status?['assistantAvailable'] == true) ...[
            SettingsRow(
              rowKey: const ValueKey('quickChatWake.assistant'),
              icon: AppIcons.navConversation,
              title: '默认数字助理',
              value: _status?['assistantSelected'] == true ? '已设为灵伙伴' : '去设置',
              subtitle: _status?['assistantSelected'] == true
                  ? '已选中灵伙伴。长按唤起后，可直接输入。'
                  : '点开「默认数字助理应用」，选择灵伙伴并确认。无需开启无障碍。',
              onTap: _busy || trial ? null : () => _sync('openAssistant'),
            ),
            SettingsRow(
              rowKey: const ValueKey('quickChatWake.power'),
              icon: AppIcons.smartphone,
              title: '长按电源键或侧键',
              value: '去设置',
              subtitle: '选择「数字助理」。若只打开设置首页，搜索「长按电源键」或「侧键」。息屏时若只亮屏，再长按一次。',
              onTap: _busy || trial ? null : () => _sync('openPower'),
            ),
          ],
          if (_status?['allowLocked'] is bool)
            SettingsSwitchRow(
              key: const ValueKey('quickChatWake.allowLocked'),
              icon: AppIcons.security,
              title: '锁屏也能快聊',
              subtitle: _status?['allowLocked'] == true
                  ? '锁屏时直接打开完整伙伴对话。人脸解锁后可接着输入。'
                  : '锁屏时先解锁再进入快聊。开启后可直接查看完整记录并发消息。',
              value: _status?['allowLocked'] == true,
              onChanged: _busy || trial ? null : _changeLocked,
            ),
          if (unavailable)
            SettingsRow(
              icon: AppIcons.navConversation,
              title: '息屏按音量键唤起',
              subtitle: summary,
              onTap: null,
            )
          else
            SettingsSwitchRow(
              key: const ValueKey('quickChatWake.switch'),
              icon: AppIcons.navConversation,
              title: '息屏按音量键唤起',
              value: enabled,
              subtitle: summary,
              onChanged: !_busy && (enabled || connected && verified && !trial)
                  ? (value) => _sync('setEnabled', value)
                  : null,
            ),
          if (connected && !enabled && !verified)
            SettingsRow(
              rowKey: const ValueKey('quickChatWake.trial'),
              icon: AppIcons.repeat,
              title: trial ? '取消试按' : '试按一次',
              subtitle: trial ? null : '先熄屏，再同时短按音量加减键。试按通过后仍需手动开启。',
              onTap: _busy
                  ? null
                  : () => _sync(trial ? 'cancelTrial' : 'startTrial'),
            ),
          if (!trial)
            SettingsRow(
              rowKey: const ValueKey('quickChatWake.system'),
              icon: AppIcons.lock,
              title: unavailable ? '去系统设置恢复授权' : '系统无障碍设置',
              subtitle: connected
                  ? '可在这里关闭「快聊按键」服务。'
                  : '在「已安装的应用」或「下载的服务」中开启「快聊按键」。服务不读屏、不代点。',
              onTap: _busy ? null : () => _sync('openSettings'),
            ),
          if (unavailable)
            SettingsRow(
              rowKey: const ValueKey('quickChatWake.disable'),
              icon: AppIcons.stop,
              title: '关闭息屏唤起',
              subtitle: '恢复授权后也不会通过音量键唤起快聊。',
              showChevron: false,
              onTap: _busy ? null : () => _sync('setEnabled', false),
            ),
        ],
      ],
      footnote: '双音量键可选。系统的长按三秒属于无障碍快捷方式，快聊只需同时短按并松开。',
    );
  }
}
