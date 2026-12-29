// SPDX-FileCopyrightText: 2026 DSH Remote contributors
// SPDX-License-Identifier: MIT
// DSHPartner 自有协议层（Wave A4）：加密前分片层优先级调度与底层缓冲水位门控。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../util/bytes.dart';

/// 加密前分片发送优先级：前景交互严格抢占后台批量传输。
enum SecureSendPriority {
  foreground,
  background,
}

/// 底层数据通道未发送缓冲高水位上限（128 KiB，契约 07 §7.6.8）。
///
/// 低于此水位才从优先级队列取下一分片进行 Noise 加密与发送，
/// 避免底层已积压字节令优先级调度失效，同时严格保持 Noise nonce 连续递增。
const int secureBufferedAmountHighWaterBytes = 128 * 1024;

/// 后台批量/预热/文件传输类顶层 RPC 方法集合。
const Set<String> _backgroundTopLevelMethods = <String>{
  'workspace.upload.chunk',
  'workspace.upload.chunk.binary',
  'harness.remote.transfer.chunk',
  'harness.remote.transfer.read',
  'partner.file.streamChunk',
  'partner.archive.readEntry',
};

/// 经 `harness.remote.call` 转发的后台大载荷端点集合。
const Set<String> _backgroundGatewayEndpoints = <String>{
  'workspaceFiles/readBytes',
  'workspaceFiles/read',
  'workspaceFiles/readAll',
  'officeToPdf/render',
};

/// 按顶层 RPC 方法名与参数自动归类发送优先级。
///
/// 发消息（`session/prompt`）、权限审批（`$events/result`）、提问作答（`userQuestions/answer`）、
/// 单帧直取（`partner.session.readRawEvent`）与控制面建流/探测恒为前景优先；
/// 文件分块、传输分片与后台读文件归入后台队列，在任意分片边界让位给前景帧。
SecureSendPriority classifyRpcPriority(String method, Object? params) {
  if (_backgroundTopLevelMethods.contains(method)) {
    return SecureSendPriority.background;
  }
  if (method == 'harness.remote.call') {
    final endpoint = asString(asMap(params)?['endpoint']);
    if (endpoint != null && _backgroundGatewayEndpoints.contains(endpoint)) {
      return SecureSendPriority.background;
    }
  }
  return SecureSendPriority.foreground;
}

class _QueuedSendItem {
  _QueuedSendItem({
    required this.message,
    required this.priority,
    required this.canSend,
    required this.completer,
  });

  final Uint8List message;
  final SecureSendPriority priority;
  final bool Function()? canSend;
  final Completer<void> completer;

  List<Uint8List>? fragments;
  int nextIndex = 0;

  bool get started => fragments != null;
  bool get hasMore => fragments != null && nextIndex < fragments!.length;
}

/// 加密前分片级优先级调度器。
///
/// 1. 明文切片（48 KiB DSHF 分片）发生在 Noise 加密之前；
/// 2. 每次取片前检查底层通道 `bufferedAmount <= highWaterBytes`（默认 128 KiB）；
/// 3. 每次取片严格先看前景队列、再看后台队列，即使某条后台大消息已发出一部分分片，
///    新到达的前景消息仍会在下一片立即插队发送，并在发送当刻由调用方顺序加密赋予连续 nonce。
class FragmentPriorityScheduler {
  FragmentPriorityScheduler({
    required this.encodeFragments,
    required this.sendFragment,
    required this.readBufferedAmount,
    required this.waitForLowWater,
    this.highWaterBytes = secureBufferedAmountHighWaterBytes,
  });

  final List<Uint8List> Function(Uint8List message) encodeFragments;
  final Future<void> Function(Uint8List fragment) sendFragment;
  final int Function() readBufferedAmount;
  final Future<void> Function(int maxBytes) waitForLowWater;
  final int highWaterBytes;

  final Queue<_QueuedSendItem> _foreground = Queue<_QueuedSendItem>();
  final Queue<_QueuedSendItem> _background = Queue<_QueuedSendItem>();
  bool _pumping = false;
  bool _closed = false;
  Object? _closeError;

  int get foregroundQueued => _foreground.length;
  int get backgroundQueued => _background.length;

  Future<void> enqueue(
    Uint8List message, {
    SecureSendPriority priority = SecureSendPriority.foreground,
    bool Function()? canSend,
  }) {
    if (_closed) {
      return Future<void>.error(
        _closeError ?? StateError('FragmentPriorityScheduler is closed.'),
      );
    }
    final completer = Completer<void>();
    final item = _QueuedSendItem(
      message: message,
      priority: priority,
      canSend: canSend,
      completer: completer,
    );
    if (priority == SecureSendPriority.foreground) {
      _foreground.addLast(item);
    } else {
      _background.addLast(item);
    }
    if (!_pumping) {
      _pumping = true;
      unawaited(_pump());
    }
    return completer.future;
  }

  /// 关闭调度器并让所有尚未发完的排队条目失败。
  void failAll(Object error) {
    if (_closed) return;
    _closed = true;
    _closeError = error;
    for (final queue in <Queue<_QueuedSendItem>>[_foreground, _background]) {
      while (queue.isNotEmpty) {
        final item = queue.removeFirst();
        if (!item.completer.isCompleted) {
          item.completer.completeError(error);
        }
      }
    }
  }

  Future<void> _pump() async {
    try {
      while (!_closed) {
        final item = _peekNextReady();
        if (item == null) break;

        // 底层缓冲超过 128 KiB 水位时先让步等待回落，再重新挑选最高优先级分片，
        // 确保等待期间到达的前景帧能第一时间抢占后台帧。
        if (readBufferedAmount() > highWaterBytes) {
          await waitForLowWater(highWaterBytes);
          if (_closed) break;
          continue;
        }

        final selected = _peekNextReady();
        if (selected == null) break;

        if (!selected.started) {
          if (selected.canSend?.call() == false) {
            _removeItem(selected);
            if (!selected.completer.isCompleted) selected.completer.complete();
            continue;
          }
          try {
            selected.fragments = encodeFragments(selected.message);
          } on Object catch (error) {
            _removeItem(selected);
            if (!selected.completer.isCompleted) {
              selected.completer.completeError(error);
            }
            continue;
          }
          if (selected.fragments!.isEmpty) {
            _removeItem(selected);
            if (!selected.completer.isCompleted) selected.completer.complete();
            continue;
          }
        }

        final fragment = selected.fragments![selected.nextIndex++];
        final bool isLast = !selected.hasMore;
        if (isLast) {
          _removeItem(selected);
        }

        try {
          await sendFragment(fragment);
        } on Object catch (error) {
          if (!selected.completer.isCompleted) {
            selected.completer.completeError(error);
          }
          failAll(error);
          break;
        }

        if (isLast && !selected.completer.isCompleted) {
          selected.completer.complete();
        }
      }
    } finally {
      _pumping = false;
      if (!_closed && (_foreground.isNotEmpty || _background.isNotEmpty)) {
        _pumping = true;
        unawaited(_pump());
      }
    }
  }

  _QueuedSendItem? _peekNextReady() {
    if (_foreground.isNotEmpty) return _foreground.first;
    if (_background.isNotEmpty) return _background.first;
    return null;
  }

  void _removeItem(_QueuedSendItem item) {
    if (item.priority == SecureSendPriority.foreground) {
      if (_foreground.isNotEmpty && identical(_foreground.first, item)) {
        _foreground.removeFirst();
      } else {
        _foreground.remove(item);
      }
    } else {
      if (_background.isNotEmpty && identical(_background.first, item)) {
        _background.removeFirst();
      } else {
        _background.remove(item);
      }
    }
  }
}
