import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../desktop/companion/desktop_office_local_dsh_dialog.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_toggle.dart';
import '../../widgets/common/partner_surface.dart';

typedef OfficeToolData = Map<String, Object?>;
typedef OfficeToolRequest = Future<OfficeToolData> Function(OfficeToolData);

String? officeProviderLabel(Object? provider) => switch (provider) {
  'codex' => 'Codex',
  'agy' => 'Antigravity',
  'dsh' => 'DSH',
  _ => null,
};

/// A listed executable and an eligible launch target are different things.
final class OfficeTool {
  const OfficeTool(this.data);
  final OfficeToolData data;
  String get id => data['provider'] as String;
  String get name => officeProviderLabel(id)!;
  bool get enabled => data['enabled'] == true;
  bool get available => data['available'] == true;
  bool get allowed => data['allowed'] != false;
  bool get localDsh => id == 'dsh' && data['local'] == true;
  bool get localEnabled => data['localEnabled'] == true;
  bool get detected =>
      data['localInstalled'] == true &&
      data['localRevision'] is String &&
      (data['localRevision'] as String).isNotEmpty;
  String get localState => data['localState'] as String? ?? 'unknown';
  bool get canRetry =>
      localEnabled && (localState == 'failed' || localState == 'paused');
  bool get usable =>
      enabled &&
      available &&
      allowed &&
      (!localDsh ||
          (localEnabled &&
              data['writable'] != false &&
              data['option'] is String &&
              (data['option'] as String).isNotEmpty));
  bool get waitingLocal =>
      id == 'dsh' &&
      enabled &&
      allowed &&
      localEnabled &&
      !available &&
      (localDsh || target.isEmpty) &&
      (localState == 'starting' || canRetry);
  bool get selectable => usable || waitingLocal;
  bool get usesLocal => localDsh || waitingLocal;
  String get choiceLabel => usesLocal ? '本机 DSH' : name;
  bool retainsSelection(OfficeTool previous) =>
      selectable &&
      usesLocal == previous.usesLocal &&
      (waitingLocal ||
          previous.waitingLocal ||
          data['option'] == previous.data['option']);
  bool canStart(bool write) =>
      usable &&
      (id == 'codex' || localDsh || write) &&
      (!write || data['writable'] != false);
  String get localStatus {
    final reason = data['localReason'] as String?;
    final state = switch (localState) {
      'missing' => '未检测到 DSH，请在电脑上安装后刷新。',
      'off' => '开启一次，重启后自动连接。可在灵伙伴工作区执行任务和写入文件。',
      'starting' => '正在启动，请稍候。',
      'ready' => '已就绪',
      'failed' => '启动失败',
      'paused' => '已暂停',
      'changed' => '检测到 DSH 已变更，请重新启用。',
      _ => '请更新电脑端后重新核对。',
    };
    if (reason != null &&
        reason.isNotEmpty &&
        (localState == 'failed' || localState == 'paused')) {
      return reason;
    }
    return state;
  }

  String get reason => data['reason'] as String? ?? '';
  String get target =>
      [data['host'], data['workspace']].whereType<String>().join(' · ');
  String get scope => data['scope'] as String? ?? 'reset';
  int get active => data['active'] as int? ?? 0;
  String get status => [
    if (reason.isNotEmpty)
      reason
    else if (!enabled)
      '已停用'
    else if (!allowed)
      '本工作区未启用'
    else if (!available)
      '暂不可用'
    else if (target.isNotEmpty)
      target
    else
      '已启用',
    if (active > 0) '$active 场工作进行中',
  ].join(' · ');
}

final class OfficeToolCatalog {
  OfficeToolCatalog._(this.tools, this.preferred, this.revision);
  final int? revision;
  final List<OfficeTool> tools;
  final String? preferred;
  OfficeTool? find(String? id) =>
      tools.where((tool) => tool.id == id).firstOrNull;
  Map<String, String> get options => {
    for (final tool in tools)
      if (tool.selectable) tool.id: tool.choiceLabel,
  };
  String? get initial {
    if (find(preferred)?.selectable == true) return preferred;
    return options.keys.singleOrNull;
  }

  static Future<OfficeToolCatalog> load(
    OfficeToolRequest request, {
    String? root,
  }) async {
    final reply = await request({'action': 'tools', 'root': ?root});
    if (reply['error'] != null || reply['tools'] is! List) {
      throw const FormatException();
    }
    final ids = <String>{};
    final tools = <OfficeTool>[];
    for (final record in reply['tools'] as List) {
      if (record is! OfficeToolData ||
          officeProviderLabel(record['provider']) == null) {
        continue;
      }
      final tool = OfficeTool(record);
      if (!ids.add(tool.id)) throw const FormatException();
      tools.add(tool);
    }
    return OfficeToolCatalog._(
      List.unmodifiable(tools),
      reply['defaultProvider'] as String?,
      reply['revision'] as int?,
    );
  }
}

/// Keep the selection and draft while the desktop resolves the workspace.
class OfficeLocalDshStatus extends StatefulWidget {
  const OfficeLocalDshStatus({
    super.key,
    required this.tool,
    required this.refresh,
    required this.request,
  });
  final OfficeTool tool;
  final Future<void> Function() refresh;
  final OfficeToolRequest request;
  @override
  State<OfficeLocalDshStatus> createState() => _LocalStatusState();
}

class _LocalStatusState extends State<OfficeLocalDshStatus> {
  bool pending = false;
  String? error;
  @override
  void initState() {
    super.initState();
    _poll();
  }

  Timer? _timer;
  void _poll() {
    if (widget.tool.localState != 'starting') return;
    _timer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (timer.tick >= 6 || widget.tool.localState != 'starting') {
        timer.cancel();
      }
      if (!pending &&
          widget.tool.localState == 'starting' &&
          ModalRoute.isCurrentOf(context) == true) {
        unawaited(widget.refresh());
      }
    });
  }

  @override
  void didUpdateWidget(OfficeLocalDshStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tool.localState != widget.tool.localState) {
      _timer?.cancel();
      error = null;
      _poll();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _reload(bool retry) async {
    if (pending) return;
    setState(() {
      pending = true;
      error = null;
    });
    try {
      if (retry) await _changeLocalDsh(widget.request, 'retry');
      if (mounted) await widget.refresh();
    } on FormatException catch (e) {
      error = e.message;
    } catch (_) {
      error = '无法确认启动结果，请刷新。';
    } finally {
      if (mounted) setState(() => pending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tool = widget.tool;
    final retry =
        tool.canRetry &&
        context
                .getInheritedWidgetOfExactType<OfficeDesktopControls>()
                ?.configure !=
            null;
    return PartnerActionRow(
      title: tool.usable ? tool.target : error ?? tool.localStatus,
      subtitle: tool.usable
          ? '需要审批时，请在 DSH 中处理。'
          : tool.canRetry && !retry
          ? '请在电脑上重试，再刷新状态。'
          : null,
      trailing: tool.usable
          ? null
          : AppButton(
              label: retry ? '重试' : '刷新',
              size: AppButtonSize.small,
              variant: AppButtonVariant.neutralText,
              onPressed: pending ? null : () => _reload(retry),
            ),
    );
  }
}

Future<void> _changeLocalDsh(
  OfficeToolRequest request,
  String action, {
  Object? revision,
}) async {
  final result = await request({
    'action': 'localDsh',
    'request': action,
    'option': ?revision,
  });
  if (result['ok'] != true || result['error'] != null) {
    throw FormatException(result['error'] as String? ?? '未能确认更改结果，请刷新。');
  }
}

typedef ConfigureDsh = Future<void> Function(
  BuildContext context,
  String? root,
);

/// Only an authenticated Windows window may grant host control.
class OfficeDesktopControls extends InheritedWidget {
  const OfficeDesktopControls({
    super.key,
    required super.child,
    required this.configure,
  });
  final ConfigureDsh? configure;
  @override
  bool updateShouldNotify(OfficeDesktopControls oldWidget) =>
      configure != oldWidget.configure;
}

Future<void> showOfficeToolManager(
  BuildContext context, {
  required OfficeToolRequest request,
  String? root,
}) {
  final configure = context
      .getInheritedWidgetOfExactType<OfficeDesktopControls>()
      ?.configure;
  return AppCenterDialog.showBuilder<void>(
    context,
    builder: (_) =>
        _OfficeToolManager(request: request, root: root, configure: configure),
  );
}

class _OfficeToolManager extends StatefulWidget {
  const _OfficeToolManager({
    required this.request,
    required this.root,
    required this.configure,
  });
  final ConfigureDsh? configure;
  final OfficeToolRequest request;
  final String? root;

  @override
  State<_OfficeToolManager> createState() => _OfficeToolManagerState();
}

class _OfficeToolManagerState extends State<_OfficeToolManager> {
  OfficeToolCatalog? _catalog;
  bool _pending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Timer? _timer;
  int _polls = 0;
  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh([OfficeToolData? change]) async {
    if (_pending) return;
    setState(() {
      _pending = true;
      _error = null;
    });
    try {
      if (change != null) {
        final result = await widget.request({
          'action': 'configureTools',
          'root': ?widget.root,
          'revision': _catalog?.revision,
          ...change,
        });
        if (result['error'] case final String error) {
          if (mounted) setState(() => _error = error);
          return;
        }
      }
      final catalog = await OfficeToolCatalog.load(
        widget.request,
        root: widget.root,
      );
      if (!mounted) return;
      setState(() => _catalog = catalog);
      _timer?.cancel();
      if (catalog.find('dsh')?.localState != 'starting') {
        _polls = 0;
      } else if (_polls++ < 6) {
        _timer = Timer(const Duration(seconds: 2), () {
          if (ModalRoute.isCurrentOf(context) == true && _error == null) {
            unawaited(_refresh());
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _catalog = null;
          _error = change == null ? '暂时读不到工具列表，请检查电脑连接和版本。' : '未能确认更改结果，请重新核对。';
        });
      }
    } finally {
      if (mounted) setState(() => _pending = false);
    }
  }

  Future<void> _local(OfficeTool tool, String action) async {
    if (_pending || widget.configure == null) return;
    setState(() {
      _pending = true;
      _error = null;
    });
    String? failure;
    try {
      await _changeLocalDsh(
        widget.request,
        action,
        revision: action == 'enable' ? tool.data['localRevision'] : null,
      );
    } on FormatException catch (e) {
      failure = e.message;
    } catch (_) {
      failure = '未能确认更改结果，请重新核对。';
    }
    if (!mounted) return;
    _pending = false;
    await _refresh();
    if (mounted && failure != null) setState(() => _error = failure);
  }

  Widget _localRow(OfficeTool tool) {
    final desktop = widget.configure != null;
    final status = [
      if (!desktop && tool.localState == 'off')
        '未启用，请在电脑上开启。'
      else
        tool.localStatus,
      if (tool.localDsh && tool.usable && tool.target.isNotEmpty) tool.target,
      if (widget.root != null &&
          !tool.localDsh &&
          tool.usable &&
          tool.target.isNotEmpty)
        '当前工作区使用远程 DSH · ${tool.target}',
      if (tool.active > 0) '${tool.active} 场工作进行中',
    ].join('\n');
    if (!desktop) return PartnerActionRow(title: '本机 DSH', subtitle: status);
    return DesktopLocalDshControl(
      enabled: tool.localEnabled,
      detected: tool.detected,
      pending: _pending,
      status: status,
      active: tool.data['localActive'] as int? ?? 0,
      changed: tool.localState == 'changed',
      retry: tool.canRetry,
      change: (action) => _local(tool, action),
    );
  }

  Future<void> _toggle(OfficeTool tool, bool enable) async {
    if (!enable) {
      final accepted = await AppConfirmDialog.show(
        context,
        title: '停用 ${tool.name}？',
        content: '所有工作区将暂停向它发送新指令。已有记录仍可查看，正在进行的工作不会因此停止。',
        confirmLabel: '停用',
        cancelLabel: '取消',
      );
      if (!mounted || accepted != true) return;
    }
    await _refresh({'provider': tool.id, 'enabled': enable});
  }

  @override
  Widget build(BuildContext context) {
    final catalog = _catalog;
    final dsh = catalog?.find('dsh');
    final defaults = {
      ...?catalog?.options,
      // Global settings have no workspace to resolve into a launch target.
      if (widget.root == null &&
          dsh != null &&
          dsh.enabled &&
          dsh.localEnabled &&
          (dsh.localState == 'ready' || dsh.localState == 'starting'))
        'dsh': '本机 DSH',
    };
    return AppCenterDialog(
      formWidth: true,
      title: '管理执行工具',
      subtitle: '选择这台电脑上可用的工具。启用后，本人配对的手机也能选择。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_pending) const LinearProgressIndicator(),
          if (catalog != null) ...[
            for (final tool in catalog.tools) ...[
              if (tool.id == 'dsh')
                _localRow(tool)
              else
                PartnerActionRow(
                  title: tool.name,
                  subtitle: !tool.available && tool.id == 'agy'
                      ? '请在电脑上安装并登录 Antigravity CLI，再重新核对。'
                      : !tool.available && tool.id == 'codex'
                      ? '请在电脑上安装并登录 Codex CLI，再重新核对。'
                      : tool.status,
                  trailing: Semantics(
                    label: '启用 ${tool.name}',
                    child: AppToggle(
                      key: ValueKey('office.toggle.${tool.id}'),
                      value: tool.enabled,
                      onChanged: _pending || catalog.revision == null
                          ? null
                          : (v) => _toggle(tool, v),
                    ),
                  ),
                ),
            ],
            if (catalog.tools.isEmpty) const Text('还没有可用的执行工具，请先在电脑上安装并登录。'),
            if (defaults.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.md),
              AppChoiceField<String>(
                label: '新建会话的默认工具',
                hint: '每次选择',
                options: {'': '每次选择', ...defaults},
                value: defaults.containsKey(catalog.preferred)
                    ? catalog.preferred
                    : '',
                onChanged: _pending || catalog.revision == null
                    ? null
                    : (id) {
                        if (id.isEmpty && catalog.preferred == null) return;
                        _refresh({
                          'provider': id.isEmpty ? catalog.preferred : id,
                          'makeDefault': id.isNotEmpty,
                        });
                      },
              ),
            ],
            if (widget.root != null &&
                catalog.tools.isNotEmpty &&
                catalog.revision != null)
              PartnerDisclosure(
                title: '当前工作区的权限',
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final tool in catalog.tools)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.sm,
                        ),
                        child: AppChoiceField<String>(
                          label: tool.name,
                          options: {
                            'reset': '跟随电脑设置',
                            if (tool.id == 'codex' || tool.scope == 'readOnly')
                              'readOnly': '仅限只读会话',
                            if (tool.scope == 'allow') 'allow': '允许已启用的工具',
                            'deny': '不在这个工作区使用',
                          },
                          value: tool.scope,
                          onChanged: _pending
                              ? null
                              : (v) => _refresh({
                                  'provider': tool.id,
                                  'option': v,
                                }),
                        ),
                      ),
                  ],
                ),
              ),
            if (dsh != null && widget.configure != null)
              Align(
                alignment: Alignment.centerLeft,
                child: AppButton(
                  label: '远程主机与工作区',
                  icon: AppIcons.remoteHost,
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  onPressed: _pending
                      ? null
                      : () async {
                          await widget.configure!(context, widget.root);
                          if (mounted) await _refresh();
                        },
                ),
              ),
          ],
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
              child: Text(
                error,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          const SizedBox(height: AppSpacing.md),
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              icon: AppIcons.refresh,
              label: '重新核对工具',
              onPressed: _pending ? null : _refresh,
              size: AppButtonSize.small,
              variant: AppButtonVariant.neutralText,
            ),
          ),
        ],
      ),
    );
  }
}
