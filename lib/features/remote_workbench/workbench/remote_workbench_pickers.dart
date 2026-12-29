/// 远控工作台弹窗与选择器：主机切换器、顶栏模型选择器、停全部确认与调试七态取证面板。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/partner/companion_profile.dart'
    show CompanionProfileStore;
import '../../../core/partner/persona_keys.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../data/partner_data_layer.dart';
import '../../../devtest/remote_workbench_debug_scenes.dart';
import '../../../router/tools/domain_ports.dart' show AssignmentPort;
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/partner_surface.dart';
import '../../../worker/assignment_assembly.dart'
    show buildAssignmentPort, runtimeAppVersion;
import '../remote_detail_widgets.dart';
import '../remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 调试七态取证用的固定演示转录。
ChatTranscript buildRemoteDebugTranscript() {
  final ChatTranscript transcript = ChatTranscript();
  final DateTime t0 = DateTime.utc(2026, 11, 29, 9, 0, 0);
  final List<Map<String, Object?>> payloads = <Map<String, Object?>>[
    <String, Object?>{
      'seq': 1,
      'type': 'user/message',
      'time': t0.millisecondsSinceEpoch,
      'data': <String, Object?>{
        'id': 'debug-u1',
        'role': 'user',
        'content': <Object?>[
          <String, Object?>{'type': 'text', 'text': '帮我看看今天的构建日志'},
        ],
        'source': <String, Object?>{'kind': 'user'},
      },
    },
    <String, Object?>{
      'seq': 2,
      'type': 'assistant/message',
      'time': t0.add(const Duration(seconds: 1)).millisecondsSinceEpoch,
      'data': <String, Object?>{
        'turn': 1,
        'step': 1,
        'message': <String, Object?>{
          'id': 'debug-a1',
          'role': 'assistant',
          'content': <Object?>[
            <String, Object?>{
              'type': 'text',
              'text': '我查了最近一次构建，失败原因在依赖解析这一步，下面是具体行。',
            },
          ],
          'source': <String, Object?>{'kind': 'model'},
        },
      },
    },
    <String, Object?>{
      'seq': 3,
      'type': 'tool/call',
      'time': t0.add(const Duration(seconds: 2)).millisecondsSinceEpoch,
      'data': <String, Object?>{
        'turn': 1,
        'step': 1,
        'callId': 'debug-c1',
        'name': 'bash',
        'arguments': '{"command":"flutter build"}',
      },
    },
    <String, Object?>{
      'seq': 4,
      'type': 'tool/result',
      'time': t0.add(const Duration(seconds: 3)).millisecondsSinceEpoch,
      'data': <String, Object?>{
        'turn': 1,
        'step': 1,
        'message': <String, Object?>{
          'id': 'debug-t1',
          'role': 'tool',
          'toolCallId': 'debug-c1',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': '构建失败：依赖解析错误'},
          ],
          'source': <String, Object?>{'kind': 'tool'},
        },
      },
    },
  ];
  for (final Map<String, Object?> payload in payloads) {
    transcript.apply(SessionLogEvent.fromJson(payload));
  }
  return transcript;
}

/// 调试构建长按顶栏标题弹出的七态取证面板。
void showRemoteDebugPhasesSheet(
  BuildContext context, {
  required RemoteWorkbenchGateway? gateway,
  required String? activeSessionId,
  required Widget Function(RemoteWorkbenchDebugState debugState) pageBuilder,
}) {
  final NavigatorState navigator = Navigator.of(context);
  unawaited(
    AppBottomSheet.show<void>(
      context,
      title: '七态取证',
      subtitle: '仅调试构建可见',
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (final RemoteStreamPhase phase in RemoteStreamPhase.values)
              PartnerActionRow(
                title: formatRemoteStreamPhase(phase),
                subtitle: formatRemoteStreamPhaseDetail(phase),
                onTap: () {
                  navigator.pop();
                  unawaited(
                    navigator.push(
                      MaterialPageRoute<void>(
                        builder: (_) => pageBuilder(
                          RemoteWorkbenchDebugState(
                            phase: phase,
                            hasContent: phase != RemoteStreamPhase.loading,
                            readOnlyReason:
                                phase == RemoteStreamPhase.offlineCache
                                ? '离线，恢复后可发送'
                                : null,
                            sessionId: 'debug-session',
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            if (kDebugMode) ...<Widget>[
              const RemoteDivider(height: AppSpacing.xl),
              buildRemoteWorkbenchDebugBar(
                context,
                gateway: gateway,
                sessionId: activeSessionId,
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

/// 切换在线电脑底部弹窗。
Future<void> showRemoteHostSwitcherSheet(
  BuildContext context, {
  required List<RemoteHost> hosts,
  required String? activeHostId,
  required ValueChanged<RemoteHost> onSelectHost,
  required VoidCallback onOpenConnectionPage,
}) async {
  await AppBottomSheet.show<void>(
    context,
    title: '切换在线电脑',
    subtitle: '选择要连接操作的电脑',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final RemoteHost host in hosts)
          RemotePickerOption(
            label: '${host.name}${host.online ? '' : '（离线）'}',
            icon: AppIcons.monitor,
            selected: host.id == activeHostId,
            onTap: host.online
                ? () {
                    Navigator.of(context).pop();
                    onSelectHost(host);
                  }
                : null,
          ),
        const SizedBox(height: AppSpacing.sm),
        AppButton(
          label: '打开连接与配对管理',
          icon: AppIcons.settingsAlt,
          variant: AppButtonVariant.secondary,
          size: AppButtonSize.small,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          onPressed: () {
            Navigator.of(context).pop();
            onOpenConnectionPage();
          },
        ),
      ],
    ),
  );
}

/// 一次模型切换的回执：成功与否、给用户看的一句话、以及最终生效的选择。
typedef RemoteModelPickResult = ({
  bool ok,
  String message,
  ModelSelection? selected,
});

/// 输入区模型胶囊：草稿态与普通会话态都能切，点击必有反馈。
///
/// 目录由调用方缓存（连接就绪时已预拉），这里只在缓存空时再拉一次；
/// 拉不到、目录空、供应商这次没读出来都如实说明，不做假成功。
Future<void> showRemoteTopBarModelPicker(
  BuildContext context, {
  required bool connected,
  ModelSelection? currentSelection,
  ModelSelection? Function()? readCurrent,
  bool Function()? isCurrent,
  bool waitForExit = false,
  required Future<ModelCatalog?> Function() loadCatalog,
  required Future<RemoteModelPickResult> Function(ModelSelection selection)
  onSelect,
}) async {
  if (!connected) {
    AppToast.show(context, message: '电脑还没连上，先连上再切模型');
    return;
  }
  ModelCatalog? catalog = await loadCatalog();
  if (!context.mounted || isCurrent?.call() == false) return;
  if (catalog == null) {
    AppToast.show(context, message: '模型列表没取到，稍后再试', type: ToastType.error);
    return;
  }
  if (catalog.models.isEmpty) {
    // 预拉之后电脑上可能刚配好凭据：空目录再拉一次，仍空才说实话。
    catalog = await loadCatalog();
    if (!context.mounted || isCurrent?.call() == false) return;
    if (catalog == null) {
      AppToast.show(context, message: '模型列表没取到，稍后再试', type: ToastType.error);
      return;
    }
    if (catalog.models.isEmpty) {
      AppToast.show(context, message: '这台电脑还没有可用模型，先去电脑上配一个');
      return;
    }
  }
  ModalRoute<dynamic>? dialog;
  try {
    final picked = await AppCenterDialog.showSteps<ModelSelection>(
      context,
      builder: (ctx) {
        if (waitForExit) dialog ??= ModalRoute.of(ctx);
        return _RemoteModelPickerDialog(
          catalog: catalog!,
          current: readCurrent == null ? currentSelection : readCurrent(),
        );
      },
    );
    if (!context.mounted || isCurrent?.call() == false || picked == null) {
      return;
    }
    final result = await onSelect(picked);
    if (!context.mounted || isCurrent?.call() == false) return;
    AppToast.show(
      context,
      message: result.message,
      type: result.ok ? ToastType.hint : ToastType.error,
    );
  } finally {
    // The selection future resolves at pop, before the exit and focus handoff.
    if (dialog case final route?) await route.completed;
  }
}

/// 模型面板：先看渠道和模型，点多档模型才换到这一个模型的强度选择。
///
/// 强度不是整份目录的附加区，而是同一次选择的第二步——两屏各自只回答一个问题。
class _RemoteModelPickerDialog extends StatefulWidget {
  const _RemoteModelPickerDialog({
    required this.catalog,
    required this.current,
  });

  final ModelCatalog catalog;
  final ModelSelection? current;

  @override
  State<_RemoteModelPickerDialog> createState() =>
      _RemoteModelPickerDialogState();
}

class _RemoteModelPickerDialogState extends State<_RemoteModelPickerDialog> {
  final ScrollController _scroll = ScrollController();
  ModelInfo? _effortsOf;
  double _listOffset = 0;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// 这一项是不是当前生效的那条模型。
  bool _isCurrent(ModelInfo info) {
    final ModelSelection? current = widget.current;
    return current != null &&
        current.provider == info.provider &&
        current.model == info.id;
  }

  /// 仅重名时补充来源，避免把别的渠道同名模型当成同一项。
  String _selectionLabel(ModelInfo info) {
    final catalog = widget.catalog;
    if (!catalog.models.any(
      (m) => m.name == info.name && m.provider != info.provider,
    )) {
      return info.name;
    }
    final group = catalog.groups.firstWhere((g) => g.id == info.provider);
    final channel = group.name.isEmpty ? group.id : group.name;
    return '${info.name} · $channel';
  }

  /// 多于一档思考深度才值得让人选；单档直接用唯一那一档，没有档就不带。
  bool _offersEfforts(ModelInfo info) => info.efforts.length > 1;

  void _tapModel(ModelInfo info) {
    if (!_offersEfforts(info)) {
      // 单档：带上唯一合法档；零档：不沿用旧档，交给电脑端默认。
      final String? only = info.efforts.isEmpty ? null : info.efforts.first.id;
      _close(
        ModelSelection(
          provider: info.provider,
          model: info.id,
          reasoningEffort: only,
        ),
      );
      return;
    }
    _listOffset = _scroll.hasClients ? _scroll.offset : 0;
    setState(() => _effortsOf = info);
    _jumpTo(0);
  }

  void _backToModels() {
    final double restore = _listOffset;
    setState(() => _effortsOf = null);
    _jumpTo(restore);
  }

  void _jumpTo(double offset) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(
        offset.clamp(0, _scroll.position.maxScrollExtent).toDouble(),
      );
    });
  }

  void _close(ModelSelection selection) => Navigator.of(context).pop(selection);

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final ModelInfo? effortOf = _effortsOf;
    if (effortOf != null) {
      final String? selectedEffort = _isCurrent(effortOf)
          ? widget.current?.reasoningEffort
          : null;
      return AppCenterDialog(
        title: '思考强度',
        subtitle: _selectionLabel(effortOf),
        onBack: _backToModels,
        backKey: const Key('remote.model.back'),
        scrollController: _scroll,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final effort in effortOf.efforts)
              _PickerRow(
                key: ValueKey<String>('remote.model.effort.${effort.id}'),
                name: effort.name,
                selected: effort.id == selectedEffort,
                onTap: () => _close(
                  ModelSelection(
                    provider: effortOf.provider,
                    model: effortOf.id,
                    reasoningEffort: effort.id,
                  ),
                ),
              ),
          ],
        ),
      );
    }
    return AppCenterDialog(
      title: '切换模型',
      scrollController: _scroll,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (final ProviderGroup group in widget.catalog.groups)
            if (group.models.isNotEmpty) ...<Widget>[
              Padding(
                padding: const EdgeInsets.only(
                  top: AppSpacing.sm,
                  bottom: AppSpacing.xs,
                ),
                child: Text(
                  group.name,
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    fontWeight: FontWeight.w600,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
              for (final ModelInfo info in group.models)
                _PickerRow(
                  key: ValueKey<String>(
                    'remote.model.${info.provider}.${info.id}',
                  ),
                  name: info.name,
                  providerName: group.name.isEmpty ? group.id : group.name,
                  selected: _isCurrent(info),
                  showsEfforts: _offersEfforts(info),
                  onTap: () => _tapModel(info),
                ),
            ],
          if (widget.catalog.failures.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Text(
              '这些供应商这次没读出来：${widget.catalog.failures.map((f) => f.name).join('、')}',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 同一张纸上的两级选项：名称与勾选对齐，只有会进入下一步的行显示箭头。
class _PickerRow extends StatelessWidget {
  const _PickerRow({
    super.key,
    required this.name,
    required this.selected,
    required this.onTap,
    this.showsEfforts = false,
    this.providerName,
  });

  final String name;
  final String? providerName;
  final bool selected;
  final bool showsEfforts;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final String label = [
      ?providerName,
      name,
      if (selected) providerName == null ? '当前选择' : '当前使用',
      if (showsEfforts) '选择思考强度',
    ].join('，');
    return RemotePickerOption(
      label: name,
      semanticsLabel: label,
      selected: selected,
      opensNext: showsEfforts,
      onTap: onTap,
    );
  }
}

/// 停掉全部在途任务：先弹确认，只有确认弹窗的最终执行按钮用危险红。
Future<void> confirmAndStopAllRemoteAssignments(BuildContext context) async {
  final bool? confirmed = await AppConfirmDialog.show(
    context,
    title: '停掉全部在途任务',
    content: '电脑上正在跑的任务会全部停下，已完成的成果保留；停下来之后要重新派一遍。',
    confirmLabel: '停全部',
    destructive: true,
    irreversible: true,
    rootKey: const ValueKey<String>('remote.stopAll.confirm'),
  );
  if (confirmed != true || !context.mounted) return;
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  if (layer == null) return;
  final String personaKey =
      CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
      PartnerPersonaKeys.dafeiyu;
  final AssignmentPort port = buildAssignmentPort(
    layer,
    personaKey: personaKey,
    clientProvider: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.client,
    activeHostIdProvider: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.activeHostId,
    appVersion: runtimeAppVersion,
    remoteStateChangesProvider: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.stateChanges,
  );
  await port.stopAllAssignments(reason: '用户从远控工作台停全部');
  if (!context.mounted) return;
  AppToast.show(
    context,
    message: '已停止全部进行中的事项',
    type: ToastType.hint,
    autoDismissDuration: const Duration(milliseconds: 1800),
  );
}
