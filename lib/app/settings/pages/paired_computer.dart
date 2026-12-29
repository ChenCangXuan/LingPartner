import 'package:flutter/material.dart';

import '../../../features/task/presentation/partner_desktop_tasks_page.dart';
import '../../../remote/partner_link/partner_desktop_chat.dart';
import '../../../remote/partner_link/partner_desktop_tasks.dart';
import '../../../remote/partner_link/partner_link_base.dart';
import '../../../remote/partner_link/partner_link_runtime.dart';
import '../../../remote/partner_link/partner_work_preview.dart';
import '../../../ui/partner/partner_desktop_source.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../runtime/app_runtime_container.dart';
import 'partner_link_page.dart';

Future<PartnerWorkPreview?> currentComputer() async {
  final service = PartnerLinkRuntime.service;
  final account = await PartnerLinkRuntime.accountProvider();
  if (account == null) return null;
  final credential = await service.current(
    account: account.account,
    origin: account.origin,
  );
  if (credential == null ||
      !credential.scopes.contains(PartnerLinkScope.work)) {
    return null;
  }
  return PartnerWorkPreview(
    service,
    credential,
    accountProvider: PartnerLinkRuntime.presenceProvider,
  );
}

void usePairedComputer() {
  resolveDesktopChat = () async {
    final preview = await currentComputer();
    if (preview == null ||
        !preview.credential.scopes.contains(PartnerLinkScope.dialogue)) {
      return null;
    }
    return PartnerDesktopChat(preview);
  };
  openDesktopPairing = openPartnerLinkPage;
}

Future<void> openDesktopTasks(
  BuildContext context, {
  required bool calendar,
}) async {
  final account = AppRuntimeContainer.instance.remoteAccountRevision;
  final revision = account.value;
  try {
    var preview = await currentComputer();
    if (!context.mounted || revision != account.value) return;
    if (preview == null ||
        !preview.credential.scopes.containsAll(PartnerLinkScopes.schedule)) {
      final open = await AppConfirmDialog.show(
        context,
        title: '接着看电脑上的安排',
        content: '请在配对时允许查看待办和日历。手机上的个人安排仍然留在这台手机。',
        confirmLabel: '设备与配对',
        cancelLabel: '先不连接',
      );
      if (open != true || !context.mounted) return;
      await openPartnerLinkPage(context);
      if (!context.mounted || revision != account.value) return;
      preview = await currentComputer();
      if (!context.mounted ||
          revision != account.value ||
          preview == null ||
          !preview.credential.scopes.containsAll(PartnerLinkScopes.schedule)) {
        return;
      }
    }
    final schedule = PartnerDesktopTasks(preview);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => PartnerDesktopTasksPage(
          store: schedule.store,
          newDraftStore: schedule.newStore,
          editable: schedule.canEdit,
          calendar: calendar,
          accountRevision: account,
        ),
      ),
    );
  } catch (_) {
    if (!context.mounted) return;
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '未能接续电脑',
      child: const Text('请核对账号和配对状态，再打开电脑上的安排。'),
    );
  }
}
