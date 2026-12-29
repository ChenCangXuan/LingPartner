import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../remote/partner_link/partner_link_base.dart';
import '../../../remote/partner_link/partner_todo_settings.dart';
import '../../../widgets/common/todo_creation_settings.dart';
import '../../runtime/app_runtime_container.dart';
import '../settings_rows.dart';
import 'paired_computer.dart';
import 'partner_link_page.dart';

/// 仅在本人点开时读取电脑。离线不创建待提交命令，换号后丢弃旧的读写结果。
class TodoCreationRow extends StatefulWidget {
  const TodoCreationRow({super.key});
  @override
  State<TodoCreationRow> createState() => _TodoCreationRowState();
}

class _TodoCreationRowState extends State<TodoCreationRow> {
  final _account = AppRuntimeContainer.instance.remoteAccountRevision;
  bool _busy = false;
  bool _needsPairing = false;
  String? _status;
  @override
  void initState() {
    super.initState();
    _account.addListener(_clear);
  }

  @override
  void dispose() {
    _account.removeListener(_clear);
    super.dispose();
  }

  void _clear() => setState(() {
    _busy = false;
    _needsPairing = false;
    _status = null;
  });
  Future<void> _show() async {
    if (_busy) return;
    final epoch = _account.value;
    bool active() => mounted && _account.value == epoch;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      if (_needsPairing) {
        await openPartnerLinkPage(context);
        if (!active()) return;
        _needsPairing = false;
      }
      final device = await currentComputer();
      if (!active()) return;
      if (device == null) {
        _needsPairing = true;
        _status = '请先配对并允许管理代建待办';
        return;
      }
      final store = PartnerTodoSettings(device);
      final previous = await store.read();
      if (!mounted || !active()) return;
      final input = await TodoCreationSettings.open(
        context,
        mode: previous.mode.name,
        seconds: previous.seconds,
      );
      if (!active() || input == null) return;
      final next = PartnerTodoMode.values.byName(input['mode'] as String);
      final seconds = input['seconds'] as int;
      final current = await currentComputer();
      if (!active()) return;
      if (current == null ||
          !current.credential.isSameCredential(device.credential)) {
        _needsPairing = true;
        _status = '配对已变更，请重新核对';
        return;
      }
      final saved = await store.save(
        previous: previous,
        mode: next,
        seconds: seconds,
      );
      if (!active()) return;
      _status = switch (saved.mode) {
        PartnerTodoMode.manual => '每次确认',
        PartnerTodoMode.quick => '仅快聊 · ${saved.seconds} 秒',
        PartnerTodoMode.all => '所有对话 · ${saved.seconds} 秒',
      };
    } on PartnerLinkRefusal catch (e) {
      if (!active()) return;
      _needsPairing =
          e.code == PartnerLinkCode.scopeNotGranted ||
          e.code == PartnerLinkCode.staleSession;
      _status = _needsPairing ? '请重新配对并允许管理代建待办' : '无法联系电脑，请重新读取';
    } catch (_) {
      if (active()) _status = '电脑尚未确认，请重新读取';
    } finally {
      if (active()) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsCard(
    title: '事项',
    rows: [
      SettingsRow(
        icon: AppIcons.checkSquare,
        title: '伙伴代建待办',
        subtitle: _busy ? '正在核对电脑设置…' : _status ?? '确认方式和等待时间',
        onTap: _busy ? null : () => _show(),
      ),
      if (_needsPairing)
        SettingsRow(
          icon: AppIcons.monitor,
          title: '设备与配对',
          onTap: _busy ? null : () => _show(),
        ),
    ],
  );
}
