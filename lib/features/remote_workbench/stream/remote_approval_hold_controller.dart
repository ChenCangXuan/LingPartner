/// 审批卡 800ms 稳定窗口控制器与绑定 `eventId` 的撤卡说明模型。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show VoidCallback, immutable;

/// 审批被电脑端处理或失效后的撤卡说明（主键绑定 `eventId`，杜绝多条撤卡碰撞）。
@immutable
class RemoteRevokedNotice {
  const RemoteRevokedNotice({required this.eventId, required this.text});

  final String eventId;
  final String text;

  @override
  bool operator ==(Object other) =>
      other is RemoteRevokedNotice &&
      other.eventId == eventId &&
      other.text == text;

  @override
  int get hashCode => Object.hash(eventId, text);
}

/// 审批卡的 800ms 稳定窗口：卡片一出现就立刻显示，但在 800ms 内不因状态抖动消失；
/// 真正撤下时留一条绑定 `eventId` 的说明，不让动作凭空不见。
class RemoteApprovalHoldController {
  RemoteApprovalHoldController({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static const Duration holdWindow = Duration(milliseconds: 800);

  final DateTime Function() _clock;
  final Map<String, ApprovalRequest> _held = <String, ApprovalRequest>{};
  final Map<String, DateTime> _shownAt = <String, DateTime>{};
  final Set<String> _decided = <String>{};
  Set<String> _live = <String>{};
  final List<RemoteRevokedNotice> _revoked = <RemoteRevokedNotice>[];
  Timer? _timer;

  bool get hasTimer => _timer != null;

  List<ApprovalRequest> project(Iterable<ApprovalRequest> liveRequests) {
    final Map<String, ApprovalRequest> live = <String, ApprovalRequest>{
      for (final ApprovalRequest req in liveRequests) req.eventId: req,
    };
    final DateTime now = _clock();
    for (final MapEntry<String, ApprovalRequest> entry in live.entries) {
      _shownAt.putIfAbsent(entry.key, () => now);
      _held[entry.key] = entry.value;
      _decided.remove(entry.key);
    }
    _live = live.keys.toSet();
    for (final String id in _shownAt.keys.toList(growable: false)) {
      if (_live.contains(id)) continue;
      final Duration shown = now.difference(_shownAt[id]!);
      if (_decided.contains(id) || shown >= holdWindow) {
        _shownAt.remove(id);
        _held.remove(id);
        _decided.remove(id);
        _revoked.add(
          RemoteRevokedNotice(
            eventId: id,
            text: '这条审批已在电脑端处理或失效',
          ),
        );
      }
    }
    return <ApprovalRequest>[
      ...live.values,
      for (final MapEntry<String, ApprovalRequest> entry in _held.entries)
        if (!_live.contains(entry.key)) entry.value,
    ];
  }

  void armTimer(VoidCallback onElapsed) {
    final DateTime now = _clock();
    Duration? remaining;
    for (final MapEntry<String, DateTime> entry in _shownAt.entries) {
      if (_live.contains(entry.key)) continue;
      final Duration left = holdWindow - now.difference(entry.value);
      if (left <= Duration.zero) continue;
      if (remaining == null || left < remaining) remaining = left;
    }
    _timer?.cancel();
    if (remaining == null) {
      _timer = null;
      return;
    }
    _timer = Timer(remaining, () {
      _timer = null;
      onElapsed();
    });
  }

  void markDecided(String eventId) {
    _decided.add(eventId);
  }

  List<RemoteRevokedNotice> takeRevokedNotices() {
    if (_revoked.isEmpty) return const <RemoteRevokedNotice>[];
    final List<RemoteRevokedNotice> out = List<RemoteRevokedNotice>.of(_revoked);
    _revoked.clear();
    return out;
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
