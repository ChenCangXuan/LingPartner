import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../router/model_client.dart' show ModelCancellation;
import '../desktop_work_rpc.dart';
import '../local_rpc.dart';
import '../windows_storage_host.dart';
import 'desktop_delivery.dart';
import 'desktop_documents.dart';
import 'desktop_manuscript_review.dart';
import 'desktop_selected_delivery_files.dart';

/// 本机窗口主动选取的成品。工具输出、会话标识和原件路径均不参与交付。
final class DesktopSelectedDelivery {
  DesktopSelectedDelivery({
    required Directory root,
    required this._delivery,
    required this._work,
    this.reviewer,
  }) : _root = root.absolute;

  final Directory _root;
  final DesktopDelivery _delivery;
  final DesktopWork _work;
  final DesktopManuscriptReview? reviewer;
  final _pending = <String, _Batch>{};

  void dispose() {
    for (final batch in _pending.values) {
      batch.dispose();
    }
    _pending.clear();
  }

  static final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.user != _work.user || caller.channel != _work.channel) {
      throw LocalRpcError.denied;
    }
    final fields = switch (method) {
      'selected.begin' => 4,
      'selected.chunk' => 6,
      'selected.adopt' ||
      'selected.cancel' ||
      'selected.review' ||
      'selected.opinion' => 3,
      _ => throw LocalRpcError.forbidden,
    };
    final op = params['operationId'];
    final workId = params['workId'];
    final version = params['expectedVersion'];
    if (params.length != fields ||
        op is! String ||
        !_id.hasMatch(op) ||
        workId is! String ||
        !_id.hasMatch(workId) ||
        version is! int ||
        version < 1) {
      throw LocalRpcError.invalidParams;
    }
    final window =
        '${caller.scope}/${caller.serverPid}/${caller.clientId}/${caller.clientPid}';
    final receipt = <String, Object?>{
      'operationId': op,
      'receiptId': op,
      'version': version,
    };
    try {
      if (method == 'selected.begin') {
        final detail = await _work.handle(caller, 'work.read', {
          'workId': workId,
        });
        if (detail['version'] != version ||
            await _delivery.captureVersion(workId) != version) {
          throw LocalRpcError.conflict;
        }
        final files = DesktopSelectedFile.parse(
          params['files'],
          detail['text'] as String,
        );
        final rev = detail['rev'] as int;
        final next = _Batch(op, workId, version, rev, files);
        _pending[window]?.dispose();
        _pending[window] = next;
        next.expiry = Timer(
          const Duration(minutes: 5),
          () => _pending.remove(window)?.dispose(),
        );
        return {...receipt, 'rev': rev, 'count': files.length};
      }

      final batch = _pending[window];
      if (batch == null ||
          batch.id != op ||
          batch.workId != workId ||
          batch.version != version) {
        throw LocalRpcError.conflict;
      }
      if (method == 'selected.chunk') {
        final offset = batch.append(params);
        return {...receipt, 'index': params['index'], 'offset': offset};
      }
      if (method == 'selected.review' || method == 'selected.opinion') {
        if (!batch.complete ||
            await _delivery.captureVersion(workId) != version ||
            !identical(_pending[window], batch)) {
          throw LocalRpcError.conflict;
        }
        if (method == 'selected.review' && batch.cancel == null) {
          final reader = reviewer;
          if (reader == null) throw LocalRpcError.unavailable;
          final detail = await _work.handle(caller, 'work.read', {
            'workId': workId,
          });
          if (detail['version'] != version ||
              detail['rev'] != batch.revision ||
              !identical(_pending[window], batch) ||
              batch.cancel != null) {
            throw LocalRpcError.conflict;
          }
          // The local transport has a short deadline. Start exactly once,
          // return immediately, and keep the opinion local to this window.
          unawaited(batch.review(reader, detail['text'] as String));
        }
        if (batch.cancel == null) throw LocalRpcError.conflict;
        return {
          ...receipt,
          'rev': batch.revision,
          'state': batch.issue != null
              ? 'failed'
              : batch.opinion != null
              ? 'ready'
              : 'pending',
          'opinion': ?batch.opinion,
          'issue': ?batch.issue,
        };
      }
      // A review batch is read-only. Adoption reopens and verifies the files
      // in a separate, explicitly confirmed operation.
      if (method == 'selected.adopt' &&
          (!batch.complete || batch.cancel != null)) {
        throw LocalRpcError.conflict;
      }
      _pending.remove(window);
      batch.dispose();
      if (method == 'selected.cancel') return receipt;
      if (await _delivery.captureVersion(workId) != version) {
        throw LocalRpcError.conflict;
      }
      await _deliver(batch);
      final detail = await _work.handle(caller, 'work.read', {
        'workId': workId,
      });
      if (detail['rev'] != batch.revision || detail['stage'] != 'done') {
        throw LocalRpcError.conflict;
      }
      return {
        ...receipt,
        'version': detail['version'],
        'rev': batch.revision,
        'count': batch.files.length,
      };
    } on DesktopSelectionIssue {
      throw LocalRpcError.invalidParams;
    } on FormatException {
      throw LocalRpcError.invalidParams;
    } on StateError {
      throw LocalRpcError.conflict;
    } on FileSystemException {
      throw LocalRpcError.failed;
    }
  }

  // 只有采纳时才在私有导出目录写入本批字节。DesktopDelivery 随后归档
  // 并核对整组原件，预览、另存、手机分享沿用同一份已核对清单。
  Future<void> _deliver(_Batch batch) async {
    await _directory(_root);
    final exports = Directory(p.join(_root.path, 'exports'));
    if (await FileSystemEntity.type(exports.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      await exports.create();
    }
    await _directory(exports);
    final folder = await exports.createTemp('selected-');
    final files = <File>[];
    try {
      for (final (index, info) in batch.files.indexed) {
        await _directory(folder);
        final file = File(p.join(folder.path, info.name));
        await file.create(exclusive: true);
        files.add(file);
        await file.writeAsBytes(
          batch.bytes[index],
          mode: FileMode.append,
          flush: true,
        );
        if (info.previewable) {
          final text = await DesktopDocuments.read(file);
          if (text.trim().isEmpty) throw LocalRpcError.invalidParams;
        }
      }
      for (final (index, file) in files.indexed) {
        if ((await sha256.bind(file.openRead()).single).toString() !=
            batch.files[index].digest) {
          throw LocalRpcError.conflict;
        }
      }
      try {
        await _delivery.deliver(
          workId: batch.workId,
          expectedVersion: batch.version,
          attemptId: 'selected/${batch.id}',
          adopted: true,
          files: files,
          summary: '用户采纳的 ${files.length} 份本机成品',
        );
      } finally {
        _work.onMutation?.call(batch.workId);
        _work.notifyChanged(batch.workId);
      }
    } finally {
      try {
        await _directory(folder);
        for (final file in files) {
          await file.delete();
        }
        await folder.delete();
      } on FileSystemException {
        // 不递归清理，不因临时副本被占用而改变真实交付结果。
      }
    }
  }

  static Future<void> _directory(Directory dir) async {
    if (await FileSystemEntity.type(dir.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        !p.equals(dir.path, await dir.resolveSymbolicLinks())) {
      throw const FileSystemException();
    }
    if (Platform.isWindows) WindowsStorageHost().checkChild(dir);
  }
}

final class _Batch {
  _Batch(this.id, this.workId, this.version, this.revision, this.files);
  final String id, workId;
  final int version, revision;
  final List<DesktopSelectedFile> files;
  late final Timer expiry;
  final bytes = <Uint8List>[];
  final _current = BytesBuilder(copy: false);

  bool get complete => bytes.length == files.length;
  ModelCancellation? cancel;
  String? opinion, issue;

  Future<void> review(
    DesktopManuscriptReview reader,
    String requirement,
  ) async {
    final token = cancel = ModelCancellation();
    try {
      final result = await reader
          .review(
            requirement: requirement,
            files: files,
            bytes: bytes,
            cancellation: token,
          )
          .timeout(const Duration(seconds: 90));
      if (!token.isCancelled) opinion = result;
    } on DesktopReviewFailure catch (error) {
      issue = error.message;
    } on TimeoutException {
      token.cancel();
      issue = '复核等待时间过长，请稍后重试。';
    } on Object {
      issue = '暂时无法复核所选文稿，请稍后重试。';
    }
  }

  void dispose() {
    expiry.cancel();
    cancel?.cancel();
  }

  int append(RpcValues params) {
    final index = params['index'];
    final offset = params['offset'];
    final data = params['data'];
    if (index is! int ||
        offset is! int ||
        data is! String ||
        data.isEmpty ||
        data.length > 43692) {
      throw LocalRpcError.invalidParams;
    }
    if (complete || index != bytes.length || offset != _current.length) {
      throw LocalRpcError.conflict;
    }
    final info = files[index];
    final chunk = base64Decode(data);
    final next = offset + chunk.length;
    if (chunk.isEmpty ||
        chunk.length > desktopSelectedChunkSize ||
        next > info.size) {
      throw LocalRpcError.invalidParams;
    }
    _current.add(chunk);
    if (next == info.size) {
      final content = _current.takeBytes();
      if (sha256.convert(content).toString() != info.digest) {
        throw LocalRpcError.conflict;
      }
      bytes.add(content);
    }
    return next;
  }
}
