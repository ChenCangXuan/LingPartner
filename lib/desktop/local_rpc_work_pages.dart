import 'dart:convert';
import 'dart:typed_data';

import 'local_rpc_connection.dart';
import 'local_rpc_types.dart';
import 'local_rpc_work.dart';
import 'windows_named_pipe.dart';

// 预留合法的最长调用号、响应外层和翻页位置。其余按 JSON 的 UTF-8 字节计。
const workPageBudget = WindowsNamedPipe.maxBytes - 256;

typedef _PendingDetail = ({
  LocalRpcIdentity caller,
  String workId,
  int version,
  Uint8List bytes,
  int offset,
});

/// 只在去重后仍超限时保留同一次读取的内容。续读绑定原窗口和原交办，
/// 不从数据库的下一版拼接正文。最多保留四次未完成的读取。
final class WorkDetailPages {
  final _pending = <int, _PendingDetail>{};
  int _cursor = 0;

  void clear() => _pending.clear();

  RpcValues first(
    LocalRpcIdentity caller,
    RpcValues detail, {
    required bool paged,
  }) {
    final versions = detail['versions'] as List;
    if (versions.length <= 256 &&
        utf8.encode(jsonEncode(detail)).length <= workPageBudget) {
      return detail;
    }
    final compact = <String, Object?>{
      ...detail,
      'requirementItems': [
        for (final part
            in (detail['requirementItems'] as List).cast<RpcValues>())
          if (part['text'] == detail['text'])
            {'id': part['id'], 'state': part['state'], 'sameText': true}
          else
            part,
      ],
    };
    validateWorkDetail(compact, complete: true);
    final bytes = utf8.encode(jsonEncode(compact));
    if (versions.length <= 256 && bytes.length <= workPageBudget) {
      return compact;
    }
    if (!paged) return detail;
    if (bytes.length > maxWorkDetailBytes) throw LocalRpcError.tooLarge;
    return _page((
      caller: caller,
      workId: compact['workId'] as String,
      version: compact['version'] as int,
      bytes: bytes,
      offset: 0,
    ));
  }

  RpcValues next(LocalRpcIdentity caller, String workId, int cursor) {
    final page = _pending[cursor];
    if (page == null ||
        !identical(page.caller, caller) ||
        page.workId != workId) {
      throw LocalRpcError.conflict;
    }
    _pending.remove(cursor);
    return _page(page);
  }

  RpcValues _page(_PendingDetail page) {
    final (:caller, :workId, :version, :bytes, :offset) = page;
    final end = (offset + workChunkBytes).clamp(0, bytes.length);
    if (end < bytes.length) {
      if (_pending.length >= 4) _pending.remove(_pending.keys.first);
      _pending[++_cursor] = (
        caller: caller,
        workId: workId,
        version: version,
        bytes: bytes,
        offset: end,
      );
    }
    return {
      'workId': workId,
      'version': version,
      'offset': offset,
      'chunkBase64': base64Encode(Uint8List.sublistView(bytes, offset, end)),
      if (end < bytes.length) 'cursor': _cursor,
    };
  }
}
