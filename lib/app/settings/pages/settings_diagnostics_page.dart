/// 日志与更新。所有手机日志操作进入同一个运行日志页，版本及许可留在此处。
library;

import 'dart:async';

import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../core/logging/app_logger.dart';
import '../../../core/diagnostics/diagnostic_outbox.dart';
import '../../../widgets/diagnostics/diagnostic_page.dart';

import 'package:dshpartner/bootstrap/edition_ports.dart';

import '../../../core/providers/app_providers.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../devtest/automation_keys.dart';
import '../../../present/overlay_presence_control.dart';
import '../../../services/app_update_service.dart';
import '../../../services/update/update_state_manager.dart';
import '../../../widgets/common/app_toast.dart';
import '../../log_panel.dart';
import '../../update_panel.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import 'settings_license_dialog.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

class SettingsDiagnosticsPage extends StatelessWidget {
  const SettingsDiagnosticsPage({super.key});

  /// 「当前版本」行与「开源许可」行的定位键，供发布入口测试按名引用。
  static const ValueKey<String> versionText = ValueKey<String>(
    'settings.update.version',
  );
  static const ValueKey<String> licenseEntry = ValueKey<String>(
    'settings.update.licenseEntry',
  );

  /// 诊断报告文本；复制动作与测试断言共用同一份内容。
  Future<String> buildReportText() async {
    String version = '读不到';
    try {
      version = (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      // 平台通道不可用时如实写读不到，不编版本号。
    }
    final OverlayPresenceState overlayState = overlayPresenceController.value;
    final String overlayUntil = overlayState.untilLabel.isEmpty
        ? ''
        : '（${overlayState.untilLabel}）';
    return <String>[
      'DSHPartner 诊断信息',
      '应用版本：$version',
      '日志捕获档位：${AppLogCapturePolicyState.current.name}',
      if (EditionPorts.personal)
        '日志落点：${AppLogger.instance.logDirPath ?? '读不到'}',
      '近期错误数：${AppLogger.instance.recentErrorCount}',
      '悬浮窗三态：${overlayState.mode.wireName}（${overlayState.mode.label}$overlayUntil）'
          ' · 临时露面=${overlayState.allowTempPeekOnMessage}'
          ' · 临时露面激活=${overlayState.tempPeekActive}'
          ' · 原生可见=${overlayState.visible}'
          ' · 拦截气泡=${overlayPresenceController.blocksBubbles}',
    ].join('\n');
  }

  Future<void> _copyReport(BuildContext context) async {
    final String report = await buildReportText();
    try {
      await Clipboard.setData(ClipboardData(text: report));
    } catch (_) {
      if (!context.mounted) return;
      AppToast.show(context, message: '复制失败，请重试', type: ToastType.warning);
      return;
    }
    if (!context.mounted) return;
    AppToast.show(context, message: '诊断信息已复制到剪贴板');
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPageShell(
      title: '日志与更新',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            title: '日志',
            rows: [
              SettingsRow(
                rowKey: const ValueKey('settings.diagnosticCenter'),
                icon: AppIcons.partnerComputer,
                title: '运行日志',
                subtitle: EditionPorts.personal
                    ? '查看与标记、发送到电脑、个人归档和清理'
                    : '查看与标记、发送到电脑、反馈和清理',
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => DiagnosticPage(
                      windows: false,
                      outbox: DiagnosticOutbox.mobile,
                      archive: EditionPorts.owner?.uploadCard(),
                      management: (refresh, clearCopy) => _LogPanelCard(
                        onChanged: refresh,
                        onClearCopy: clearCopy,
                        copy: _copyReport,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const _UpdateSection(),
          const SizedBox(height: AppSpacing.lg),
        ],
      ),
    );
  }
}

/// 内联的存储与清理选项，标记操作由时间线统一提供。
class _LogPanelCard extends StatefulWidget {
  const _LogPanelCard({
    required this.onChanged,
    required this.onClearCopy,
    required this.copy,
  });
  final Future<void> Function() onChanged;
  final Future<void> Function()? onClearCopy;
  final Future<void> Function(BuildContext) copy;

  @override
  State<_LogPanelCard> createState() => _LogPanelCardState();
}

class _LogPanelCardState extends State<_LogPanelCard> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      rows: <Widget>[
        SettingsRow(
          rowKey: AutomationKeys.settingsDiagnosticsLogsToggle,
          icon: AppIcons.diagnostics,
          title: '存储、清理与诊断信息',
          expanded: _open,
          onTap: () => setState(() => _open = !_open),
        ),
        if (_open) ...[
          Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: LogPanel(showMarker: false, onChanged: widget.onChanged),
          ),
          if (widget.onClearCopy != null)
            SettingsRow(
              icon: AppIcons.delete,
              title: '清除待发与诊断副本',
              subtitle: '不影响手机原日志和已发出的文件',
              onTap: widget.onClearCopy,
              showChevron: false,
            ),
        ],
        if (_open)
          SettingsRow(
            rowKey: AutomationKeys.settingsDiagnosticsCopyReport,
            icon: AppIcons.copy,
            showChevron: false,
            title: '复制本机诊断信息',
            subtitle: '用于自查。公开反馈请使用上方的报告',
            onTap: () => widget.copy(context),
          ),
      ],
    );
  }
}

/// 「更新与关于」内容块：诊断页的③段用它，避免别处再开一份版本读取逻辑。
class _UpdateSection extends StatefulWidget {
  const _UpdateSection();

  @override
  State<_UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends State<_UpdateSection> {
  /// LicenseRegistry 是进程级注册表：重复登记会让许可页里出现重复条目。
  static bool _licenseRegistered = false;

  String _version = '';
  String _buildNumber = '';
  bool _autoUpdateEnabled = false;

  @override
  void initState() {
    super.initState();
    _registerAppLicense();
    _readVersion();
    if (EditionPorts.personal) _loadAutoUpdate();
  }

  void _registerAppLicense() {
    if (_licenseRegistered) return;
    _licenseRegistered = true;
    LicenseRegistry.addLicense(() async* {
      const bundledLicenses = <String, String>{
        'DSHPartner': 'DSHPartner-AGPL.txt',
        'DSH Go': 'DSH-Go-LICENSE.txt',
        'DSH Go · 第三方声明': 'DSH-Go-ThirdPartyNotices.txt',
        '灵伙伴 · 品牌与标识': 'Brand.txt',
        'sherpa-onnx': 'SherpaOnnx-Apache-2.0.txt',
        'sherpa-onnx · 依赖声明': 'SherpaOnnx-Dependencies.txt',
        'ONNX Runtime': 'OnnxRuntime-MIT.txt',
        'ONNX Runtime · 第三方声明': 'OnnxRuntime-ThirdPartyNotices.txt',
        'Google Sans (subset)': 'GoogleSans-OFL.txt',
        'Google Sans Code (subset)': 'GoogleSansCode-OFL.txt',
        'Noto Sans SC (subset)': 'NotoSansSC-OFL.txt',
        'Source Serif 4': 'SourceSerif4-OFL.txt',
        'Source Han Serif CN': 'SourceHanSerifCN-OFL.txt',
      };
      for (final license in bundledLicenses.entries) {
        yield LicenseEntryWithLineBreaks(<String>[
          license.key,
        ], await rootBundle.loadString('assets/licenses/${license.value}'));
      }
    });
  }

  Future<void> _readVersion() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() {
        _version = info.version;
        _buildNumber = info.buildNumber;
      });
    } catch (_) {
      // 平台通道缺失（单测 / 桌面）：留空，界面显示「读不到」，不编数字。
    }
  }

  Future<void> _loadAutoUpdate() async {
    try {
      final bool enabled = await AppUpdateService.isAutoUpdateEnabled();
      if (!mounted) return;
      setState(() => _autoUpdateEnabled = enabled);
    } catch (_) {
      // 单测未初始化 SharedPreferences 时保持默认 false。
    }
  }

  Future<void> _toggleAutoUpdate(bool enabled) async {
    await AppUpdateService.setAutoUpdateEnabled(enabled);
    if (!mounted) return;
    setState(() => _autoUpdateEnabled = enabled);
    if (!enabled) return;
    try {
      final ProviderContainer container = ProviderScope.containerOf(
        context,
        listen: false,
      );
      final UpdateStateManager manager = container.read(
        updateStateManagerProvider,
      );
      if (manager.isBusy) return;
      final AppUpdateService service = container.read(appUpdateServiceProvider);
      unawaited(() async {
        final UpdateCheckResponse res = await service.checkForUpdate(
          silent: true,
        );
        if (res.result == UpdateCheckResult.updateAvailable &&
            res.updateInfo != null) {
          await manager.startDownload(
            source: UpdateSource.auto,
            info: res.updateInfo!,
          );
        }
      }());
    } catch (_) {
      // 无 ProviderScope 的独立页面单测跳过即时触发。
    }
  }

  void _openLicensePage() {
    unawaited(showSettingsLicenses(context, version: _version));
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SettingsCard(
          title: '版本',
          rows: <Widget>[
            KeyedSubtree(
              key: SettingsDiagnosticsPage.versionText,
              child: SettingsInfoRow(
                label: '当前版本',
                value: _version.isEmpty ? '读不到' : _version,
                monoValue: _version.isNotEmpty,
              ),
            ),
            if (_buildNumber.isNotEmpty)
              SettingsInfoRow(
                label: '构建号',
                value: _buildNumber,
                monoValue: true,
              ),
            SettingsRow(
              rowKey: SettingsDiagnosticsPage.licenseEntry,
              icon: AppIcons.scale,
              title: '开源许可',
              subtitle: 'AGPL-3.0 与第三方包许可全文',
              onTap: _openLicensePage,
            ),
          ],
        ),
        if (EditionPorts.personal)
          SettingsCard(
            title: '检查更新',
            rows: <Widget>[
              SettingsSwitchRow(
                icon: AppIcons.refresh,
                title: '自动更新',
                subtitle: '启动或回到前台时自动检测并后台下载新版',
                value: _autoUpdateEnabled,
                onChanged: _toggleAutoUpdate,
              ),
              const Padding(
                padding: EdgeInsets.all(AppSpacing.lg),
                child: UpdatePanel(),
              ),
            ],
            footnote: '点一次「检查更新」即可下载、核验并开始安装。授权安装后，回到这里会继续。下载的更新需要你确认安装。',
          )
        else
          const SettingsCard(
            title: '社区版',
            rows: [
              SettingsInfoRow(label: '默认日志位置', value: '仅保存在本机'),
              SettingsInfoRow(label: '获取新版', value: '从原安装渠道获取'),
            ],
          ),
      ],
    );
  }
}
