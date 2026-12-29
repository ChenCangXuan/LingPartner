import 'package:flutter/material.dart';

import '../../features/remote_workbench/partner_office.dart';
import '../../remote/partner_link/partner_link_runtime.dart';
import '../../widgets/common/app_toast.dart';

/// A previously opened settings page must not silently follow a new pairing
/// and present folders belonging to a different computer.
Future<void> choosePairedDirectory(
  BuildContext context, {
  required String session,
  required OfficeRequest request,
}) async {
  final service = PartnerLinkRuntime.service;
  try {
    final account = await PartnerLinkRuntime.accountProvider();
    final pair = account == null
        ? null
        : await service.current(
            account: account.account,
            origin: account.origin,
          );
    if (!context.mounted) return;
    if (pair?.sessionId != session) {
      AppToast.show(context, message: '电脑连接已变化，请回到配对页面重新打开。');
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => PartnerOfficeFolderPicker(request: request),
      ),
    );
  } on Object {
    if (context.mounted) AppToast.show(context, message: '暂时无法确认电脑连接。');
  }
}
