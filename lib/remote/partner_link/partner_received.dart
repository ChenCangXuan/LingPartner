import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../app/runtime/app_runtime_container.dart' show AppRuntimeContainer;
import '../../core/config/app_edition.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../features/remote_workbench/preview/preview_format_classifier.dart'
    show formatPreviewFileSize;
import '../../ui/partner/partner_received_review.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_icon.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/app_segmented_control.dart';
import '../../widgets/common/app_tap_target.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'partner_link_base.dart';
import 'partner_link_secret_store.dart';
import 'partner_link_service.dart';
import 'partner_link_transport.dart';
import 'partner_received_preview.dart';
import 'partner_received_store.dart';
import 'partner_results.dart';
import 'partner_phone_account.dart';
import 'partner_work_editor_store.dart';

enum PartnerReceivedTab { available, received }

PartnerReceivedStore newPartnerReceivedStore() => PartnerReceivedStore(
  service: PartnerLinkService(
    store: PlatformPartnerLinkSecretStore.device(),
    deviceLabel: '这台手机',
    devicePlatform: AppEdition.package,
    appChannel: AppEdition.package,
  ),
  readUser: PartnerPhoneAccount.currentUser,
);

Future<void> openPartnerReceived(
  BuildContext context, {
  required PartnerResultInbox? inbox,
  required PartnerLinkTransportConnector connector,
  PartnerWorkEdits? workEdits,
  PartnerReceivedStore? store,
  ValueListenable<int>? accountRevision,
  PartnerReceivedTab initialTab = PartnerReceivedTab.available,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute<void>(
    builder: (_) => PartnerReceivedPage(
      inbox: inbox,
      connector: connector,
      workEdits: workEdits,
      store: store,
      accountRevision: accountRevision,
      initialTab: initialTab,
    ),
  ),
);

class PartnerReceivedPage extends StatefulWidget {
  const PartnerReceivedPage({
    super.key,
    required this.inbox,
    required this.connector,
    this.store,
    this.accountRevision,
    this.workEdits,
    this.initialTab = PartnerReceivedTab.available,
  });

  final PartnerResultInbox? inbox;
  final PartnerLinkTransportConnector connector;
  final PartnerReceivedStore? store;
  final ValueListenable<int>? accountRevision;
  final PartnerWorkEdits? workEdits;
  final PartnerReceivedTab initialTab;

  @override
  State<PartnerReceivedPage> createState() => _PartnerReceivedPageState();
}

class _Offer {
  _Offer(this.item);
  final PartnerResultItem item;
  String? failure;
  PartnerReceivedFile? pending;
  PartnerReceivedFile? saved;
  bool keepForRetry = false;
}

class _PartnerReceivedPageState extends State<PartnerReceivedPage> {
  late final _revision =
      widget.accountRevision ??
      AppRuntimeContainer.instance.remoteAccountRevision;
  late final int _initial;
  late final _store = widget.store ?? newPartnerReceivedStore();

  late bool _local;
  List<_Offer> _offers = [];
  _Offer? _busy;
  bool _confirming = false;
  bool _loading = false;
  bool _remoteLoaded = false;
  String? _error;
  Future<PartnerReceivedList>? _history;

  bool get _current => mounted && _revision.value == _initial;
  bool get _locked => _loading || _busy != null;

  @override
  void initState() {
    super.initState();
    _initial = _revision.value;
    _local =
        widget.inbox == null ||
        widget.initialTab == PartnerReceivedTab.received;
    if (_local) {
      _history = _store.list();
    } else {
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    if (!_current || _locked || _confirming || widget.inbox == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await widget.inbox!.list(widget.connector);
      if (!_current) return;
      // 最终回执丢失时，电脑可能已移除该行。补确认必须保留原对象和票据。
      final retries = {
        for (final row in _offers)
          if (row.keepForRetry) row.item.id: row,
      };
      _offers = [
        ...retries.values,
        for (final item in items)
          if (!retries.containsKey(item.id)) _Offer(item),
      ];
    } on Object catch (error) {
      if (_current) _error = _reason(error, listing: true);
    } finally {
      if (_current) {
        setState(() {
          _loading = false;
          _remoteLoaded = true;
        });
      }
    }
  }

  String _reason(Object error, {bool listing = false}) {
    final code = error is PartnerLinkRefusal ? error.code : null;
    return switch (code) {
      PartnerLinkCode.crossAccount ||
      PartnerLinkCode.originMismatch ||
      PartnerLinkCode.identityUnverified => '请核对本机登录账号，再重新打开。',
      PartnerLinkCode.scopeNotGranted ||
      PartnerLinkCode.revoked ||
      PartnerLinkCode.notLinked => '请检查电脑配对和查看工作权限。',
      PartnerLinkCode.staleSession => '这次发送已失效，请在电脑上重新选择成品后刷新。',
      PartnerLinkCode.invalidFrame =>
        listing ? '电脑发来的列表无法核验。' : '成品与所选版本不符，未确认接收。',
      _ =>
        listing ? '未能读取成品列表。请确认电脑在线，且两台设备在同一局域网。' : '未能确认接收，请检查连接和手机存储空间后重试。',
    };
  }

  Future<void> _receive(_Offer row) async {
    if (!_current || _locked || _confirming) return;
    final item = row.item;
    final pending = row.pending;
    if (pending == null) {
      _confirming = true;
      try {
        final yes = await AppCenterDialog.showBuilder<bool>(
          context,
          useRootNavigator: true,
          builder: (dialog) => ValueListenableBuilder<int>(
            valueListenable: _revision,
            builder: (_, revision, _) => revision != _initial
                ? AppConfirmDialog(
                    title: '账号已变化，请重新打开。',
                    confirmLabel: '返回',
                    onConfirm: () => Navigator.of(dialog).pop(false),
                  )
                : AppConfirmDialog(
                    title: '接收这份成品？',
                    content:
                        '${item.name}（${formatPreviewFileSize(item.bytes)}）\n核验后保存在这台手机上，同名文件会分开保留。',
                    confirmLabel: '确认接收',
                    onConfirm: () => Navigator.of(dialog).pop(true),
                  ),
          ),
        );
        if (!_current || yes != true) return;
      } finally {
        _confirming = false;
      }
    }
    setState(() {
      _busy = row;
      row.failure = null;
    });
    try {
      final saved = pending == null
          ? await _store.receive(widget.inbox!, widget.connector, item)
          : await _store.save(pending);
      if (!mounted || !_current) return;
      row.saved = saved;
      row.pending = null;
      row.keepForRetry = false;
      _history = _local ? _store.list() : null;
      AppToast.show(context, message: '已保存到「已接收」', type: ToastType.success);
    } on PartnerReceivedPending catch (error) {
      row.pending = error.file;
      row.keepForRetry = true;
      row.failure = '文件已收到，未能保存接收记录。请在这里重试。';
    } on Object catch (error) {
      row.keepForRetry =
          error is! PartnerLinkRefusal ||
          error.code == PartnerLinkCode.unavailable ||
          error.code == PartnerLinkCode.expired;
      row.failure = _reason(error);
    } finally {
      if (_current) setState(() => _busy = null);
    }
  }

  void _open(PartnerReceivedFile file) {
    if (!_current) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PartnerReceivedPreview(
          file: file,
          store: _store,
          revision: _revision,
          initialRevision: _initial,
        ),
      ),
    );
  }

  void _openDetail(List<PartnerReceivedFile> files, PartnerReceivedFile file) {
    if (!_current) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PartnerReceivedDetailPage(
          files: files,
          file: file,
          store: _store,
          revision: _revision,
          initialRevision: _initial,
          pair: widget.workEdits?.actions?.pair,
          workEdits: widget.workEdits,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: _revision,
    builder: (context, revision, _) {
      if (revision != _initial) {
        return const PrimaryPageScaffold(
          title: '电脑成品',
          showBack: true,
          contentPadding: PageInset.pageMargin,
          body: Center(child: Text('账号已变化，请返回后重新打开。')),
        );
      }
      return PrimaryPageScaffold(
        // 分段条和列表各自使用共用页边距。
        contentPadding: PageInset.none,
        title: '电脑成品',
        showBack: true,
        menuItems: [
          if (!_locked && (_local || widget.inbox != null))
            AppOverflowMenuItem(
              icon: AppIcons.refresh,
              label: '刷新',
              onTap: _local ? _reloadHistory : _refresh,
            ),
        ],
        body: Column(
          children: [
            AppSegmentedControl.single(
              placement: SegmentedPlacement.pageToolbar,
              segments: const [
                SegmentItem(value: 'available', label: '待接收'),
                SegmentItem(value: 'received', label: '已接收'),
              ],
              selectedValue: _local ? 'received' : 'available',
              onValueChanged: (value) {
                final next = value == 'received';
                setState(() {
                  _local = next;
                  if (_local) _history ??= _store.list();
                });
                if (!next && widget.inbox != null && !_remoteLoaded) {
                  unawaited(_refresh());
                }
              },
            ),
            Expanded(child: _local ? _localList() : _remoteList()),
          ],
        ),
      );
    },
  );

  void _reloadHistory() => setState(() {
    _history = _store.list();
  });

  Future<void> _retryReceipt(PartnerReceivedFile file) async {
    final inbox = widget.inbox;
    if (inbox == null || !_current || _locked) return;
    setState(() => _loading = true);
    try {
      await _store.retryReceipt(inbox, widget.connector, file);
      if (!mounted || !_current) return;
      _offers.removeWhere((row) => file.correspondsTo(row.item));
      _reloadHistory();
      AppToast.show(context, message: '电脑已收到回执', type: ToastType.success);
    } catch (error) {
      if (mounted && _current) AppToast.show(context, message: _reason(error));
    } finally {
      if (_current) setState(() => _loading = false);
    }
  }

  Widget _localList() => FutureBuilder<PartnerReceivedList>(
    future: _history,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const AppLoadingState(message: '正在读取本机成品');
      }
      if (snapshot.hasError) {
        final error = snapshot.error;
        if (error is PartnerLinkRefusal &&
            error.code == PartnerLinkCode.identityUnverified) {
          return _notice('这台手机还没有接收过成品。');
        }
        return _notice(
          error is PartnerLinkRefusal ? '请登录接收时的账号，再查看本机成品。' : '暂时无法读取本机接收记录。',
          _reloadHistory,
        );
      }
      final list = snapshot.requireData;
      if (list.files.isEmpty) {
        return list.damaged
            ? _notice('本机接收记录损坏，无法读取。', _reloadHistory)
            : _notice('还没有已接收的成品。\n接收后，即使电脑离线也能在这里打开。');
      }
      return ListView.builder(
        key: const PageStorageKey('partner.received.local'),
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        itemCount: list.files.length + (list.damaged ? 1 : 0),
        itemBuilder: (context, index) {
          if (index == list.files.length) {
            return const Padding(
              padding: EdgeInsets.all(AppSpacing.lg),
              child: Text('部分接收记录损坏，无法显示。'),
            );
          }
          final file = list.files[index];
          final date = file.receivedAt.toString().substring(0, 19);
          final pair = widget.workEdits?.actions?.pair;
          final origin =
              !file.awaitingReceipt && pair != null && file.belongsTo(pair)
              ? file.origin
              : null;
          final row = _row(
            name: origin == null
                ? file.name
                : '${file.name} · 第 ${origin.rev} 版',
            title: file.title,
            bytes: file.bytes,
            status: file.awaitingReceipt ? '本机已保存 · 回执待确认' : '$date 接收',
            action: origin == null ? '打开' : '详情',
            onTap: origin == null
                ? () => _open(file)
                : () => _openDetail(list.files, file),
          );
          if (origin != null) {
            return KeyedSubtree(
              key: ValueKey(
                'partner.received.version.${origin.workId}.${origin.rev}.${file.digest}',
              ),
              child: row,
            );
          }
          if (!file.awaitingReceipt || widget.inbox == null) return row;
          return Column(
            children: [
              row,
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.pageMargin,
                  ),
                  child: AppButton(
                    variant: AppButtonVariant.neutralText,
                    label: '重发回执',
                    onPressed: _locked ? null : () => _retryReceipt(file),
                  ),
                ),
              ),
            ],
          );
        },
      );
    },
  );

  Widget _remoteList() {
    if (widget.inbox == null) {
      return _notice('请先与电脑配对并允许查看工作。\n本机保存的成品仍可在「已接收」中打开。');
    }
    if (_loading) return const AppLoadingState(message: '正在读取电脑成品列表');
    if (_error != null) return _notice(_error!, _refresh);
    final issues = widget.inbox!.issues;
    if (issues.isNotEmpty && _offers.isEmpty) {
      return _notice(issues.join('\n'), _refresh);
    }
    if (_offers.isEmpty) return _notice('没有待接收的成品。\n在电脑上选择「发送到手机」后刷新。');
    return ListView(
      key: const PageStorageKey('partner.received.remote'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      children: [
        for (final issue in issues)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Text(issue, style: context.textTheme.bodySmall),
          ),
        for (final row in _offers) _offerRow(row),
      ],
    );
  }

  Widget _offerRow(_Offer row) {
    final file = row.saved;
    final busy = row == _busy;
    return _row(
      name: row.item.name,
      title: row.item.title,
      bytes: row.item.bytes,
      status: busy
          ? (row.pending == null ? '正在接收并核验…' : '正在保存接收记录…')
          : file != null
          ? '已接收'
          : row.failure,
      failed: row.failure != null,
      busy: busy,
      action: file != null
          ? '打开'
          : row.failure == null
          ? '接收'
          : '重试',
      onTap: file != null
          ? () => _open(file)
          : _locked
          ? null
          : () => _receive(row),
    );
  }

  Widget _row({
    required String name,
    required String title,
    required int bytes,
    required String? status,
    required String action,
    required VoidCallback? onTap,
    bool busy = false,
    bool failed = false,
  }) {
    final colors = context.tokenColors;
    final secondary = context.textTheme.bodySmall?.copyWith(
      color: colors.textSecondary,
    );
    return AppTapTarget(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.pageMargin,
          vertical: AppSpacing.lg,
        ),
        child: Row(
          children: [
            const AppIcon(AppIcons.fileDoc, scale: AppIconScale.lg),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: context.textTheme.titleSmall,
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    '${formatPreviewFileSize(bytes)} · $title',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: secondary,
                  ),
                  if (status != null) ...[
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      status,
                      style: failed
                          ? secondary?.copyWith(
                              color: context.colorScheme.error,
                            )
                          : secondary,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.md),
            if (busy)
              const SizedBox.square(
                dimension: AppSpacing.xl,
                child: CircularProgressIndicator(),
              )
            else
              Text(
                action,
                style: context.textTheme.labelLarge?.copyWith(
                  color: onTap == null ? colors.textTertiary : colors.accent,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _notice(String text, [VoidCallback? retry]) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            text,
            textAlign: TextAlign.center,
            style: context.textTheme.bodyMedium?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
          if (retry != null) ...[
            const SizedBox(height: AppSpacing.lg),
            AppButton(
              label: '重试',
              variant: AppButtonVariant.secondary,
              onPressed: retry,
            ),
          ],
        ],
      ),
    ),
  );
}
