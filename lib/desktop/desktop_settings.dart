import 'package:flutter/material.dart';

import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_button.dart';
import '../widgets/diagnostics/diagnostic_page.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_preference_widgets.dart';
import 'desktop_shortcuts.dart';
import 'desktop_shortcut_page.dart';
import 'desktop_panes.dart';
import '../widgets/common/partner_directory.dart';
import '../widgets/common/app_center_dialog.dart';
import 'companion/desktop_attention.dart';

class DesktopSettings extends StatefulWidget {
  const DesktopSettings({
    super.key,
    required this.appearance,
    required this.onPair,
    required this.onExecution,
    required this.onStop,
    this.onStorage,
    this.onDiagnostic,
    this.onSamples,
    this.onModel,
    this.attention,
    this.onTodoSettings,
    this.onPhoneSchedules,
    this.configured = false,
    this.manageProviders = false,
  });

  final Widget appearance;
  final VoidCallback onPair;
  final VoidCallback onExecution;
  final VoidCallback onStop;
  final VoidCallback? onDiagnostic, onModel, onStorage;
  final Future<Map<String, Object?>> Function(String)? onSamples;
  final bool configured, manageProviders;
  final DesktopAttention? attention;
  final VoidCallback? onTodoSettings;
  final VoidCallback? onPhoneSchedules;

  @override
  State<DesktopSettings> createState() => DesktopSettingsState();
}

class DesktopSettingsState extends State<DesktopSettings> {
  int _selection = 0;
  static const _titles = ['全部设置', '模型与供应商', '设备与配合', '待办设置', '后台与通知', '外观与存储'];

  void openDirectory() {
    AppCenterDialog.showBuilder<void>(
      context,
      builder: (dialog) => Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: DesktopDirectoryStyle.width,
          child: _directory(close: () => Navigator.of(dialog).pop()),
        ),
      ),
    );
  }

  Widget _directory({VoidCallback? close}) {
    DirectoryAction entry(int i, IconData icon, String group) =>
        DirectoryAction(
          _titles[i],
          icon,
          () {
            setState(() => _selection = i);
          },
          group: group,
          selected: i == _selection,
        );
    return PartnerDirectory(
      title: '设置',
      onClose: close,
      items: [
        entry(0, AppIcons.navSettings, ''),
        if (widget.onModel != null) entry(1, AppIcons.aiModel, '伙伴'),
        if (widget.onTodoSettings != null)
          entry(3, AppIcons.calendarCheck, '伙伴'),
        entry(2, AppIcons.partnerComputer, '这台电脑'),
        if (widget.attention != null) entry(4, AppIcons.clock, '这台电脑'),
        entry(5, AppIcons.folderOpen, '这台电脑'),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final host = DesktopPaneHost.of(context);
    final current = host?.active == DesktopPaneKind.settings;
    final showDirectory =
        current &&
        DesktopPaneKind.settings.fits(
          context,
          MediaQuery.sizeOf(context).width -
              (host!.wide ? PartnerLayout.rail : 0),
        );
    final page = _body(
      _selection,
      _selection == 0 && !showDirectory ? '设置' : _titles[_selection],
      _selection == 0 || (showDirectory && host.expanded)
          ? null
          : () => setState(() => _selection = 0),
    );
    return !current
        ? page
        : DesktopPanes(
            kind: DesktopPaneKind.settings,
            directory: showDirectory ? _directory() : null,
            child: page,
          );
  }

  Widget _body(int selected, String title, VoidCallback? back) {
    bool show(int i) => selected == 0 || selected == i;
    return DesktopPreferencePage(
      key: ValueKey(selected),
      title: title,
      leading: back == null
          ? null
          : IconButton(
              icon: const Icon(AppIcons.chevronLeft),
              tooltip: '全部设置',
              onPressed: back,
            ),
      children: [
        if (show(1) && widget.onModel != null)
          DesktopPreferenceGroup(
            title: '伙伴',
            children: [
              PartnerActionRow(
                key: const ValueKey('desktop.model.open'),
                title: widget.manageProviders ? '模型供应商' : '对话模型',
                subtitle: widget.manageProviders
                    ? '添加服务、管理密钥和模型清单'
                    : widget.configured
                    ? '查看或更换这台电脑使用的模型'
                    : '连接自己的模型服务',
                icon: AppIcons.partnerHome,
                onTap: widget.onModel,
              ),
            ],
          ),
        if (show(2))
          DesktopPreferenceGroup(
            title: '设备与配合',
            children: [
              if (DesktopKeyScope.of(context) case final DesktopKeys keys)
                PartnerActionRow(
                  key: const ValueKey('desktop.shortcuts.open'),
                  title: '快捷键',
                  subtitle: keys.warning ?? '设置全局快聊、导航和编辑按键',
                  icon: AppIcons.zap,
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => Scaffold(
                        body: SafeArea(child: DesktopShortcutPage(keys: keys)),
                      ),
                    ),
                  ),
                ),
              PartnerActionRow(
                key: const ValueKey<String>('desktop.partnerLink.open'),
                title: '配对手机',
                subtitle: '连接手机或管理已有配对',
                icon: AppIcons.partnerComputer,
                onTap: widget.onPair,
              ),
              PartnerActionRow(
                key: const ValueKey('desktop.diagnosticCenter'),
                icon: AppIcons.diagnostics,
                title: '运行日志',
                subtitle: '对照手机和电脑的操作经过，预览公开报告',
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => const DiagnosticPage(windows: true),
                  ),
                ),
              ),
              if (widget.onPhoneSchedules != null)
                PartnerActionRow(
                  key: const ValueKey('desktop.phoneSchedules.open'),
                  title: '手机安排',
                  subtitle: '编排提醒，查看手机上的执行结果',
                  icon: AppIcons.clock,
                  onTap: widget.onPhoneSchedules,
                ),
              PartnerActionRow(
                key: const ValueKey<String>('desktop.execution.open'),
                title: '执行来源',
                subtitle: '查看本机可用的工具与会话',
                icon: AppIcons.terminal,
                onTap: widget.onExecution,
              ),
            ],
          ),
        if (show(3) && widget.onTodoSettings != null)
          DesktopPreferenceGroup(
            title: '事项',
            children: [
              PartnerActionRow(
                key: const ValueKey('desktop.todo.settings'),
                title: '伙伴代建待办',
                subtitle: '确认方式与等待时间',
                icon: AppIcons.calendarPlus,
                onTap: widget.onTodoSettings,
              ),
            ],
          ),
        if (show(4))
          if (widget.attention case final prefs?)
            DesktopBackgroundPreferences(attention: prefs),
        if (show(5))
          DesktopPreferenceGroup(
            title: '这台电脑',
            children: [
              widget.appearance,
              if (widget.onStorage != null)
                PartnerActionRow(
                  key: const ValueKey('desktop.storage.open'),
                  title: '数据位置',
                  subtitle: '查看或迁移对话、待办、笔记和附件',
                  icon: AppIcons.folderOpen,
                  onTap: widget.onStorage,
                ),
              if (widget.onSamples case final change?)
                PartnerActionRow(
                  key: const ValueKey('desktop.samples'),
                  title: '测试数据',
                  subtitle: '在当前空间注入或清除带标记的样本',
                  icon: AppIcons.layers,
                  onTap: () => AppCenterDialog.showWithTitle<void>(
                    context,
                    title: '测试数据',
                    child: _SampleControls(change),
                  ),
                ),
              if (widget.onDiagnostic != null)
                PartnerActionRow(
                  title: '开发诊断',
                  subtitle: '检查本机协议能否正常工作',
                  icon: AppIcons.diagnostics,
                  onTap: widget.onDiagnostic,
                ),
              PartnerActionRow(
                key: const ValueKey<String>('desktop.background.stop'),
                title: '退出后台',
                subtitle: '停止本机服务，断开手机连接',
                icon: AppIcons.logOut,
                trailing: const SizedBox.shrink(),
                onTap: widget.onStop,
              ),
            ],
          ),
      ],
    );
  }
}

class _SampleControls extends StatefulWidget {
  const _SampleControls(this.change);
  final Future<Map<String, Object?>> Function(String) change;
  @override
  State<_SampleControls> createState() => _SampleControlsState();
}

class _SampleControlsState extends State<_SampleControls> {
  String? _busy, _message;
  Future<void> _run(String action) async {
    if (_busy != null) return;
    setState(() {
      _busy = action;
      _message = null;
    });
    try {
      final stats = await widget.change(action);
      _message =
          "${action == 'inject' ? '已注入' : '已清除'} ${stats['tasks']} 条待办、${stats['records']} 条记录、${stats['assignments']} 条交办样本。";
    } on Object {
      _message = '操作未完成，请确认本机服务可用后重试。';
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: AppSpacing.lg,
    children: [
      const Text('样本会出现在平时使用的列表里，待办和记录也会同步到已配对的手机。再次注入会更新样本，清除时会保留个人内容。'),
      if (_message case final text?) Text(text),
      Wrap(
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.sm,
        children: [
          AppButton(
            label: '注入测试数据',
            loading: _busy == 'inject',
            onPressed: _busy == null ? () => _run('inject') : null,
          ),
          AppButton(
            label: '清除测试数据',
            variant: AppButtonVariant.neutral,
            loading: _busy == 'clear',
            onPressed: _busy == null ? () => _run('clear') : null,
          ),
        ],
      ),
    ],
  );
}
