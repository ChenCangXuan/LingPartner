/// 远控工作台会话抽屉的行操作菜单与会话级交互动作（置顶、分叉、归档、重命名、复制 ID、添加工作区）。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart'
    show
        DshClient,
        DshRemoteException,
        SessionAttachmentItem,
        SessionAttachmentsResult,
        SessionProjections;
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteDshClient, RemoteHostSession;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../remote/host_link.dart';
import '../../../remote/remote_session_port.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_toast.dart';
import '../detail/detail_materials_panel.dart'
    show
        filterMountedSessionAttachments,
        formatMaterialMention,
        showSessionMaterialsSheet;
import '../remote_detail_widgets.dart';
import '../remote_editorial_tokens.dart';
import '../remote_network_details_source.dart';
import '../remote_sessions_drawer.dart' show RemoteSessionsDrawer;
import '../remote_workbench_models.dart';
import 'remote_drawer_session_rows.dart' show RemoteDrawerActionRow;
import 'remote_drawer_source.dart' show remoteDrawerAuthorizationLost;

import 'package:dshpartner/core/theme/app_icons.dart';

export 'remote_drawer_session_rows.dart' show RemoteDrawerActionRow;

part 'remote_drawer_rename_confirmation.dart';

bool _unchangedTarget() => true;

/// 切换会话置顶状态并静默刷新抽屉列表。
Future<void> toggleRemoteDrawerPin(
  BuildContext context, {
  required RemoteWorkbenchGateway gateway,
  required RemoteSessionSummary session,
  required Future<void> Function() onReloadSilent,
  bool Function() isCurrent = _unchangedTarget,
}) async {
  if (!isCurrent()) return;
  try {
    if (session.isPinned) {
      await gateway.unpinSession(session.sessionId);
    } else {
      await gateway.pinSession(session.sessionId);
    }
    if (!isCurrent()) return;
    await onReloadSilent();
    if (!context.mounted || !isCurrent()) return;
    // 回执按操作意图给（取消置顶 / 已置顶），不按操作前的状态判断。
    AppToast.show(context, message: session.isPinned ? '已取消置顶' : '已置顶');
  } on Object {
    if (!context.mounted || !isCurrent()) return;
    AppToast.show(context, message: '没置顶成功，稍后再试', type: ToastType.error);
  }
}

/// 分叉为新会话并自动切到新会话。
Future<void> forkRemoteDrawerSession(
  BuildContext context, {
  required RemoteWorkbenchGateway gateway,
  required RemoteSessionSummary session,
  required Future<void> Function() onReloadSilent,
  bool Function() isCurrent = _unchangedTarget,
  required ValueChanged<String> onSelectSession,
}) async {
  if (!isCurrent()) return;
  try {
    final String forked = await gateway.forkSession(session.sessionId);
    if (!isCurrent()) return;
    await onReloadSilent();
    if (!context.mounted || !isCurrent()) return;
    AppToast.show(context, message: '已分叉出新会话');
    onSelectSession(forked);
  } on Object {
    if (!context.mounted || !isCurrent()) return;
    AppToast.show(context, message: '没分成，稍后再试', type: ToastType.error);
  }
}

/// 归档或取消归档会话（带确认弹窗）。
Future<void> archiveRemoteDrawerSession(
  BuildContext context, {
  required RemoteWorkbenchGateway gateway,
  required RemoteSessionSummary session,
  required Future<void> Function() onReloadSilent,
  bool Function() isCurrent = _unchangedTarget,
}) async {
  if (!isCurrent()) return;
  final bool? ok = await AppConfirmDialog.show(
    context,
    title: session.isArchived ? '取消归档这条会话？' : '归档这条会话？',
    content: session.isArchived ? '取消后它会回到会话列表。' : '归档后它从列表里收起，电脑上的会话内容不会删除。',
    confirmLabel: session.isArchived ? '取消归档' : '归档',
    destructive: !session.isArchived,
  );
  if (ok != true || !isCurrent()) return;
  try {
    if (session.isArchived) {
      await gateway.unarchiveSession(session.sessionId);
    } else {
      await gateway.archiveSession(session.sessionId);
    }
    if (!isCurrent()) return;
    await onReloadSilent();
    if (!context.mounted || !isCurrent()) return;
    AppToast.show(context, message: session.isArchived ? '已取消归档' : '已归档');
  } on Object {
    if (!context.mounted || !isCurrent()) return;
    AppToast.show(context, message: '没归档成功，稍后再试', type: ToastType.error);
  }
}

/// 复制会话 ID 到剪贴板。
Future<void> copyRemoteDrawerSessionId(
  BuildContext context, {
  required RemoteSessionSummary session,
}) async {
  await Clipboard.setData(ClipboardData(text: session.sessionId));
  if (!context.mounted) return;
  AppToast.show(context, message: '已复制会话 ID');
}

/// 「添加工作区」：直接问目录路径，建完刷新切换器。
Future<void> addRemoteDrawerWorkspace(
  BuildContext context, {
  required RemoteWorkbenchGateway gateway,
  required Future<void> Function() onReloadSilent,
}) async {
  final TextEditingController controller = TextEditingController();
  final String? path = await AppCenterDialog.showWithTitle<String>(
    context,
    title: '添加工作区',
    subtitle: '填电脑上的目录路径，会话会按目录归在一起。',
    child: AppInput(controller: controller, hint: '电脑上的目录路径'),
    actions: AppDialogActions(
      confirmLabel: '添加',
      onConfirm: () => Navigator.of(context).pop(controller.text),
      onCancel: () => Navigator.of(context).pop(),
    ),
  );
  if (path == null || path.trim().isEmpty) return;
  try {
    await gateway.createWorkspace(path.trim());
    await onReloadSilent();
    if (!context.mounted) return;
    AppToast.show(context, message: '已添加工作区');
  } on Object {
    if (!context.mounted) return;
    AppToast.show(context, message: '没加上，确认这个目录在电脑上存在', type: ToastType.error);
  }
}

/// 会话「三个点」分层菜单（长按行亦复用）：
/// 一级放高频（重命名 / 置顶）+「更多 >」二级入口 + 底部危险归档；
/// 低频功能（分叉 / 复制会话 ID / 导出与跨电脑转移）收拢进「更多」。
Future<void> openRemoteDrawerRowActionsSheet(
  BuildContext context, {
  required RemoteSessionSummary session,
  required VoidCallback onRename,
  required VoidCallback onTogglePin,
  required VoidCallback onArchive,
  required VoidCallback onFork,
  required VoidCallback onCopyId,
  VoidCallback? onOpenTransfer,
  Future<SessionAttachmentsResult?> Function()? loadMaterials,
  FutureOr<void> Function(SessionAttachmentsResult)? onOpenMaterials,
  Listenable? materialsSourceChanges,
  bool Function()? isMaterialsSourceCurrent,
}) async {
  bool showMore = false;
  bool wantsRename = false;
  _MaterialsReply materials = (null, null);
  bool materialsReading = false;
  final ModalRoute<Object?>? ownerRoute = ModalRoute.of(context);
  ModalRoute<SessionAttachmentsResult>? menuRoute;
  bool canReadMaterials() => isMaterialsSourceCurrent?.call() != false;
  final selected = await AppBottomSheet.show<SessionAttachmentsResult>(
    context,
    title: session.title,
    child: StatefulBuilder(
      builder: (BuildContext sheetContext, StateSetter setSheetState) {
        final firstBuild = menuRoute == null;
        menuRoute ??= ModalRoute.of<SessionAttachmentsResult>(sheetContext);
        bool isOpen() =>
            sheetContext.mounted &&
            menuRoute?.isCurrent == true &&
            canReadMaterials();
        Future<void> readMaterials({bool retry = false}) async {
          if (!isOpen() ||
              materialsReading ||
              loadMaterials == null ||
              (retry && materials.$2 != _MaterialsNote.unavailable)) {
            return;
          }
          materialsReading = true;
          if (retry) setSheetState(() {});
          final result = await _readDrawerMaterials(
            loadMaterials,
            session.sessionId,
          );
          if (!isOpen()) return;
          setSheetState(() {
            materials = result;
            materialsReading = false;
          });
        }

        if (firstBuild && onOpenMaterials != null) {
          unawaited(Future<void>.microtask(readMaterials));
        }
        Widget buildMaterialsRow(BuildContext context, Widget? _) {
          if (!canReadMaterials()) return const SizedBox.shrink();
          final (data, note) = materials;
          void retry() => unawaited(readMaterials(retry: true));
          return Column(
            children: [
              if (data != null)
                RemoteDrawerActionRow(
                  rowKey: _materialsEntry,
                  icon: AppIcons.layers,
                  label: '查看传入素材',
                  onTap: () {
                    if (isOpen()) menuRoute?.navigator?.pop(data);
                  },
                ),
              if (note != null)
                Semantics(
                  liveRegion: true,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.pageMargin,
                      vertical: AppSpacing.xs,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: AppSpacing.space12,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              note.label,
                              style: RemoteEditorialTokens(context.tokenColors)
                                  .note,
                            ),
                          ),
                          if (note == _MaterialsNote.unavailable) ...[
                            const SizedBox(width: AppSpacing.sm),
                            AppButton(
                              key: _materialsRetry,
                              label: '重试',
                              variant: AppButtonVariant.neutralText,
                              size: AppButtonSize.small,
                              loading: materialsReading,
                              onPressed: retry,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        }

        if (showMore) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              RemoteDrawerActionRow(
                rowKey: const ValueKey<String>('remote.drawer.actions.back'),
                icon: AppIcons.chevronLeft,
                label: '返回',
                onTap: () => setSheetState(() => showMore = false),
              ),
              const RemoteDivider(),
              RemoteDrawerActionRow(
                rowKey: const ValueKey<String>('remote.drawer.actions.fork'),
                icon: AppIcons.split,
                label: '分叉为新会话',
                onTap: () {
                  Navigator.of(sheetContext).maybePop();
                  onFork();
                },
              ),
              RemoteDrawerActionRow(
                rowKey: const ValueKey<String>('remote.drawer.actions.copyId'),
                icon: AppIcons.copy,
                label: '复制会话 ID',
                onTap: () {
                  Navigator.of(sheetContext).maybePop();
                  onCopyId();
                },
              ),
              if (onOpenTransfer != null)
                RemoteDrawerActionRow(
                  rowKey: const ValueKey<String>(
                    'remote.drawer.actions.transfer',
                  ),
                  icon: AppIcons.share,
                  label: '导出与跨电脑转移',
                  onTap: () {
                    Navigator.of(sheetContext).maybePop();
                    onOpenTransfer();
                  },
                ),
            ],
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            RemoteDrawerActionRow(
              rowKey: const ValueKey<String>('remote.drawer.actions.rename'),
              icon: AppIcons.edit,
              label: '重命名',
              onTap: () {
                if (menuRoute?.isCurrent != true) return;
                wantsRename = true;
                Navigator.of(sheetContext).pop();
              },
            ),
            RemoteDrawerActionRow(
              rowKey: const ValueKey<String>('remote.drawer.actions.pin'),
              icon: session.isPinned ? AppIcons.pinOff : AppIcons.pin,
              label: session.isPinned ? '取消置顶' : '置顶会话',
              onTap: () {
                Navigator.of(sheetContext).maybePop();
                onTogglePin();
              },
            ),
            if (materials != (null, null))
              ListenableBuilder(
                listenable: Listenable.merge([materialsSourceChanges]),
                builder: buildMaterialsRow,
              ),
            const RemoteDivider(),
            RemoteDrawerActionRow(
              rowKey: const ValueKey<String>('remote.drawer.actions.more'),
              icon: AppIcons.more,
              label: '更多',
              trailing: AppIcons.chevronRight,
              onTap: () => setSheetState(() => showMore = true),
            ),
            const RemoteDivider(),
            RemoteDrawerActionRow(
              rowKey: const ValueKey<String>('remote.drawer.actions.archive'),
              icon: session.isArchived
                  ? AppIcons.archiveRestore
                  : AppIcons.archive,
              label: session.isArchived ? '取消归档' : '归档会话',
              danger: !session.isArchived,
              onTap: () {
                Navigator.of(sheetContext).maybePop();
                onArchive();
              },
            ),
          ],
        );
      },
    ),
  );
  await menuRoute?.completed;
  if (wantsRename && context.mounted && ownerRoute?.isCurrent != false) {
    onRename();
    return;
  }
  if (context.mounted &&
      ownerRoute?.isCurrent != false &&
      selected != null &&
      onOpenMaterials != null &&
      canReadMaterials()) {
    await onOpenMaterials(selected);
  }
}

const _materialsEntry = ValueKey('remote.drawer.actions.materials');
const _materialsRetry = ValueKey('remote.drawer.materials.retry');

enum _MaterialsNote {
  denied('无权读取传入素材'),
  unavailable('暂未取到传入素材'),
  partial('部分素材暂未取到');

  const _MaterialsNote(this.label);
  final String label;
}

typedef _MaterialsReply = (SessionAttachmentsResult?, _MaterialsNote?);

Future<_MaterialsReply> _readDrawerMaterials(
  Future<SessionAttachmentsResult?> Function() load,
  String sessionId,
) async {
  const unavailable = (null, _MaterialsNote.unavailable);
  try {
    final raw = await load();
    if (raw == null ||
        (raw.sessionId.isNotEmpty && raw.sessionId != sessionId)) {
      return unavailable;
    }
    final mounted = filterMountedSessionAttachments(raw);
    // The envelope scopes legacy items with no explicit owner; provenance is separate.
    final items = mounted
        .where((item) => item.sessionId.isEmpty || item.sessionId == sessionId)
        .toList();
    final conflict = items.length != mounted.length;
    if (items.isEmpty) return conflict ? unavailable : (null, null);
    return (
      SessionAttachmentsResult(
        sessionId: sessionId,
        items: items,
        workspaceRoot: raw.workspaceRoot,
      ),
      conflict ? _MaterialsNote.partial : null,
    );
  } on DshRemoteException catch (error) {
    return switch (error.code) {
      'PERMISSION_DENIED' || 'FORBIDDEN' => (null, _MaterialsNote.denied),
      'ATTACHMENTS_LIST_UNSUPPORTED' => (null, null),
      _ => unavailable,
    };
  } on Object {
    return unavailable;
  }
}

/// 会话行三点菜单的整套动作接线。
///
/// 从抽屉里搬出来：`remote_sessions_drawer.dart` 已经顶在 700 行棘轮上，而这里
/// 只是把网关能力按菜单项摊开，和本文件的其它动作同源。抽屉只负责传自己的回调。
Future<void> openRemoteDrawerRowActions({
  required BuildContext context,
  required RemoteSessionSummary session,
  required RemoteWorkbenchGateway gateway,
  required Future<void> Function() onReloadSilent,
  required ValueChanged<String> onSelectSession,
  required VoidCallback? onOpenTransfer,
  required void Function(String sessionId, String mention)? onInsertReference,
  required RemoteOpenFilePreview? filePreviewOpener,
  required RemoteDrawerRenameTitles renameTitles,
  required bool Function() isCurrent,
  required Listenable targetChanges,
}) async {
  if (!isCurrent()) return;
  final renameSource = gateway is DshRemoteWorkbenchGateway
      ? _DrawerRenameSource(context, gateway, isCurrent)
      : null;
  final source = _DrawerMaterialsSource.capture(
    context,
    gateway,
    session.sessionId,
    isCurrent,
  );
  final changes = Listenable.merge([source?.alive, targetChanges]);
  try {
    await openRemoteDrawerRowActionsSheet(
      context,
      session: session,
      onRename: () =>
          unawaited(_openRename(context, renameSource, session, renameTitles)),
      onTogglePin: () => unawaited(
        toggleRemoteDrawerPin(
          context,
          gateway: gateway,
          session: session,
          onReloadSilent: onReloadSilent,
          isCurrent: isCurrent,
        ),
      ),
      onArchive: () => unawaited(
        archiveRemoteDrawerSession(
          context,
          gateway: gateway,
          session: session,
          onReloadSilent: onReloadSilent,
          isCurrent: isCurrent,
        ),
      ),
      onFork: () => unawaited(
        forkRemoteDrawerSession(
          context,
          gateway: gateway,
          session: session,
          onReloadSilent: onReloadSilent,
          isCurrent: isCurrent,
          onSelectSession: onSelectSession,
        ),
      ),
      onCopyId: () {
        if (isCurrent()) {
          unawaited(copyRemoteDrawerSessionId(context, session: session));
        }
      },
      onOpenTransfer: onOpenTransfer == null
          ? null
          : () {
              if (isCurrent()) onOpenTransfer();
            },
      materialsSourceChanges: changes,
      isMaterialsSourceCurrent: source?.isCurrent,
      loadMaterials: source?.load,
      onOpenMaterials: source == null
          ? null
          : (SessionAttachmentsResult result) async {
              if (!source.validate()) return;
              final preview = filePreviewOpener;
              await showSessionMaterialsSheet(
                context,
                sessionTitle: session.title,
                result: result,
                sourceChanges: changes,
                isSourceCurrent: source.isCurrent,
                onPreviewItem: preview == null
                    ? null
                    : (SessionAttachmentItem item) {
                        if (!source.validate()) return;
                        unawaited(
                          preview(
                            context,
                            RemoteFilePreviewRequest(
                              sessionId: source.sessionId,
                              hostId: source.hostId,
                              path: item.path,
                              displayName: item.name,
                              label: item.name,
                              mimeType: remoteArtifactMimeOf(item.path),
                            ),
                          ),
                        );
                      },
                onInsertReference: onInsertReference == null
                    ? null
                    : (SessionAttachmentItem item) {
                        if (!source.validate()) return;
                        onInsertReference(
                          source.sessionId,
                          formatMaterialMention(item),
                        );
                      },
              );
            },
    );
  } finally {
    source?.dispose();
  }
}

/// One source per row menu, also owned by its gallery until it closes.
class _DrawerMaterialsSource {
  _DrawerMaterialsSource(
    this.owner,
    this.gateway,
    this.sessionId,
    this.hostId,
    this.ownsSource,
  ) : _generation = _generationOf(gateway),
      _port = gateway is DshRemoteWorkbenchGateway ? gateway.port : null {
    _client = _port?.client;
    final notifier = AppRuntimeContainer.instance.remoteSessionPortNotifier;
    if (_port != null && identical(notifier.value, _port)) {
      _runtimePort = notifier;
      notifier.addListener(_invalidate);
    }
    _link = gateway.linkStates.listen((HostLinkState state) {
      if (state != HostLinkState.connected || !isCurrent()) _invalidate();
    }, onDone: _invalidate);
  }

  static _DrawerMaterialsSource? capture(
    BuildContext owner,
    RemoteWorkbenchGateway gateway,
    String sessionId,
    bool Function() ownsSource,
  ) {
    if (!gateway.supportsAttachmentsList) return null;
    final host = gateway.connectedHostId;
    if (!gateway.isConnected ||
        gateway.linkState != HostLinkState.connected ||
        host == null ||
        host.isEmpty ||
        gateway.activeHostId != host) {
      return null;
    }
    return _DrawerMaterialsSource(owner, gateway, sessionId, host, ownsSource);
  }

  final BuildContext owner;
  final bool Function() ownsSource;
  final RemoteWorkbenchGateway gateway;
  final String sessionId;
  final String hostId;
  final int? _generation;
  final RemoteSessionPort? _port;
  late final DshClient? _client;
  ValueListenable<RemoteSessionPort?>? _runtimePort;
  late final StreamSubscription<HostLinkState> _link;
  final ValueNotifier<bool> alive = ValueNotifier<bool>(true);
  bool _closed = false;

  static int? _generationOf(RemoteWorkbenchGateway gateway) =>
      gateway is RemoteStreamBudgetGateway
      ? (gateway as RemoteStreamBudgetGateway).streamGeneration
      : null;

  bool isCurrent() =>
      !_closed &&
      alive.value &&
      owner.mounted &&
      ownsSource() &&
      gateway.isConnected &&
      gateway.linkState == HostLinkState.connected &&
      gateway.connectedHostId == hostId &&
      gateway.activeHostId == hostId &&
      _generationOf(gateway) == _generation &&
      (_port == null ||
          (_client != null && identical(_port.client, _client))) &&
      (_runtimePort == null || identical(_runtimePort?.value, _port));

  void _invalidate() {
    if (!_closed) alive.value = false;
  }

  bool validate() {
    if (isCurrent()) return true;
    _invalidate();
    return false;
  }

  Future<SessionAttachmentsResult?> load() async =>
      validate() ? gateway.listSessionAttachments(sessionId) : null;

  void dispose() {
    _closed = true;
    _runtimePort?.removeListener(_invalidate);
    unawaited(_link.cancel());
    alive.dispose();
  }
}
