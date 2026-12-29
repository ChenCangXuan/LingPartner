import 'package:flutter/material.dart';

import '../../core/theme/app_icons.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_link_runtime.dart';
import '../../remote/partner_link/partner_link_transport.dart';
import '../../remote/partner_link/partner_received.dart';
import '../../remote/partner_link/partner_results.dart';
import '../../remote/partner_link/partner_work_action.dart';
import '../../remote/partner_link/partner_work_preview.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/partner_file_cards.dart';

typedef _Work = ({String session, String work});
typedef _Files = ({List<PartnerFileRevision> files, String? issue});

Future<_Files> _read(_Work delivery) async {
  final service = PartnerLinkRuntime.service;
  final account = await PartnerLinkRuntime.accountProvider();
  final pair = account == null
      ? null
      : await service.current(account: account.account, origin: account.origin);
  if (pair == null ||
      pair.sessionId != delivery.session ||
      !pair.scopes.containsAll(PartnerLinkScopes.all)) {
    throw const FormatException();
  }
  final preview = PartnerWorkPreview(service, pair);
  final actions = PartnerWorkActions(preview);
  final inbox = PartnerResultInbox(preview);
  final store = newPartnerReceivedStore();
  const connector = PartnerLinkTcpTransportConnector();
  final received = await store.list();
  final local = received.files.where(
    (file) =>
        file.belongsTo(actions.pair) && file.origin?.workId == delivery.work,
  );
  final files = <PartnerFileRevision>[];
  String? issue;
  try {
    final offered = await inbox.list(connector);
    for (final item in offered) {
      if (item.origin?.workId != delivery.work ||
          local.any((file) => file.correspondsTo(item))) {
        continue;
      }
      files.add(
        PartnerFileRevision(
          name: item.name,
          size: item.bytes,
          revision: item.origin?.rev,
          digest: item.sha256,
          load: () => inbox.preview(connector, item),
        ),
      );
    }
  } on Object {
    issue = '暂时无法核对电脑上的交付。';
  }
  for (final file in local) {
    files.add(
      PartnerFileRevision(
        name: file.name,
        size: file.bytes,
        revision: file.origin?.rev,
        digest: file.digest,
        load: () async {
          await actions.checkCurrent();
          final result = await store.open(file);
          await actions.checkCurrent();
          return result.data;
        },
      ),
    );
  }
  await actions.checkCurrent();
  return (files: files, issue: issue);
}

/// Nothing is fetched while scrolling past a work receipt. A preview never
/// confirms receipt, changes a task or adds an item to the user's library.
class PartnerChatFiles extends StatefulWidget {
  const PartnerChatFiles({
    super.key,
    required this.delivery,
    this.read = _read,
  });
  final ({String session, String work}) delivery;
  final Future<({List<PartnerFileRevision> files, String? issue})> Function(
    ({String session, String work}) delivery,
  )
  read;
  @override
  State<PartnerChatFiles> createState() => _FilesState();
}

class _FilesState extends State<PartnerChatFiles> {
  _Files? _data;
  bool _busy = false;
  int _epoch = 0;

  @override
  void didUpdateWidget(PartnerChatFiles oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.delivery != oldWidget.delivery) {
      _epoch++;
      _busy = false;
      _data = null;
    }
  }

  Future<void> _open() async {
    if (_busy) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _data = null;
    });
    try {
      final result = await widget.read(widget.delivery);
      if (mounted && epoch == _epoch) setState(() => _data = result);
    } on Object {
      if (mounted && epoch == _epoch) {
        setState(
          () => _data = (
            files: <PartnerFileRevision>[],
            issue: '请重新核对电脑配对，再查看这件事的文件。',
          ),
        );
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AppButton(
          label: _busy
              ? '正在核对交付…'
              : data == null
              ? '查看交付文件'
              : '刷新交付文件',
          variant: AppButtonVariant.neutralText,
          size: AppButtonSize.small,
          icon: data == null ? AppIcons.folder : AppIcons.refresh,
          onPressed: _busy ? null : _open,
        ),
        if (data != null) ...[
          if (data.issue != null || data.files.isEmpty)
            AppEmptyState(
              title: data.issue ?? '这件事还没有发到手机的文件。',
              size: EmptyStateSize.inline,
              showIcon: false,
            ),
          if (data.files.isNotEmpty) PartnerFileCards(files: data.files),
        ],
      ],
    );
  }
}
