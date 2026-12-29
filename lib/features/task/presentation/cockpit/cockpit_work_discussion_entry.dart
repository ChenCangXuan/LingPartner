import 'dart:async';

import 'package:flutter/material.dart';

import 'cockpit_work_sessions.dart';
import '../../../../core/work/work_types.dart' show WorkKey;
import '../../../../widgets/common/app_button.dart';
import '../../../../worker/work_query.dart' show WorkDetailSnapshot;
import '../../../leads/domain/lead_models.dart';
import 'work_discussion_gateway.dart';
import 'work_discussion_page.dart';

/// Opens the durable group discussion for one work from its detail page.
class CockpitWorkDiscussionEntry extends StatelessWidget {
  const CockpitWorkDiscussionEntry({
    super.key,
    required this.workKey,
    required this.workTitle,
    required this.detail,
    required this.leads,
    required this.builder,
    required this.enabled,
    this.sessions,
    this.accessChanges,
    this.canRead,
    this.onReturn,
  });

  final WorkKey workKey;
  final String workTitle;
  final WorkDetailSnapshot detail;
  final List<Lead> leads;
  final WorkDiscussionGatewayBuilder builder;
  final bool enabled;
  final WorkSessionGroup? sessions;
  final Listenable? accessChanges;
  final bool Function()? canRead;
  final Future<void> Function()? onReturn;

  Future<void> _open(BuildContext context) async {
    final gateway = builder(workKey, detail);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WorkDiscussionPage(
          workKey: workKey,
          workTitle: workTitle,
          gateway: gateway,
          leads: leads,
          sessions: sessions,
          accessChanges: accessChanges,
          canRead: canRead,
        ),
      ),
    );
    if (context.mounted && (canRead?.call() ?? true)) await onReturn?.call();
  }

  @override
  Widget build(BuildContext context) => AppButton(
    key: const ValueKey<String>('work.discussion.open'),
    label: '群聊',
    variant: AppButtonVariant.secondary,
    size: AppButtonSize.small,
    onPressed: enabled ? () => unawaited(_open(context)) : null,
  );
}
