import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/route_probe.dart';
import '../core/logging/app_logger.dart';
import '../core/providers/app_providers.dart';
import '../core/theme/app_spacing.dart';
import '../devtest/automation_keys.dart';
import '../services/app_update_service.dart';
import '../services/update/update_state_manager.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../core/extensions/context_extension.dart';
import '../widgets/common/app_button.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 设置页「检查更新」卡与开发自检台「分发与自动更新」区块共用的面板。
///
/// ## 一键全自动更新链路
///
/// 用户只需点一次「检查更新」即可自动完成「检查 -> 下载并校验 -> 权限检查 -> 拉起安装」：
/// 1. 接入全局 [UpdateStateManager]（无 [ProviderScope] 的独立单测退回本地 [AppUpdateService]）；
/// 2. 发现新版后立即自动下载并校验 SHA-256，不再要求用户二次点击「下载并校验」；
/// 3. 校验通过后自动检查安装权限并拉起系统安装器，不再要求用户第三次点击「安装」；
/// 4. 若缺失「安装未知应用」权限，打开系统设置页并在返回前台后自动继续安装。
class UpdatePanel extends StatefulWidget {
  const UpdatePanel({super.key});

  @override
  State<UpdatePanel> createState() => _UpdatePanelState();
}

class _UpdatePanelState extends State<UpdatePanel> with WidgetsBindingObserver {
  AppUpdateService? _fallbackService;
  UpdateStateManager? _manager;
  VoidCallback? _managerListener;

  String _status = '尚未检查';
  String? _apkPath;
  bool _checking = false;
  bool _localDownloading = false;
  bool _localInstalling = false;
  bool _pendingPermissionInstall = false;
  double _localProgress = 0;
  bool _changelogExpanded = false;

  /// 最近一次拿到的新版说明；没有时是空串（整块不出现，不渲染空折叠头）。
  ///
  /// 不直接读 _manager.state.info：安装成功或退到 idle 时管理器会重置状态丢掉 info，
  /// 直接读会让「更新内容」在装完后凭空消失。
  String _changelogText = '';

  String get _changelog => _changelogText;

  AppUpdateService get _service =>
      _manager?.appUpdateService ?? (_fallbackService ??= AppUpdateService());

  bool get _isDownloading =>
      _localDownloading || _manager?.state.stage == UpdateStage.downloading;

  bool get _isInstalling =>
      _localInstalling || _manager?.state.stage == UpdateStage.installing;

  bool get _isReady =>
      (_manager?.state.stage == UpdateStage.ready &&
          _manager?.state.apkPath != null) ||
      _apkPath != null;

  bool get _busy => _checking || _isDownloading || _isInstalling;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _attachManagerIfAvailable();
  }

  void _attachManagerIfAvailable() {
    UpdateStateManager? resolved;
    try {
      resolved = ProviderScope.containerOf(
        context,
        listen: false,
      ).read(updateStateManagerProvider);
    } catch (_) {
      resolved = null;
    }
    if (identical(resolved, _manager)) return;
    _detachManager();
    _manager = resolved;
    if (resolved != null) {
      _managerListener = () {
        if (!mounted) return;
        _syncFromManager(resolved!);
      };
      resolved.stateNotifier.addListener(_managerListener!);
      _syncFromManager(resolved);
    }
  }

  void _detachManager() {
    if (_manager != null && _managerListener != null) {
      _manager!.stateNotifier.removeListener(_managerListener!);
    }
    _managerListener = null;
  }

  void _syncFromManager(UpdateStateManager manager) {
    final UpdateState s = manager.state;
    final String nextChangelog = s.info?.changelog.trim() ?? '';
    setState(() {
      if (nextChangelog.isNotEmpty) {
        _changelogText = nextChangelog;
      }
      if (s.apkPath != null) {
        _apkPath = s.apkPath;
      }
      switch (s.stage) {
        case UpdateStage.idle:
          if (s.error != null && s.error!.isNotEmpty) {
            _status = s.error!;
          }
          break;
        case UpdateStage.checking:
          _status = '正在检查更新...';
          break;
        case UpdateStage.downloading:
          final UpdateInfo? info = s.info;
          final String ver = info != null
              ? ' v${info.version} (${info.buildNumber})'
              : '';
          _status = s.progress > 0
              ? '正在下载$ver ${(s.progress * 100).floor()}%'
              : '正在下载$ver...';
          break;
        case UpdateStage.ready:
          if (s.error != null && s.error!.contains('安装权限')) {
            _status = '需要「安装未知应用」权限，开启后返回将自动安装';
          } else {
            _status = '已准备就绪，可直接安装';
          }
          break;
        case UpdateStage.installing:
          _status = '正在拉起系统安装器...';
          break;
      }
    });
  }

  @override
  void dispose() {
    _detachManager();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_manager != null && _manager!.pendingPermissionInstall) {
      // 由 UpdateBootstrap / UpdateStateManager 统一重试安装；此处同步刷新文案即可。
      return;
    }
    if (_pendingPermissionInstall && _apkPath != null) {
      unawaited(_resumeFallbackInstall());
    }
  }

  Future<void> _resumeFallbackInstall() async {
    final String? path = _apkPath;
    if (path == null) return;
    for (int i = 0; i < 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted) return;
      if (await _service.canRequestInstall()) {
        _pendingPermissionInstall = false;
        await _installPathFallback(path);
        return;
      }
    }
  }

  Future<void> _onPrimaryPressed() async {
    if (_busy) return;
    final UpdateStateManager? manager = _manager;
    if (manager != null &&
        manager.state.stage == UpdateStage.ready &&
        manager.state.apkPath != null &&
        manager.state.info != null) {
      await manager.startInstall(
        info: manager.state.info!,
        apkPath: manager.state.apkPath!,
      );
      return;
    }
    if (_apkPath != null) {
      await _installPathFallback(_apkPath!);
      return;
    }
    await _checkAndInstall();
  }

  Future<void> _checkAndInstall() async {
    if (_busy) return;
    setState(() {
      _checking = true;
      _changelogText = '';
      _changelogExpanded = false;
      _status = '正在检查更新...';
    });
    UpdateInfo? found;
    try {
      final UpdateCheckResponse response = await _service.checkForUpdate();
      AppLogger.instance.i(
        '更新检查结果=${response.result.name}',
        tag: LogTag.update,
      );
      if (!mounted) return;
      if (response.result != UpdateCheckResult.updateAvailable ||
          response.updateInfo == null) {
        setState(() {
          _apkPath = null;
          _changelogText = '';
          _status = switch (response.result) {
            UpdateCheckResult.upToDate =>
              _withHint('已是最新版本', response.message),
            UpdateCheckResult.updateAvailable => '发现新版本',
            // 「清单暂时拿不到」与「网络不通」必须分开说：前者是更新源那边
            // 没有或拒绝，后者才是本机网络。混成一句用户没法判断该找谁。
            UpdateCheckResult.manifestUnavailable =>
              '更新源暂时没有可用的版本清单，稍后再试',
            UpdateCheckResult.networkError => '连不上更新源，请检查网络',
            UpdateCheckResult.parseError => '版本清单内容异常，稍后再试',
          };
        });
        return;
      }
      found = response.updateInfo!;
      setState(() {
        _apkPath = null;
        _status =
            '发现新版本 v${found!.version} (${found.buildNumber})，正在自动下载...';
      });
    } finally {
      if (mounted) setState(() => _checking = false);
    }

    if (!mounted) return;

    final UpdateStateManager? manager = _manager;
    if (manager != null) {
      final bool ok = await manager.downloadAndInstall(
        info: found,
        source: UpdateSource.manual,
      );
      if (!mounted) return;
      if (!ok && manager.state.stage == UpdateStage.ready) {
        _syncFromManager(manager);
      }
      return;
    }

    await _downloadAndInstallFallback(found);
  }

  /// 把结果里附带的补充说明拼到主文案后面（清单停更一类）。
  static String _withHint(String base, String? hint) =>
      (hint == null || hint.isEmpty) ? base : '$base（$hint）';

  Future<void> _downloadAndInstallFallback(UpdateInfo info) async {
    setState(() {
      _localDownloading = true;
      _localProgress = 0;
    });
    String? verifiedPath;
    try {
      final String? path = await _service.downloadApk(
        info,
        onProgress: (int received, int total) {
          if (!mounted || total <= 0) return;
          setState(() {
            _localProgress = received / total;
            _status =
                '正在下载 v${info.version} (${info.buildNumber}) ${(_localProgress * 100).floor()}%';
          });
        },
      );
      if (!mounted) return;
      if (path == null) {
        setState(() => _status = '下载失败，请点按钮重试');
        return;
      }
      final bool ok = await _service.verifySha256(path, info.sha256);
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _apkPath = null;
          _status = '安装包完整性检查失败，已丢弃';
        });
        return;
      }
      verifiedPath = path;
      setState(() {
        _apkPath = path;
        _localProgress = 1.0;
        _status = '完整性检查通过，正在准备安装...';
      });
    } finally {
      if (mounted) setState(() => _localDownloading = false);
    }

    if (mounted) {
      await _installPathFallback(verifiedPath);
    }
  }

  Future<void> _installPathFallback(String path) async {
    if (_localInstalling) return;
    setState(() => _localInstalling = true);
    try {
      final bool granted = await _service.canRequestInstall();
      if (!granted) {
        _pendingPermissionInstall = true;
        await _service.requestInstallPermission();
        if (!mounted) return;
        setState(() => _status = '需要「安装未知应用」权限，开启后返回将自动安装');
        return;
      }
      _pendingPermissionInstall = false;
      final bool ok = await _service.installApk(path);
      if (!mounted) return;
      setState(() => _status = ok ? '已拉起系统安装器' : '安装器启动失败，可点按钮重试');
    } finally {
      if (mounted) setState(() => _localInstalling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final double progress = _manager?.state.stage == UpdateStage.downloading
        ? _manager!.state.progress
        : _localProgress;
    final String primaryLabel = _isInstalling
        ? '安装中...'
        : _isDownloading
        ? '下载中...'
        : _checking
        ? '检查中...'
        : _isReady
        ? '立即安装'
        : '检查更新';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(_status, style: theme.textTheme.bodySmall),
        if (_changelog.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          InkWell(
            key: const ValueKey<String>('updateChangelogToggle'),
            onTap: () => setState(() => _changelogExpanded = !_changelogExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Text(
                _changelogExpanded ? '收起' : '更新内容',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: context.tokenColors.primaryText,
                ),
              ),
            ),
          ),
          if (_changelogExpanded)
            Padding(
              key: const ValueKey<String>('updateChangelogBody'),
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: partnerRichMarkdownText(
                context,
                _changelog,
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
        if (_isDownloading) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          LinearProgressIndicator(value: progress > 0 ? progress : null),
        ],
        const SizedBox(height: AppSpacing.sm),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: <Widget>[
            AppButton(
              key: AutomationKeys.updateCheck,
              variant: AppButtonVariant.primary,
              icon: AppIcons.download,
              label: primaryLabel,
              onPressed: _busy ? null : _onPrimaryPressed,
            ),
            if (_isDownloading && _manager != null)
              AppButton(
                variant: AppButtonVariant.neutral,
                label: '取消',
                onPressed: () => _manager!.cancelDownload(),
              ),
          ],
        ),
      ],
    );
  }
}

/// 让 `DevHomePage` 只负责摆放。
Widget buildUpdatePanel() => const UpdatePanel();

/// 路由名在包 00 里没有真实导航，面板只把当前值写进日志便于对照。
String describeCurrentRoute() => routeProbeState.currentRoute ?? 'root';
