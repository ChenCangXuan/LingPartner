/// 应用更新启动与生命周期挂钩（对齐 SymNex 自动更新与一站式恢复链路）。
///
/// 职责分工：
/// 1. 启动时恢复 `UpdateStateManager` 锁与清理残留 APK；
/// 2. 接管通知栏点击（`update:install:<build>`），冷启或后台点击直接安装已下载 APK；
/// 3. 返回前台时若此前因缺「安装未知应用」权限而暂停，自动复检权限并接续安装；
/// 4. 开启「自动更新」时，启动及切回前台（带节流）静默检测并在后台下载，就绪后提供一键安装 Toast/通知；
/// 5. 关闭「自动更新」时，启动静默检测一次，发现新版弹出 `UpdateDialog`（点一次「立即更新」全自动下载并拉起安装）。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/logging/app_logger.dart';
import '../core/providers/app_providers.dart';
import '../features/more/presentation/update_dialog.dart';
import 'runtime/app_runtime_container.dart';
import 'runtime/host_ask_wiring.dart' show HostAskWiring;
import '../services/app_update_service.dart';
import '../services/notification/notification_service.dart';
import '../services/update/update_state_manager.dart';
import '../widgets/common/app_toast.dart';

class UpdateBootstrap extends ConsumerStatefulWidget {
  const UpdateBootstrap({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<UpdateBootstrap> createState() => _UpdateBootstrapState();
}

class _UpdateBootstrapState extends ConsumerState<UpdateBootstrap>
    with WidgetsBindingObserver {
  static const Duration _resumeCooldown = Duration(seconds: 60);

  bool _started = false;
  bool _postFrameScheduled = false;
  bool _checking = false;
  int? _promptedBuildNumber;
  DateTime _lastCheckAt = DateTime.fromMillisecondsSinceEpoch(0);
  NotificationTapCallback? _previousNotificationHandler;
  NotificationService? _notificationService;
  bool _notificationHooked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _scheduleStartup() {
    if (_postFrameScheduled) return;
    _postFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _hookNotificationTap();
      unawaited(
        HostAskWiring.install(
          notificationService: ref.read(notificationServiceProvider),
        ),
      );
      _bootstrap();
    });
  }

  @override
  void dispose() {
    if (_notificationHooked && _notificationService != null) {
      _notificationService!.onNotificationTap = _previousNotificationHandler;
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _hookNotificationTap() {
    if (_notificationHooked || !mounted) return;
    _notificationHooked = true;
    final NotificationService notif = ref.read(notificationServiceProvider);
    _notificationService = notif;
    _previousNotificationHandler = notif.onNotificationTap;
    notif.onNotificationTap = (NotificationResponse response) {
      final String? payload = response.payload;
      if (payload != null && payload.startsWith('update:install:')) {
        final int? vc = int.tryParse(
          payload.substring('update:install:'.length),
        );
        if (vc != null) {
          unawaited(
            ref
                .read(updateStateManagerProvider)
                .installFromNotification(versionCode: vc),
          );
          return;
        }
      }
      _previousNotificationHandler?.call(response);
    };
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    unawaited(_onResumed());
  }

  Future<void> _onResumed() async {
    final UpdateStateManager manager = ref.read(updateStateManagerProvider);
    try {
      final bool resumedInstall = await manager.resumePendingInstallIfPermitted();
      if (resumedInstall || !mounted) return;
      final bool autoEnabled = await AppUpdateService.isAutoUpdateEnabled();
      if (!autoEnabled || !mounted) return;
      if (DateTime.now().difference(_lastCheckAt) < _resumeCooldown) return;
      await _runCheck(isStartup: false, autoDownload: true);
    } on Exception catch (error) {
      AppLogger.instance.w(
        '更新: 回前台检查异常 ${AppLogger.summarizeError(error)}',
        tag: LogTag.update,
      );
    }
  }

  Future<void> _bootstrap() async {
    if (_started || !mounted || kUpdateManifestUrl.isEmpty) return;
    _started = true;

    final UpdateStateManager manager = ref.read(updateStateManagerProvider);
    try {
      await manager.init();
      final bool autoEnabled = await AppUpdateService.isAutoUpdateEnabled();

      // 启动恢复了「已下载待安装」时，若无新版覆盖则仍把弹窗或提示端出来。
      if (manager.state.stage == UpdateStage.ready &&
          manager.state.apkPath != null) {
        AppLogger.instance.i('更新: 启动恢复待安装，尝试检查版本并弹窗', tag: LogTag.update);
        await _runCheck(isStartup: true, autoDownload: autoEnabled);
        return;
      }

      await _runCheck(isStartup: true, autoDownload: autoEnabled);
    } on Exception catch (error, stack) {
      // 启动检查失败不能影响应用启动：这是可选功能。
      AppLogger.instance.e(
        '更新: 启动检查异常 ${AppLogger.summarizeError(error)}',
        error: error,
        stackTrace: stack,
      );
    }
  }

  Future<void> _runCheck({
    required bool isStartup,
    required bool autoDownload,
  }) async {
    if (_checking || !mounted || kUpdateManifestUrl.isEmpty) return;
    final UpdateStateManager manager = ref.read(updateStateManagerProvider);
    if (manager.isBusy) return;

    _checking = true;
    _lastCheckAt = DateTime.now();
    try {
      final AppUpdateService service = ref.read(appUpdateServiceProvider);
      final UpdateCheckResponse response = await service.checkForUpdate(
        silent: true,
      );
      if (!mounted) return;
      if (response.result != UpdateCheckResult.updateAvailable ||
          response.updateInfo == null) {
        // 只有「确实查到且没有新版」才算无更新；清单拿不到 / 断网 / 解析失败
        // 是「检查没完成」，两者混成一句会把排查带偏。
        final bool confirmedNoUpdate =
            response.result == UpdateCheckResult.upToDate;
        AppLogger.instance.i(
          '更新: ${isStartup ? "启动" : "回前台"}${confirmedNoUpdate ? "检查无更新" : "检查未完成（${response.result.name}）"}',
          tag: LogTag.update,
        );
        return;
      }

      final UpdateInfo info = response.updateInfo!;
      AppLogger.instance.i(
        '更新: 发现新版本 v${info.version}(${info.buildNumber}) auto=$autoDownload',
        tag: LogTag.update,
      );

      if (autoDownload) {
        if (manager.state.stage == UpdateStage.ready &&
            manager.state.targetVersionCode == info.buildNumber) {
          return;
        }
        AppToast.show(
          null,
          message:
              '发现新版本 v${info.version} (${info.buildNumber})，正在后台下载...',
          type: ToastType.info,
        );
        await manager.startDownload(source: UpdateSource.auto, info: info);
        return;
      }

      if (_promptedBuildNumber == info.buildNumber) return;
      final BuildContext? navContext = AppRuntimeContainer.instance.rootNavigatorKey.currentContext;
      if (navContext == null || !navContext.mounted) {
        AppLogger.instance.w('更新: 根 Navigator 未就绪，跳过弹窗', tag: LogTag.update);
        return;
      }
      _promptedBuildNumber = info.buildNumber;
      await UpdateDialog.show(navContext, manager: manager, updateInfo: info);
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    _scheduleStartup();
    return widget.child;
  }
}
