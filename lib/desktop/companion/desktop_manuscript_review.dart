import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../router/model_client.dart';
import 'desktop_documents.dart';
import 'desktop_selected_delivery_files.dart';

const _assetPath = 'assets/prompts_src/business/desktop_manuscript_review.yaml';
const _maxFiles = 8;
const _maxTotalBytes = 24 * 1024;
const _extensions = <String>{'.md', '.markdown', '.txt'};

const _cancelledMessage = '复核已取消。';
const _unavailableMessage = '模型服务暂时不可用，请稍后重试。';
const _notConfiguredMessage = '请先在设置中连接对话模型。';
const _emptyRequirementMessage = '还缺少本版要求，请重新打开事项。';
const _invalidInputMessage =
    '只能复核 1 到 8 份非空的 UTF-8 .md、.markdown 或 .txt 文稿，合计不超过 24 KiB。';
const _changedInputMessage = '所选文稿与本人选中的条目不一致，请重新选择。';
const _invalidNameMessage = '所选文稿的文件名无效，请重新选择。';
const _duplicateNameMessage = '所选文稿不能重名，请重新选择。';
const _invalidTextMessage = '所选文稿不是可读取的 UTF-8 文本，请重新选择。';
const _invalidRulesMessage = '无法加载复核规则，请检查安装文件。';
const _emptyReplyMessage = '没有收到复核意见，请稍后重试。';
const _incompleteReplyMessage = '没有收到完整的复核意见，请稍后重试。';
const _toolReplyMessage = '复核模型返回了工具调用，已拒绝此次意见。';
const _tooLongMessage = '本版要求或文稿太长，请精简后再试。';

final class DesktopReviewFailure implements Exception {
  const DesktopReviewFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

final class _ReviewCancelled implements Exception {
  const _ReviewCancelled();
}

final class DesktopManuscriptReview {
  const DesktopManuscriptReview({required this.client, required this.assets});

  final Future<RouterModelClient?> Function() client;
  final Future<String> Function(String) assets;

  Future<String> review({
    required String requirement,
    required List<DesktopSelectedFile> files,
    required List<Uint8List> bytes,
    required ModelCancellation cancellation,
  }) async {
    try {
      return await _run(
        requirement: requirement,
        files: files,
        bytes: bytes,
        cancellation: cancellation,
      );
    } on _ReviewCancelled {
      throw const DesktopReviewFailure(_cancelledMessage);
    }
  }

  Future<String> _run({
    required String requirement,
    required List<DesktopSelectedFile> files,
    required List<Uint8List> bytes,
    required ModelCancellation cancellation,
  }) async {
    _ensureActive(cancellation);
    if (requirement.trim().isEmpty) {
      throw const DesktopReviewFailure(_emptyRequirementMessage);
    }
    final prepared = _prepare(files, bytes);
    final texts = <String>[];
    for (final item in prepared) {
      _ensureActive(cancellation);
      final String text;
      try {
        text = await DesktopDocuments.readVerifiedLocal(
          item.bytes,
          path: item.file.name,
        );
      } catch (_) {
        throw const DesktopReviewFailure(_invalidTextMessage);
      }
      _ensureActive(cancellation);
      if (text.trim().isEmpty) {
        throw const DesktopReviewFailure(_invalidInputMessage);
      }
      texts.add(text);
    }

    final model = await _resolveClient(cancellation);
    final instructions = await _loadInstructions(cancellation);
    if (model == null) {
      throw const DesktopReviewFailure(_notConfiguredMessage);
    }
    _ensureActive(cancellation);

    final request = ModelRequest(
      tools: const <Map<String, Object?>>[],
      cancellation: cancellation,
      messages: [
        ModelMessage.system(instructions),
        ModelMessage.user(
          jsonEncode({
            'requirement': requirement,
            'files': [
              for (var index = 0; index < prepared.length; index++)
                {'name': prepared[index].file.name, 'text': texts[index]},
            ],
          }),
        ),
      ],
    );
    final ModelResponse response;
    try {
      response = await _waitFor(model.complete(request), cancellation);
    } on _ReviewCancelled {
      rethrow;
    } on ModelException catch (error) {
      throw _modelFailure(error);
    } catch (_) {
      throw const DesktopReviewFailure(_unavailableMessage);
    }
    _ensureActive(cancellation);
    return _readOpinion(response);
  }

  Future<RouterModelClient?> _resolveClient(
    ModelCancellation cancellation,
  ) async {
    try {
      final model = await _waitFor(
        Future<RouterModelClient?>.sync(client),
        cancellation,
      );
      _ensureActive(cancellation);
      return model;
    } on _ReviewCancelled {
      rethrow;
    } on ModelException catch (error) {
      throw _modelFailure(error);
    } catch (_) {
      throw const DesktopReviewFailure(_unavailableMessage);
    }
  }

  Future<String> _loadInstructions(ModelCancellation cancellation) async {
    try {
      final source = await _waitFor(assets(_assetPath), cancellation);
      _ensureActive(cancellation);
      final yaml = loadYaml(source);
      final content = yaml is YamlMap ? yaml['content'] : null;
      if (content is String && content.trim().isNotEmpty) return content;
    } on _ReviewCancelled {
      rethrow;
    } catch (_) {}
    throw const DesktopReviewFailure(_invalidRulesMessage);
  }

  static List<({DesktopSelectedFile file, Uint8List bytes})> _prepare(
    List<DesktopSelectedFile> files,
    List<Uint8List> bytes,
  ) {
    if (files.isEmpty ||
        files.length > _maxFiles ||
        files.length != bytes.length) {
      throw const DesktopReviewFailure(_invalidInputMessage);
    }
    final names = <String>{};
    final prepared = <({DesktopSelectedFile file, Uint8List bytes})>[];
    var total = 0;
    for (var index = 0; index < files.length; index++) {
      final file = files[index];
      final raw = bytes[index];
      if (!_validName(file.name)) {
        throw const DesktopReviewFailure(_invalidNameMessage);
      }
      if (!_extensions.contains(p.extension(file.name).toLowerCase()) ||
          file.size < 1 ||
          raw.isEmpty) {
        throw const DesktopReviewFailure(_invalidInputMessage);
      }
      if (!names.add(file.name.toLowerCase())) {
        throw const DesktopReviewFailure(_duplicateNameMessage);
      }
      if (file.size != raw.length) {
        throw const DesktopReviewFailure(_changedInputMessage);
      }
      total += raw.length;
      if (total > _maxTotalBytes) {
        throw const DesktopReviewFailure(_invalidInputMessage);
      }
      if (file.digest != sha256.convert(raw).toString()) {
        throw const DesktopReviewFailure(_changedInputMessage);
      }
      prepared.add((file: file, bytes: Uint8List.fromList(raw)));
    }
    return prepared;
  }

  static String _readOpinion(ModelResponse response) {
    if (response.wantsTools) {
      throw const DesktopReviewFailure(_toolReplyMessage);
    }
    if (response.interrupted ||
        (response.finishReason != null && response.finishReason != 'stop')) {
      throw const DesktopReviewFailure(_incompleteReplyMessage);
    }
    final text = response.content.trim();
    if (text.isEmpty) {
      throw const DesktopReviewFailure(_emptyReplyMessage);
    }
    if (text.contains('\x00') || utf8.encode(text).length > 12288) {
      throw const DesktopReviewFailure(_incompleteReplyMessage);
    }
    return text;
  }

  static DesktopReviewFailure _modelFailure(ModelException error) {
    if (error.isContextOverflow) {
      return const DesktopReviewFailure(_tooLongMessage);
    }
    return DesktopReviewFailure(switch (error.code) {
      ModelErrorCode.notConfigured => _notConfiguredMessage,
      ModelErrorCode.unauthorized => '模型服务未接受凭据，请检查模型设置。',
      ModelErrorCode.rateLimited => '模型服务暂时繁忙，请稍后再试。',
      ModelErrorCode.cancelled => _cancelledMessage,
      _ => _unavailableMessage,
    });
  }

  static bool _validName(String name) {
    if (name.isEmpty || name.trim() != name) return false;
    if (p.isAbsolute(name) || p.basename(name) != name) return false;
    if (name.contains('/') ||
        name.contains('\\') ||
        RegExp(r'^[A-Za-z]:').hasMatch(name) ||
        RegExp(r'[:*?"<>|]|%[0-9a-fA-F]{2}').hasMatch(name)) {
      return false;
    }
    if (RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]')
        .hasMatch(name)) {
      return false;
    }
    return !RegExp(
      r'^(con|conin\$|conout\$|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])$',
      caseSensitive: false,
    ).hasMatch(name.split('.').first.trimRight());
  }

  static void _ensureActive(ModelCancellation cancellation) {
    if (cancellation.isCancelled) {
      throw const _ReviewCancelled();
    }
  }

  static Future<T> _waitFor<T>(
    Future<T> future,
    ModelCancellation cancellation,
  ) {
    if (cancellation.isCancelled) {
      future.ignore();
      return Future<T>.error(const _ReviewCancelled());
    }
    final completer = Completer<T>();
    void onCancelled() {
      if (completer.isCompleted) return;
      completer.completeError(const _ReviewCancelled());
    }

    cancellation.addListener(onCancelled);
    future.then<void>(
      (value) {
        if (completer.isCompleted) return;
        cancellation.removeListener(onCancelled);
        if (cancellation.isCancelled) {
          completer.completeError(const _ReviewCancelled());
        } else {
          completer.complete(value);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        cancellation.removeListener(onCancelled);
        if (cancellation.isCancelled) {
          completer.completeError(const _ReviewCancelled(), stackTrace);
        } else {
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future;
  }
}
