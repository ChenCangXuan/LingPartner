import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../discussion/desktop_discussion.dart';
import '../local_rpc.dart';
import 'desktop_results_files.dart';

/// 一页对应一件工作。窗口只取本机用户可见的显示字段，不拼接模型上下文。
final class DesktopDiscussionClient extends ChangeNotifier {
  DesktopDiscussionClient(this.workId, this._request);

  final String workId;
  final Future<RpcValues> Function(String, RpcValues) _request;
  List<DesktopDiscussionMessage> messages = const [];
  Map<String, String> materials = const {};
  String? notice;
  int? _version;
  int? _cursor;
  bool get ready => _version != null && !_disposed;
  bool get hasEarlier => _cursor != null;
  bool pending = false;
  bool _disposed = false;
  int _epoch = 0;
  Timer? _poll;

  Future<void> refresh() => _read(null);

  Future<void> earlier() async {
    if (_cursor != null) await _read(_cursor);
  }

  Future<void> _read(int? cursor, {String? rejected}) async {
    if (_disposed) return;
    _poll?.cancel();
    final epoch = ++_epoch;
    try {
      final page = await _request('discussion.read', {
        'workId': workId,
        'cursor': ?cursor,
      });
      if (_disposed || epoch != _epoch) return;
      if (page['workId'] != workId) throw LocalRpcError.invalidResult;
      final batch = <DesktopDiscussionMessage>[];
      String? issue;
      for (final row in (page['items'] as List).cast<RpcValues>()) {
        if (row['workId'] != workId) throw LocalRpcError.invalidResult;
        final mode = DesktopDiscussionMode.values.byName(row['mode'] as String);
        final peer = row['peerId'] as String?;
        if ((mode == DesktopDiscussionMode.group) != (peer == null)) {
          throw LocalRpcError.invalidResult;
        }
        batch.add((
          workId: workId,
          mode: mode,
          peerId: peer,
          author: row['author'] as String,
          text: row['text'] as String,
          mine: row['mine'] as bool,
        ));
        if (row['mine'] == true) issue = row['error'] as String?;
      }
      if (cursor == null) {
        _version = page['version'] as int;
        notice = rejected ?? issue;
      }
      _cursor = page['cursor'] as int?;
      pending = page['pending'] as bool;
      messages = List.unmodifiable([...batch, if (cursor != null) ...messages]);
      if (pending) _poll = Timer(const Duration(milliseconds: 800), refresh);
    } on Object {
      if (_disposed || epoch != _epoch) return;
      notice = '暂时无法读取讨论，请刷新。';
    }
    notifyListeners();
  }

  /// 成果可用时由窗口调用。仅显示能通过现有预览读取的材料，默认均未勾选。
  Future<void> loadMaterials() async {
    if (_disposed) return;
    try {
      final files = await DesktopResultFile.list(workId, _request);
      if (_disposed) return;
      materials = Map.unmodifiable({
        for (final file in files)
          if (file.previewable) file.id: file.name,
      });
    } on Object {
      if (_disposed) return;
      materials = const {};
      notice = '暂时无法读取材料，请刷新。';
    }
    notifyListeners();
  }

  /// 只等待本机受理。传输中断时用相同操作号核对一次，未知结果交给草稿提示。
  Future<bool> send(DesktopDiscussionRequest q) async {
    if (!ready || q.workId != workId) return false;
    final operation = const Uuid().v4();
    String? rejected;
    final params = <String, Object?>{
      'workId': workId,
      'operationId': operation,
      'expectedVersion': _version,
      'mode': q.mode.name,
      'memberIds': q.memberIds,
      'recipientIds': q.recipientIds,
      'text': q.text,
      'topic': q.topic,
      'materialIds': q.materialIds,
    };
    try {
      RpcValues receipt;
      try {
        receipt = await _request('discussion.send', params);
      } on LocalRpcError catch (error) {
        if (error != LocalRpcError.timeout &&
            error != LocalRpcError.disconnected) {
          rethrow;
        }
        if (_disposed) rethrow;
        receipt = await _request('discussion.send', params);
      }
      if (receipt['operationId'] != operation || receipt['accepted'] != true) {
        throw LocalRpcError.invalidResult;
      }
      return true;
    } on LocalRpcError catch (error) {
      rejected = switch (error) {
        LocalRpcError.denied =>
          q.mode == DesktopDiscussionMode.group
              ? '请确认工作可讨论，且已选中在任主办人。也可切换到群内定向。'
              : '请确认工作可讨论，且收件人仍在任。',
        LocalRpcError.conflict => '这件事有变化，请核对后再发。',
        LocalRpcError.busy => '正在处理其他提问，请稍后再发。',
        LocalRpcError.invalidParams ||
        LocalRpcError.tooLarge => '请检查收件范围、消息长度和所选材料。',
        _ => null,
      };
      if (rejected == null) rethrow;
      return false;
    } finally {
      if (!_disposed) unawaited(_read(null, rejected: rejected));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    super.dispose();
  }
}
