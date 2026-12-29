import 'package:flutter/material.dart';

import '../../features/remote_workbench/partner_office.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'settings_workspace_directory_picker.dart';

/// Shared with the chat drawer. This entry shows the connected computer's
/// live folders and keeps the user's current settings route on return.
class ComputerWorkspacesPage extends StatelessWidget {
  const ComputerWorkspacesPage({super.key, required this.session});
  final String session;

  Future<void> _add(BuildContext context, OfficeRequest request) =>
      choosePairedDirectory(context, session: session, request: request);

  @override
  Widget build(BuildContext context) => PrimaryPageScaffold(
    title: '工作区',
    showBack: true,
    contentPadding: PageInset.pageMargin,
    body: ListView(
      children: [
        PartnerOfficeDirectory(
          key: ValueKey(session),
          pageContext: context,
          session: session,
          onAdd: (request) => _add(context, request),
        ),
      ],
    ),
  );
}
