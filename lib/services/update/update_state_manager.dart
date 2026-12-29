import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_update_service.dart';
import '../../core/logging/app_logger.dart';
import '../notification/notification_service.dart';
import '../../core/providers/app_providers.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/brand_copy.dart';

enum UpdateSource { manual, auto }

enum UpdateStage { idle, checking, downloading, ready, installing }

class UpdateState {
  final UpdateStage stage;
  final UpdateSource? source;
  final int? targetVersionCode;
  final UpdateInfo? info;
  final double progress;
  final String? apkPath;
  final String? error;

  const UpdateState({
    this.stage = UpdateStage.idle,
    this.source,
    this.targetVersionCode,
    this.info,
    this.progress = 0,
    this.apkPath,
    this.error,
  });

  factory UpdateState.idle() => const UpdateState();

  UpdateState copyWith({
    UpdateStage? stage,
    UpdateSource? source,
    int? targetVersionCode,
    UpdateInfo? info,
    double? progress,
    String? apkPath,
    String? error,
    bool clearError = false,
    bool clearSource = false,
    bool clearTarget = false,
  }) {
    return UpdateState(
      stage: stage ?? this.stage,
      source: clearSource ? null : (source ?? this.source),
      targetVersionCode: clearTarget ? null : (targetVersionCode ?? this.targetVersionCode),
      info: info ?? this.info,
      progress: progress ?? this.progress,
      apkPath: apkPath ?? this.apkPath,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class UpdateStateManager with WidgetsBindingObserver {
  static const _kLockVersion = 'update_lock_target_version';
  static const _kLockStartedAt = 'update_lock_started_at';
  static const _kLockApkPath = 'update_lock_apk_path';
  static const _staleThresholdMs = 5 * 60 * 1000;

  final Ref _ref;
  UpdateState _state = UpdateState.idle();
  Completer<String?>? _activeTask;
  CancelToken? _cancelToken;
  AppLifecycleState? _lastLifecycle;
  bool _initialized = false;
  bool _pendingPermissionInstall = false;
  UpdateInfo? _pendingPermissionInfo;
  String? _pendingPermissionApkPath;

  // ignore: prefer_initializing_formals
  UpdateStateManager({required Ref ref}) : _ref = ref;

  UpdateState get state => _state;
  ValueListenable<UpdateState> get stateNotifier => _stateNotifier;
  bool get isBusy =>
      _state.stage == UpdateStage.downloading ||
      _state.stage == UpdateStage.installing;
  bool get pendingPermissionInstall => _pendingPermissionInstall;

  AppUpdateService get appUpdateService => _ref.read(appUpdateServiceProvider);

  final ValueNotifier<UpdateState> _stateNotifier =
      ValueNotifier<UpdateState>(UpdateState.idle());

  void _emit(UpdateState next) {
    _state = next;
    _stateNotifier.value = next;
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    WidgetsBinding.instance.addObserver(this);
    _lastLifecycle = WidgetsBinding.instance.lifecycleState;

    final prefs = await SharedPreferences.getInstance();
    final lockVersion = prefs.getInt(_kLockVersion);
    final lockStarted = prefs.getInt(_kLockStartedAt) ?? 0;
    final lockPath = prefs.getString(_kLockApkPath);
    final now = DateTime.now().millisecondsSinceEpoch;

    if (lockVersion != null && (now - lockStarted) < _staleThresholdMs) {
      AppLogger.instance.i(
        '[UpdateMgr] 启动恢复: lock v$lockVersion startedAt=$lockStarted',
        tag: LogTag.update,
      );
      if (lockPath != null && File(lockPath).existsSync()) {
        AppLogger.instance.i(
          '[UpdateMgr] 启动恢复: 残留 APK 存在 path=$lockPath，等待用户操作',
          tag: LogTag.update,
        );
      }
      await _cleanupResidualApks();
      return;
    }

    await _clearLock();
    await _cleanupResidualApks();
    AppLogger.instance.i('[UpdateMgr] 启动检测: 无活跃锁', tag: LogTag.update);
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stateNotifier.dispose();
  }

  Future<void> _clearLock() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kLockVersion);
    await prefs.remove(_kLockStartedAt);
    await prefs.remove(_kLockApkPath);
  }

  Future<void> _cleanupResidualApks() async {
    try {
      final dir = await getTemporaryDirectory();
      if (!dir.existsSync()) return;
      final prefs = await SharedPreferences.getInstance();
      final keepPath = prefs.getString(_kLockApkPath);
      await for (final entity in dir.list()) {
        if (entity is File &&
            (entity.path.contains('dshpartner_') ||
                entity.path.contains('app_update_')) &&
            entity.path.endsWith('.apk')) {
          if (keepPath != null && entity.path == keepPath) continue;
          try {
            await entity.delete();
            AppLogger.instance.i(
              '[UpdateMgr] 清理残留: ${entity.path}',
              tag: LogTag.update,
            );
          } catch (_) {}
        }
      }
    } catch (e) {
      AppLogger.instance.w(
        '[UpdateMgr] 清理残留失败: $e',
        tag: LogTag.update,
      );
    }
  }

  Future<String?> startDownload({
    required UpdateSource source,
    required UpdateInfo info,
  }) async {
    // 短路：同版本已下载完成且APK仍在，直接返回缓存路径，不再走完整下载/校验/重提示流程。
    // 修复账单导入场景下的偶发退回：auto-update 在 FilePicker 期间完成下载，用户返回前台
    // 时 didChangeAppLifecycleState(resumed) 不会重发回调，但 lifecycle 触发的次轮 startDownload
    // 会重新调用 _onDownloadReady 弹"立即安装"Toast，干扰用户选完文件后的操作，误触即触发
    // 安装导致 MY_PACKAGE_REPLACED 重启软件。手动检查更新走同一入口，APK 已就绪时直接可点"安装"。
    if (_state.stage == UpdateStage.ready &&
        _state.targetVersionCode == info.buildNumber &&
        _state.apkPath != null &&
        File(_state.apkPath!).existsSync()) {
      AppLogger.instance.i(
        '[UpdateMgr] v${info.buildNumber} 已下载完成，跳过重复下载/重提示 '
        '(source=${source.name})',
        tag: LogTag.update,
      );
      return _state.apkPath;
    }

    if (_state.targetVersionCode == info.buildNumber &&
        _activeTask != null &&
        _state.stage == UpdateStage.downloading) {
      AppLogger.instance.i(
        '[UpdateMgr] ${source.name} 已在处理 v${info.buildNumber}，合并请求',
        tag: LogTag.update,
      );
      return _activeTask!.future;
    }

    if (source == UpdateSource.manual &&
        _state.source == UpdateSource.auto &&
        _activeTask != null) {
      AppLogger.instance.w(
        '[UpdateMgr] manual 抢占 auto 任务',
        tag: LogTag.update,
      );
      await _cancelActive();
    }

    if (source == UpdateSource.auto && _state.source == UpdateSource.manual) {
      AppLogger.instance.w(
        '[UpdateMgr] auto 跳过 (manual 正在处理 v${_state.targetVersionCode})',
        tag: LogTag.update,
      );
      return null;
    }

    if (_state.stage == UpdateStage.downloading &&
        _state.targetVersionCode != null &&
        info.buildNumber > _state.targetVersionCode!) {
      if (info.buildNumber == _state.targetVersionCode! + 1) {
        AppLogger.instance.i(
          '[UpdateMgr] hotfix v${info.buildNumber} 切到 v${_state.targetVersionCode}',
          tag: LogTag.update,
        );
        await _cancelActive();
      } else {
        AppLogger.instance.i(
          '[UpdateMgr] v${_state.targetVersionCode} 进行中，v${info.buildNumber} 排队',
          tag: LogTag.update,
        );
        return null;
      }
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kLockVersion, info.buildNumber);
    await prefs.setInt(_kLockStartedAt, DateTime.now().millisecondsSinceEpoch);

    _activeTask = Completer<String?>();
    _cancelToken = CancelToken();
    _emit(_state.copyWith(
      stage: UpdateStage.downloading,
      source: source,
      targetVersionCode: info.buildNumber,
      info: info,
      progress: 0,
      clearError: true,
    ));

    try {
      final service = _ref.read(appUpdateServiceProvider);
      final path = await service.downloadApk(
        info,
        onProgress: (received, total) {
          if (total <= 0) return;
          final p = received / total;
          _emit(_state.copyWith(progress: p));
          if (_state.source == UpdateSource.auto ||
              _lastLifecycle != AppLifecycleState.resumed) {
            unawaited(
              _ref
                  .read(notificationServiceProvider)
                  .showUpdateProgress(
                    id: 900003,
                    version: info.version,
                    progress: p,
                  )
                  .catchError((Object e) {
                    AppLogger.instance.w(
                      '[UpdateMgr] 进度通知失败: ${AppLogger.summarizeError(e)}',
                      tag: LogTag.update,
                    );
                  }),
            );
          }
        },
        cancelToken: _cancelToken,
      );
      if (path == null) {
        _emit(_state.copyWith(
          stage: UpdateStage.idle,
          clearSource: true,
          clearTarget: true,
          error: '下载失败',
        ));
        _activeTask!.complete(null);
        return null;
      }
      final valid = await service.verifySha256(path, info.sha256);
      if (!valid) {
        try {
          File(path).deleteSync();
        } catch (_) {}
        _emit(_state.copyWith(
          stage: UpdateStage.idle,
          clearSource: true,
          clearTarget: true,
          error: '完整性检查失败',
        ));
        _activeTask!.complete(null);
        return null;
      }
      _emit(_state.copyWith(
        stage: UpdateStage.ready,
        apkPath: path,
        progress: 1.0,
      ));
      await prefs.setString(_kLockApkPath, path);
      _onDownloadReady(info, path, source: source);
      _activeTask!.complete(path);
      return path;
    } catch (e) {
      AppLogger.instance.e(
        '[UpdateMgr] startDownload exception: $e',
        tag: LogTag.update,
      );
      _emit(_state.copyWith(
        stage: UpdateStage.idle,
        clearSource: true,
        clearTarget: true,
        error: e.toString(),
      ));
      if (_activeTask != null && !_activeTask!.isCompleted) {
        _activeTask!.complete(null);
      }
      return null;
    } finally {
      if (_state.stage != UpdateStage.ready) {
        await _clearLock();
      } else {
        final prefs2 = await SharedPreferences.getInstance();
        await prefs2.remove(_kLockStartedAt);
      }
    }
  }

  void _onDownloadReady(
    UpdateInfo info,
    String path, {
    required UpdateSource source,
  }) {
    if (_lastLifecycle != AppLifecycleState.resumed) {
      unawaited(
        _ref
            .read(notificationServiceProvider)
            .showUpdateReady(
              id: 900001,
              version: info.version,
              buildNumber: info.buildNumber,
            )
            .catchError((Object e) {
              AppLogger.instance.w(
                '[UpdateMgr] 就绪通知失败: ${AppLogger.summarizeError(e)}',
                tag: LogTag.update,
              );
            }),
      );
      return;
    }
    if (source == UpdateSource.auto) {
      AppToast.show(
        null,
        message:
            '${BrandCopy.productName} v${info.version} (${info.buildNumber}) 已下载完成',
        type: ToastType.success,
        persistent: true,
        actionLabel: '立即安装',
        onAction: () => startInstall(info: info, apkPath: path),
      );
    }
  }

  /// 一键完成下载、校验并自动发起安装（若缺少安装权限则引导授权）。
  Future<bool> downloadAndInstall({
    required UpdateInfo info,
    UpdateSource source = UpdateSource.manual,
  }) async {
    final String? path = await startDownload(source: source, info: info);
    if (path == null) return false;
    return startInstall(info: info, apkPath: path);
  }

  Future<bool> startInstall({
    required UpdateInfo info,
    required String apkPath,
  }) async {
    if (_state.stage == UpdateStage.installing) return false;
    if (_state.apkPath != apkPath) {
      final valid = await _ref
          .read(appUpdateServiceProvider)
          .verifySha256(apkPath, info.sha256);
      if (!valid) {
        AppLogger.instance.w(
          '[UpdateMgr] startInstall: SHA256 校验失败',
          tag: LogTag.update,
        );
        return false;
      }
    }

    _emit(_state.copyWith(
      stage: UpdateStage.installing,
      apkPath: apkPath,
      clearError: true,
    ));
    try {
      final service = _ref.read(appUpdateServiceProvider);
      final canInstall = await service.canRequestInstall();
      if (!canInstall) {
        _pendingPermissionInstall = true;
        _pendingPermissionInfo = info;
        _pendingPermissionApkPath = apkPath;
        await service.requestInstallPermission();
        _emit(_state.copyWith(
          stage: UpdateStage.ready,
          error: '需要安装权限',
        ));
        return false;
      }
      _pendingPermissionInstall = false;
      _pendingPermissionInfo = null;
      _pendingPermissionApkPath = null;
      final ok = await service.installApk(apkPath);
      if (ok) {
        AppLogger.instance.i(
          '[UpdateMgr] 安装成功 v${info.version}',
          tag: LogTag.update,
        );
        await _clearLock();
        unawaited(_cleanupOldApks(apkPath).catchError((e) {
          AppLogger.instance.w(
            '[UpdateMgr] install 后清理异常（可忽略）: $e',
            tag: LogTag.update,
          );
        }));
        _emit(UpdateState.idle());
      } else {
        // 调起系统安装器失败/被取消时必须退回 ready，否则 installing 状态死锁后续点击。
        _emit(_state.copyWith(stage: UpdateStage.ready));
      }
      return ok;
    } catch (e) {
      AppLogger.instance.e(
        '[UpdateMgr] startInstall exception: $e',
        tag: LogTag.update,
      );
      _emit(_state.copyWith(
        stage: UpdateStage.ready,
        error: e.toString(),
      ));
      return false;
    }
  }

  /// 从系统「允许安装未知应用」设置页返回前台后，若已授权则自动继续安装。
  Future<bool> resumePendingInstallIfPermitted() async {
    if (!_pendingPermissionInstall || _state.stage == UpdateStage.installing) {
      return false;
    }
    final UpdateInfo? info = _pendingPermissionInfo;
    final String? path = _pendingPermissionApkPath;
    if (info == null || path == null || !File(path).existsSync()) {
      _pendingPermissionInstall = false;
      _pendingPermissionInfo = null;
      _pendingPermissionApkPath = null;
      return false;
    }
    final AppUpdateService service = _ref.read(appUpdateServiceProvider);
    for (int i = 0; i < 6; i++) {
      if (await service.canRequestInstall()) {
        _pendingPermissionInstall = false;
        _pendingPermissionInfo = null;
        _pendingPermissionApkPath = null;
        return startInstall(info: info, apkPath: path);
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    return false;
  }

  Future<void> _cleanupOldApks(String keepPath) async {
    try {
      final dir = await getTemporaryDirectory();
      if (!dir.existsSync()) return;
      await for (final entity in dir.list()) {
        if (entity is File &&
            (entity.path.contains('dshpartner_') ||
                entity.path.contains('app_update_')) &&
            entity.path.endsWith('.apk') &&
            entity.path != keepPath) {
          try {
            await entity.delete();
            AppLogger.instance.i(
              '[UpdateMgr] 清理旧APK: ${entity.path}',
              tag: LogTag.update,
            );
          } catch (_) {}
        }
      }
    } catch (e) {
      AppLogger.instance.w(
        '[UpdateMgr] 清理旧APK失败: $e',
        tag: LogTag.update,
      );
    }
  }

  Future<bool> installFromNotification({required int versionCode}) async {
    if (_state.stage == UpdateStage.ready &&
        _state.targetVersionCode == versionCode &&
        _state.apkPath != null &&
        _state.info != null) {
      return startInstall(info: _state.info!, apkPath: _state.apkPath!);
    }
    final prefs = await SharedPreferences.getInstance();
    final path = prefs.getString(_kLockApkPath);
    if (path != null && File(path).existsSync()) {
      final UpdateInfo fallbackInfo = UpdateInfo(
        version: '$versionCode',
        buildNumber: versionCode,
        downloadUrl: '',
        sha256: '',
        changelog: '',
      );
      return startInstall(info: fallbackInfo, apkPath: path);
    }
    AppLogger.instance.w(
      '[UpdateMgr] 通知安装: 无法定位 v$versionCode 对应 APK',
      tag: LogTag.update,
    );
    return false;
  }

  Future<void> cancelDownload() async {
    if (_state.stage != UpdateStage.downloading) return;
    await _cancelActive();
    _emit(_state.copyWith(
      stage: UpdateStage.idle,
      clearSource: true,
      clearTarget: true,
      clearError: true,
    ));
    await _clearLock();
    AppLogger.instance.i('[UpdateMgr] 用户取消下载', tag: LogTag.update);
  }

  Future<void> _cancelActive() async {
    if (_cancelToken != null && !_cancelToken!.isCancelled) {
      _cancelToken!.cancel('manager_cancel');
    }
    _cancelToken = null;
    if (_activeTask != null && !_activeTask!.isCompleted) {
      _activeTask!.complete(null);
    }
    _activeTask = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lastLifecycle = state;
  }
}
