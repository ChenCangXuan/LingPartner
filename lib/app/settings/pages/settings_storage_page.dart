/// 数据、存储与隐私二级页（设置面 15 项闭集之一，契约 08 §8.8.2）。
///
/// 本页重写自旧的合并占位文件：导出导入仍走真实 BundlePage，
/// 存储空间保留既有的真实系统信息跳转（PermissionChannel），同时新增
/// **只读的真实占用数字**（path_provider 统计，读不到写读不到）。
/// 观察留存 / 脱敏策略是事实陈述行，不造开关；日志捕获档位是本波新增的
/// 可写偏好，load 自 log.capturePolicy，写入后即时显示档位名。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/logging/capture_policy.dart';
import '../../../core/platform/permission_channel.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../data/log_capture_policy_store.dart';
import '../../../data/partner_data_layer.dart';
import '../../../devtest/automation_keys.dart';
import '../../runtime/app_runtime_container.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_toast.dart';
import '../../bundle_page.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

class SettingsStoragePage extends StatefulWidget {
  const SettingsStoragePage({
    super.key,
    this.permissions = const PermissionChannel(),
  });

  /// 跳系统设置用的通道。可注入：单测用它固定「到底发没发出调用」。
  final PermissionChannel permissions;

  static const ValueKey<String> exportEntry = ValueKey<String>(
    'settings.storage.exportEntry',
  );

  static const ValueKey<String> spaceEntry = ValueKey<String>(
    'settings.storage.spaceEntry',
  );

  @override
  State<SettingsStoragePage> createState() => _SettingsStoragePageState();
}

class _SettingsStoragePageState extends State<SettingsStoragePage> {
  AppLogCapturePolicy _policy = AppLogCapturePolicyState.defaultPolicy;
  String _usage = '正在读';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _readPolicy();
    _readUsage();
  }

  Future<void> _readPolicy() async {
    try {
      final AppLogCapturePolicy policy = await LogCapturePolicyStore().read();
      if (!mounted) return;
      setState(() => _policy = policy);
    } catch (_) {
      if (!mounted) return;
      setState(() => _policy = AppLogCapturePolicyState.defaultPolicy);
    }
  }

  Future<void> _selectPolicy() async {
    if (_busy) return;
    final AppLogCapturePolicy? picked =
        await AppBottomSheet.show<AppLogCapturePolicy>(
          context,
          title: '选择日志捕获档位',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final AppLogCapturePolicy item in AppLogCapturePolicy.values)
                SettingsChoiceRow(
                  title: _policyName(item),
                  subtitle: _policyDesc(item),
                  selected: item == _policy,
                  onTap: () => Navigator.of(context).pop(item),
                ),
            ],
          ),
        );
    if (picked == null || picked == _policy || !mounted) return;
    setState(() {
      _busy = true;
      _policyWriteFailed = false;
    });
    try {
      await LogCapturePolicyStore().write(picked);
      AppLogCapturePolicyState.current = picked;
      if (!mounted) return;
      setState(() => _policy = picked);
    } catch (_) {
      if (!mounted) return;
      setState(() => _policyWriteFailed = true);
      AppToast.show(
        context,
        message: '日志档位保存失败，请稍后重试',
        type: ToastType.warning,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _policyWriteFailed = false;

  Future<void> _readUsage() async {
    try {
      final List<Directory> roots = <Directory>[
        await getApplicationDocumentsDirectory(),
        await getTemporaryDirectory(),
      ];
      int total = 0;
      for (final Directory root in roots) {
        total += await _dirSizeAsync(root);
      }
      if (!mounted) return;
      setState(() => _usage = _formatBytes(total));
    } catch (_) {
      if (!mounted) return;
      setState(() => _usage = '暂未获取到');
    }
  }

  Future<int> _dirSizeAsync(Directory dir) async {
    int total = 0;
    if (!await dir.exists()) return 0;
    await for (final FileSystemEntity entity in dir.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {
          // 单个文件不可读不影响总计。
        }
      }
    }
    return total;
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  static String _policyName(AppLogCapturePolicy policy) => switch (policy) {
    AppLogCapturePolicy.full => '完整',
    AppLogCapturePolicy.content => '仅内容预览',
    AppLogCapturePolicy.sensitive => '仅摘要',
  };

  static String _policyDesc(AppLogCapturePolicy policy) => switch (policy) {
    AppLogCapturePolicy.full => '记录完整调试上下文，便于排查复杂问题',
    AppLogCapturePolicy.content => '仅保留简短预览，不记录长正文',
    AppLogCapturePolicy.sensitive => '仅记录状态与摘要，最大程度保护隐私',
  };

  Future<void> _openBundle(BuildContext context) async {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => BundlePage(dataLayer: layer),
      ),
    );
  }

  /// 既有真实通道：跳本应用在系统设置里的信息页（不是 android_intent_plus）。
  Future<void> _openAppInfo(BuildContext context) async {
    final bool opened = await widget.permissions.openAppDetails();
    if (opened || !context.mounted) return;
    AppToast.show(
      context,
      message: '没能打开系统设置，你可以从桌面进设置里清理',
      type: ToastType.warning,
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool ready = AppRuntimeContainer.instance.partnerDataLayer != null;
    return SettingsPageShell(
      title: '数据、存储与隐私',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            title: '导出与导入',
            rows: <Widget>[
              SettingsRow(
                rowKey: SettingsStoragePage.exportEntry,
                icon: AppIcons.upload,
                title: '打开导出与导入',
                subtitle: '任务、记录、资料库与心智打成一个包',
                onTap: ready ? () => _openBundle(context) : null,
              ),
            ],
            footnote: ready ? '导入是两阶段的：先检查给计数，确认后才写数据。' : '数据层未就绪，现在不能导出或导入。',
          ),
          SettingsCard(
            title: '存储空间',
            rows: <Widget>[
              SettingsRow(
                rowKey: SettingsStoragePage.spaceEntry,
                icon: AppIcons.hardDrive,
                title: '看本应用的存储占用',
                subtitle: '记忆写不进去时通常是这里满了',
                onTap: () => _openAppInfo(context),
              ),
              SettingsInfoRow(
                label: '本机存储占用',
                value: _usage,
                monoValue: _usage != '正在读' && _usage != '暂未获取到',
              ),
            ],
            footnote: '只统计本机的应用数据。',
          ),
          SettingsCard(
            title: '观察留存',
            rows: <Widget>[
              const SettingsInfoRow(
                key: AutomationKeys.settingsStorageRetention,
                label: '截图缓存留存',
                value: '30 天',
                monoValue: true,
              ),
            ],
            footnote: '超过保留期限的截图缓存会自动清理。',
          ),
          SettingsCard(
            title: '隐私',
            rows: <Widget>[
              const SettingsInfoRow(label: '脱敏策略', value: '自动脱敏'),
              SettingsRow(
                rowKey: AutomationKeys.settingsStorageCapturePolicy,
                icon: AppIcons.security,
                title: '日志捕获档位',
                subtitle: _policyWriteFailed
                    ? '保存失败，请重试'
                    : _policyDesc(_policy),
                endIcon: AppIcons.chevronDown,
                value: _policyName(_policy),
                onTap: _selectPolicy,
              ),
            ],
            footnote: '导出与上传日志时会自动对敏感信息进行脱敏处理。',
          ),
          const SizedBox(height: AppSpacing.lg),
        ],
      ),
    );
  }
}
