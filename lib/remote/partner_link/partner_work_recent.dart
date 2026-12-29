import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/settings/settings_rows.dart';
import '../../core/theme/app_icons.dart';
import 'partner_link_base.dart';
import 'partner_phone_work_status.dart';
import 'partner_received_store.dart';
import 'partner_work_action.dart';
import 'partner_work_editor_store.dart';

/// 日常入口里只回看这台手机发起、且电脑同意过的交办。
///
/// 状态由电脑只读返回，是否已接收只取本机正式记录。普通文件不会在这里下载。
class PartnerRecentWorkCard extends StatefulWidget {
  const PartnerRecentWorkCard({
    super.key,
    required this.edits,
    required this.readStatus,
    required this.receivedStore,
    required this.onOpenAvailable,
    required this.onOpenReceived,
    this.active = true,
    this.refreshToken = 0,
  });

  final PartnerWorkEdits edits;
  final PartnerPhoneWorkStatusReader readStatus;
  final PartnerReceivedStore receivedStore;
  final Future<void> Function() onOpenAvailable;
  final Future<void> Function() onOpenReceived;

  /// 父页面正在读取工作时先等一等，避免同时占用电脑监听。
  final bool active;
  final int refreshToken;

  @override
  State<PartnerRecentWorkCard> createState() => _PartnerRecentWorkCardState();
}

final class _PhoneWorkRequest {
  const _PhoneWorkRequest({required this.workId, required this.preview});

  final String workId;
  final String preview;
}

class _PartnerRecentWorkCardState extends State<PartnerRecentWorkCard> {
  int _generation = 0;
  bool _loading = false;
  bool _refreshing = false;
  bool _error = false;
  bool _localError = false;
  bool _receivedUnavailable = false;
  bool _busyOpening = false;
  String? _loadedPair;
  List<_PhoneWorkRequest> _requests = const [];
  Map<String, PartnerPhoneWorkStatus> _statuses = const {};
  Set<(String, int)> _received = const {};

  @override
  void initState() {
    super.initState();
    if (widget.active && widget.edits.actions != null) {
      unawaited(_load());
    }
  }

  @override
  void didUpdateWidget(PartnerRecentWorkCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldPair = oldWidget.edits.actions?.pair;
    final nextPair = widget.edits.actions?.pair;
    if (oldPair != nextPair) {
      _generation++;
      _loading = false;
      _refreshing = false;
      _error = false;
      _localError = false;
      _receivedUnavailable = false;
      _busyOpening = false;
      _loadedPair = null;
      _requests = const [];
      _statuses = const {};
      _received = const {};
      if (widget.active && nextPair != null) unawaited(_load());
      return;
    }
    if (!widget.active || nextPair == null) return;
    if (widget.refreshToken != oldWidget.refreshToken ||
        (!oldWidget.active && widget.active)) {
      unawaited(_load());
    }
  }

  bool _current(int generation) =>
      mounted &&
      generation == _generation &&
      widget.edits.actions?.pair == _loadedPair;

  Future<void> _load() async {
    final actions = widget.edits.actions;
    if (!widget.active || actions == null) return;
    final generation = ++_generation;
    final pair = actions.pair;
    if (_loadedPair != pair) {
      _loadedPair = pair;
      _requests = const [];
      _statuses = const {};
      _received = const {};
    }
    setState(() {
      _refreshing = true;
      _loading = _requests.isEmpty;
      _error = false;
      _localError = false;
      _receivedUnavailable = false;
    });
    try {
      final WorkEditLog log;
      try {
        log = await widget.edits.open();
      } on Object {
        if (!_current(generation)) return;
        setState(() {
          _localError = true;
          _error = true;
        });
        return;
      }
      if (!_current(generation)) return;

      try {
        await log.refreshPendingCreates(
          current: () => _current(generation) && widget.active,
        );
      } on Object {
        // 电脑离线时仍可查看此前提交的记录，不把待确认的请求标成已完成。
      }
      if (!_current(generation)) return;
      final requests = _requestsFrom(log);
      var received = const <(String, int)>{};
      var receivedUnavailable = false;
      try {
        final history = await widget.receivedStore.list();
        final ids = <(String, int)>{};
        for (final file in history.files) {
          final origin = file.origin;
          if (origin != null && file.belongsTo(pair) && !file.awaitingReceipt) {
            ids.add((origin.workId, origin.rev));
          }
        }
        received = ids;
      } on PartnerLinkRefusal catch (error) {
        if (error.code != PartnerLinkCode.identityUnverified) {
          receivedUnavailable = true;
        }
      } on Object {
        receivedUnavailable = true;
      }
      if (!_current(generation)) return;
      setState(() {
        _requests = List.unmodifiable(requests);
        _received = Set.unmodifiable(received);
        _receivedUnavailable = receivedUnavailable;
        _loading = false;
      });
      if (requests.isEmpty) {
        setState(() {
          _statuses = const {};
          _error = false;
        });
        return;
      }

      try {
        final rows = await widget.readStatus(
          widget.edits,
          PartnerPhoneWorkQuery(
            pair: pair,
            workIds: [for (final item in requests) item.workId],
          ),
        );
        if (!_current(generation)) return;
        final allowed = {for (final item in requests) item.workId};
        final next = <String, PartnerPhoneWorkStatus>{};
        for (final row in rows) {
          if (allowed.contains(row.workId)) {
            next.putIfAbsent(row.workId, () => row);
          }
        }
        setState(() {
          _statuses = Map.unmodifiable(next);
          _error = false;
        });
      } on Object {
        if (!_current(generation)) return;
        setState(() => _error = true);
      }
    } finally {
      if (_current(generation)) {
        setState(() {
          _refreshing = false;
          _loading = false;
        });
      }
    }
  }

  List<_PhoneWorkRequest> _requestsFrom(WorkEditLog log) {
    final seen = <String>{};
    final rows = <_PhoneWorkRequest>[];
    for (final row in log.sent) {
      final receipt = row.receipt;
      if (row.request.kind != WorkActionKind.create ||
          receipt?.status != WorkActionStatus.applied) {
        continue;
      }
      final workId = receipt?.workId;
      if (workId == null || !seen.add(workId)) continue;
      rows.add(
        _PhoneWorkRequest(
          workId: workId,
          preview: _requestPreview(row.request.text),
        ),
      );
    }
    return rows;
  }

  List<_PhoneWorkRequest> _visibleRequests() {
    final completed = <_PhoneWorkRequest>[];
    final active = <_PhoneWorkRequest>[];
    final unresolved = <_PhoneWorkRequest>[];
    for (final request in _requests) {
      final status = _statuses[request.workId];
      if (status == null) {
        unresolved.add(request);
      } else if (status.phase == PartnerPhoneWorkPhase.completed) {
        completed.add(request);
      } else {
        active.add(request);
      }
    }
    int updatedAt(_PhoneWorkRequest item) =>
        _statuses[item.workId]?.updatedAt ?? 0;
    completed.sort((left, right) {
      final leftPending = _statuses[left.workId]?.hasPendingResult == true
          ? 0
          : 1;
      final rightPending = _statuses[right.workId]?.hasPendingResult == true
          ? 0
          : 1;
      final pending = leftPending.compareTo(rightPending);
      if (pending != 0) return pending;
      return updatedAt(right).compareTo(updatedAt(left));
    });
    active.sort((left, right) => updatedAt(right).compareTo(updatedAt(left)));
    return [
      ...completed,
      ...active,
      ...unresolved,
    ].take(5).toList(growable: false);
  }

  Future<void> _open({required bool received}) async {
    if (_busyOpening) return;
    setState(() => _busyOpening = true);
    try {
      if (received) {
        await widget.onOpenReceived();
      } else {
        await widget.onOpenAvailable();
      }
    } finally {
      if (mounted) {
        setState(() => _busyOpening = false);
        if (widget.active) await _load();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.edits.actions == null) return const SizedBox.shrink();
    if (_requests.isEmpty) {
      if (!_localError) return const SizedBox.shrink();
      return _shell(
        rows: [
          const SettingsInfoRow(label: '暂时读不到本机请求记录。', value: ''),
          _retryRow(),
        ],
      );
    }
    return _shell(
      rows: [
        if (_refreshing && !_loading)
          const SettingsInfoRow(label: '正在核对电脑进度…', value: ''),
        if (_localError)
          const SettingsInfoRow(label: '暂时读不到本机请求记录，以下是上次读到的内容。', value: ''),
        if (_error && !_localError)
          SettingsInfoRow(
            label: _statuses.isNotEmpty
                ? '暂时连不上电脑，以下是上次读到的进度。'
                : '暂时连不上电脑，未能核对这几件交办的进度。',
            value: '',
          ),
        if (_receivedUnavailable)
          const SettingsInfoRow(label: '本机接收记录暂时读不到，暂时不能确认哪些成品已接收。', value: ''),
        for (final request in _visibleRequests()) _row(request),
        if (_error || _localError || _receivedUnavailable) _retryRow(),
      ],
    );
  }

  Widget _shell({required List<Widget> rows}) => SettingsCard(
    key: const ValueKey('partner.work.followup'),
    title: '我发起的交办',
    rows: rows,
    footnote: '在电脑上选择「发送到手机」后，可在这里接收成品。',
  );

  Widget _retryRow() => SettingsRow(
    rowKey: const ValueKey('partner.work.followup.retry'),
    icon: AppIcons.refresh,
    title: '重新核对',
    onTap: _busyOpening || !widget.active
        ? null
        : () {
            unawaited(_load());
          },
  );

  Widget _row(_PhoneWorkRequest request) {
    final status = _statuses[request.workId];
    if (status == null) {
      return SettingsRow(
        rowKey: ValueKey('partner.work.followup.${request.workId}'),
        icon: AppIcons.clock,
        title: request.preview,
        subtitle: _error ? '暂时未能核对电脑进度' : '电脑没有返回这件交办的状态',
        onTap: null,
        showChevron: false,
      );
    }
    final title = status.title.trim().isEmpty
        ? request.preview
        : status.title.trim();
    if (status.phase == PartnerPhoneWorkPhase.active) {
      final progress = status.status.trim().isEmpty
          ? '电脑正在办理'
          : status.status.trim();
      return SettingsRow(
        rowKey: ValueKey('partner.work.followup.${request.workId}'),
        icon: AppIcons.clock,
        title: title,
        subtitle: progress,
        onTap: null,
        showChevron: false,
      );
    }

    final pending = status.hasPendingResult;
    final received =
        !pending &&
        !_receivedUnavailable &&
        _received.contains((request.workId, status.rev));
    final subtitle = pending
        ? '成品待接收'
        : received
        ? '成品已接收'
        : _receivedUnavailable
        ? '电脑已完成，本机接收记录未核实'
        : '电脑已完成';
    final value = pending
        ? '去接收'
        : received
        ? '查看'
        : null;
    final onTap = pending
        ? (_busyOpening ? null : () => _open(received: false))
        : received
        ? (_busyOpening ? null : () => _open(received: true))
        : null;
    return SettingsRow(
      rowKey: ValueKey('partner.work.followup.${request.workId}'),
      icon: pending
          ? AppIcons.download
          : received
          ? AppIcons.fileDoc
          : AppIcons.history,
      title: title,
      subtitle: subtitle,
      value: value,
      onTap: onTap,
      showChevron: onTap != null,
    );
  }
}

String _requestPreview(String? text) {
  final collapsed = (text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.isEmpty) return '未命名交办';
  final runes = collapsed.runes.toList(growable: false);
  if (runes.length <= 48) return collapsed;
  return '${String.fromCharCodes(runes.take(48))}…';
}
