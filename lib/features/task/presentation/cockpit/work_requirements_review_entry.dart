import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../app/runtime/app_runtime_container.dart';
import '../../../../core/work/work_types.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../worker/work_requirements_review.dart';
import '../../../../worker/work_requirements_review_models.dart';
import 'work_requirements_editor_page.dart';

final class WorkRequirementsReviewEntry extends StatelessWidget {
  const WorkRequirementsReviewEntry({
    super.key,
    required this.workKey,
    this.onSaved,
    this.gateway,
  });

  final WorkKey workKey;
  final Future<void> Function()? onSaved;
  final WorkRequirementsReviewGateway? gateway;

  Future<void> _open(BuildContext context) async {
    final database =
        AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
    final resolved =
        gateway ??
        (database == null
            ? const UnavailableWorkRequirementsReviewGateway()
            : WorkRequirementsReviewService(database));
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) =>
            WorkRequirementsEditorPage(workKey: workKey, gateway: resolved),
      ),
    );
    if (changed == true) await onSaved?.call();
  }

  @override
  Widget build(BuildContext context) {
    return AppButton(
      key: const ValueKey<String>('work_requirements_review_entry'),
      label: '核对要求',
      variant: AppButtonVariant.neutralText,
      size: AppButtonSize.small,
      onPressed: () => unawaited(_open(context)),
    );
  }
}
