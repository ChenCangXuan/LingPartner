import 'package:flutter/material.dart';

import '../app/route_probe.dart';
import '../bootstrap/edition_ports.dart';
import '../core/logging/app_logger.dart';
import '../core/extensions/context_extension.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// Shared local controls. Owner-only access to the Android shared
/// directory comes through the same permissions page as the rest of the app.
class LogPanel extends StatefulWidget {
  const LogPanel({super.key, this.showMarker = true, this.onChanged});
  final bool showMarker;
  final Future<void> Function()? onChanged;

  @override
  State<LogPanel> createState() => _LogPanelState();
}

class _LogPanelState extends State<LogPanel> {
  /// 最近一次 init 的结果。默认是「不可用」，初始化完成后被替换。
  LogStorage _storage = LogStorage.unavailable;

  String _last = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final logger = AppLogger.instance;
    if (logger.isInitialized) {
      _storage = logger.storage;
    } else {
      _refresh();
    }
  }

  /// 刷新落点。`init()` 本身幂等（并发调用共享同一次探测），
  /// 因此这里不需要额外的「已初始化」判断。
  Future<void> _refresh() async {
    final storage = await AppLogger.instance.init();
    if (!mounted) return;
    setState(() => _storage = storage);
  }

  Future<void> _checkAfterSettings() async {
    if (!mounted || !EditionPorts.personal || _busy) return;
    setState(() => _busy = true);
    try {
      final refreshed = await AppLogger.instance.refreshStorage();
      await widget.onChanged?.call();
      if (!mounted) return;
      setState(() {
        _storage = refreshed;
        _last = refreshed.isPublic
            ? '日志已保存到手机共享存储。'
            : refreshed.isAvailable
            ? '共享目录暂不可写，日志保存在应用目录。'
            : '无法写入日志，请检查存储空间。';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _mark() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await AppLogger.instance.writeMarker(
        route: routeProbeState.currentRoute ?? 'root',
        note: '开发自检台手动标记',
      );
      AppLogger.instance.i('已写上报标记', tag: LogTag.devTest);
      await AppLogger.instance.flush();
      if (!mounted) return;
      setState(
        () => _last = EditionPorts.personal
            ? '已标记 ${file.uri.pathSegments.last}'
            : '已在运行日志中标记此刻',
      );
    } catch (error) {
      AppLogger.instance.e('写上报标记失败', tag: LogTag.devTest, error: error);
      if (!mounted) return;
      setState(() => _last = '暂时无法标记，请检查存储空间。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    if (_busy) return;
    final clear = await AppConfirmDialog.show(
      context,
      title: '清除运行日志和标记？',
      content: '只清理当前目录，不会删除聊天、任务或已发送的文件。',
      confirmLabel: '清除',
      destructive: true,
      irreversible: true,
    );
    if (!mounted || clear != true || _busy) return;
    setState(() => _busy = true);
    try {
      await AppLogger.instance.clear();
      await widget.onChanged?.call();
      // 清完立刻记一行：否则「清除成功」与「日志目录根本没写进去」看起来一样。
      AppLogger.instance.i('日志已清除', tag: LogTag.devTest);
      if (!mounted) return;
      setState(() => _last = '日志已清除（业务数据未动）');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 落点文案：不可用必须说出来，不能显示成空串让用户以为「今天没日志」。
  String get _dirLabel {
    if (_storage.dirPath.isEmpty) return '暂时无法读取日志目录';
    if (!EditionPorts.personal) return '应用私有目录';
    return _storage.isFallback ? '${_storage.dirPath}（应用目录）' : _storage.dirPath;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('保存位置  $_dirLabel', style: theme.textTheme.bodySmall),
        if (EditionPorts.owner case final owner?)
          owner.logStorageControl(
            shared: _storage.isPublic,
            onReturn: _checkAfterSettings,
          ),
        const SizedBox(height: 8),
        if (widget.showMarker)
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              key: AutomationKeys.logMarker,
              variant: AppButtonVariant.secondary,
              icon: AppIcons.bookmarkAdd,
              label: '标记此刻（仅本机）',
              onPressed: _busy ? null : _mark,
            ),
          ),
        const SizedBox(height: 8),
        // 清日志与上面两项之间补 1dp 分隔线：它是本区块里唯一的清理动作，
        // 靠分隔而不是靠颜色把它和上面的功能项分开。
        Divider(
          height: AppSpacing.hairline,
          thickness: AppSpacing.hairline,
          color: context.tokenColors.dividerLine,
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            variant: AppButtonVariant.neutral,
            label: '清除当前目录的运行日志和标记',
            onPressed: _busy ? null : _clear,
          ),
        ),
        if (_last.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(_last, style: theme.textTheme.bodySmall),
        ],
      ],
    );
  }
}

/// 让 `DevHomePage` 不用关心面板的内部实现，只负责摆放。
Widget buildLogPanel() => const LogPanel();
