/// 只读线缆抓包观察器（V1.3-W6b 预埋、S1-A/S1-C/S1-E/W6c 消费）。
///
/// 硬约束：
/// - Release 模式恒 `null`（绝不挂入生产请求链路）；
/// - 不引 `dart:io`、不写 `AppLogger`、不触碰或存储任何密钥/端点；
/// - 计算 `toolSchemas` 规范化 JSON SHA-256 与逐条 `messages` SHA-256 哈希数组，
///   支持相邻非压缩轮公共前缀长度 100% 机检。
library;

import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'model_client.dart';

/// 递归按字典序规范化 Map 键，保证等价 JSON 序列化结果唯一。
Object? canonicalizeJsonValue(Object? value) {
  if (value is Map) {
    final SplayTreeMap<String, Object?> sorted =
        SplayTreeMap<String, Object?>();
    for (final MapEntry<Object?, Object?> e in value.entries) {
      sorted[e.key.toString()] = canonicalizeJsonValue(e.value);
    }
    return sorted;
  }
  if (value is List) {
    return <Object?>[
      for (final Object? item in value) canonicalizeJsonValue(item),
    ];
  }
  return value;
}

/// 生成规范化 JSON 串。
String canonicalJsonString(Object? value) =>
    jsonEncode(canonicalizeJsonValue(value));

/// 计算任意可 JSON 化值的规范化 SHA-256（十六进制小写）。
String sha256OfCanonicalJson(Object? value) =>
    sha256.convert(utf8.encode(canonicalJsonString(value))).toString();

/// 单条模型消息的逐字节规范化哈希。
String hashModelMessage(ModelMessage message) =>
    sha256OfCanonicalJson(message.toJson());

/// 工具声明清单（`List<Map>`）的规范化 SHA-256 哈希。
String hashToolSchemas(List<Map<String, Object?>> toolSchemas) =>
    sha256OfCanonicalJson(toolSchemas);

/// 两条哈希数组从头起连续逐条相等的最大前缀长度。
int commonPrefixLength(List<String> previous, List<String> current) {
  final int limit =
      previous.length < current.length ? previous.length : current.length;
  int matched = 0;
  while (matched < limit && previous[matched] == current[matched]) {
    matched++;
  }
  return matched;
}

/// 单次发往模型的只读抓包记录。
class WireTapRecord {
  const WireTapRecord({
    required this.turnId,
    required this.callIndex,
    required this.generation,
    required this.messageHashes,
    required this.toolSchemasHash,
    required this.commonPrefixLength,
    required this.usage,
    required this.finishReason,
    required this.toolCallNames,
    required this.silent,
    required this.durationMs,
    this.messages = const <ModelMessage>[],
  });

  final String turnId;
  final int callIndex;
  final String generation;

  /// `messages[0..n-1]` 的规范化 SHA-256 哈希数组。
  final List<String> messageHashes;

  /// `toolSchemas` 规范化 JSON 的 SHA-256 哈希。
  final String toolSchemasHash;

  /// 相对上一条记录的公共哈希前缀长度。
  final int commonPrefixLength;

  final ModelUsage usage;
  final String? finishReason;
  final List<String> toolCallNames;
  final bool silent;
  final int durationMs;

  /// 完整请求消息（仅用于调试/S1 QUALITY 审校，永不进日志）。
  final List<ModelMessage> messages;

  /// `messages[0]`（System Prompt）哈希。
  String get systemPromptHash =>
      messageHashes.isEmpty ? '' : messageHashes.first;

  int get toolCallCount => toolCallNames.length;
}

/// 线缆观察器接口。
abstract class WireTapObserver {
  void onModelCall(WireTapRecord record);
}

/// 内存态只读抓包实现（仅在 debug/test 下可用，release 模式 [debugOnly] 恒 `null`）。
class InMemoryWireTapObserver implements WireTapObserver {
  /// Debug/Test 下返回可用实例，Release 构建恒返回 `null`。
  static InMemoryWireTapObserver? debugOnly() =>
      kReleaseMode ? null : InMemoryWireTapObserver();

  final List<WireTapRecord> _records = <WireTapRecord>[];
  List<String> _previousHashes = const <String>[];

  List<WireTapRecord> get records =>
      List<WireTapRecord>.unmodifiable(_records);

  /// 供调用方计算并登记一条模型调用记录（自动计算公共前缀长度）。
  void capture({
    required String turnId,
    required int callIndex,
    required String generation,
    required List<ModelMessage> messages,
    required List<Map<String, Object?>> toolSchemas,
    required ModelUsage usage,
    required String? finishReason,
    required List<String> toolCallNames,
    required bool silent,
    required int durationMs,
  }) {
    if (kReleaseMode) return;
    final List<String> hashes = List<String>.unmodifiable(<String>[
      for (final ModelMessage m in messages) hashModelMessage(m),
    ]);
    final int prefix = commonPrefixLength(_previousHashes, hashes);
    _previousHashes = hashes;
    onModelCall(
      WireTapRecord(
        turnId: turnId,
        callIndex: callIndex,
        generation: generation,
        messageHashes: hashes,
        toolSchemasHash: hashToolSchemas(toolSchemas),
        commonPrefixLength: prefix,
        usage: usage,
        finishReason: finishReason,
        toolCallNames: List<String>.unmodifiable(toolCallNames),
        silent: silent,
        durationMs: durationMs,
        messages: List<ModelMessage>.unmodifiable(messages),
      ),
    );
  }

  @override
  void onModelCall(WireTapRecord record) {
    if (kReleaseMode) return;
    _records.add(record);
  }

  void clear() {
    _records.clear();
    _previousHashes = const <String>[];
  }
}
