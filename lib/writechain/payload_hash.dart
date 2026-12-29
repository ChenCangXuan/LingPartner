/// 冻结 payload 与 `payloadHash`（契约 `06` §6.1.1、§6.2.4；W1、W2）。
///
/// **`payloadHash` 是写链的锚。** 它的覆盖范围（步骤数组、解析后引用、默认值、
/// `baseVersion`）与排除范围（`planId`、时间戳）都是判据的一部分：
/// - 覆盖 `baseVersion` → 版本变了 hash 就变，旧确认自动失效；
/// - 排除 `planId` → 同一个 payload 在不同计划里 hash 相同，便于比对；
/// - 排除时间戳 → 同一份需求在任意时刻冻结得到同一个 hash。
///
/// 编码纪律：**键排序、无空白的 UTF-8 紧凑 JSON**。不排序就会「同一个对象
/// 两次 hash 不同」——那是 M10 一类不可复现缺陷在写链上的翻版。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 一个步骤的冻结形态（§6.1.1）。
class FrozenStep {
  const FrozenStep({
    required this.stepIndex,
    required this.domain,
    required this.module,
    required this.operation,
    required this.payload,
    this.baseVersion,
    this.refs = const <ArtifactRef>[],
    this.skippedReason,
  });

  /// 步骤下标（壳铸，不是 Worker 给）。
  final int stepIndex;

  /// `task` / `records` / `partner` / `engine`。
  final String domain;

  final String module;
  final String operation;

  /// 规范化 payload（已解析引用与默认值）。
  final Map<String, Object?> payload;

  /// 更新步的基线版本（创建步为空）。
  final int? baseVersion;

  /// 产物引用（engine 步骤才有）。
  final List<ArtifactRef> refs;

  /// `skipped` 步必须有原因（§6.1.4：「合法 skipped 步均有原因」）。
  final String? skippedReason;

  /// 域内幂等键：`plan:<planId>:<stepIndex>`。
  String operationId(String planId) => 'plan:$planId:$stepIndex';

  /// 参与 hash 的规范化形状。
  Map<String, Object?> toCanonical() => <String, Object?>{
    'domain': domain,
    'module': module,
    'operation': operation,
    'payload': payload,
    if (baseVersion != null) 'baseVersion': baseVersion,
    if (refs.isNotEmpty)
      'refs': <Object?>[for (final ArtifactRef r in refs) r.toCanonical()],
    if (skippedReason != null) 'skippedReason': skippedReason,
  };
}

/// 产物引用（§6.2.3 第 2 步）。
///
/// **`sha256` 由壳自己算，不采信引擎自报的 hash**（同「不采信模型自述」）。
class ArtifactRef {
  const ArtifactRef({
    required this.path,
    required this.sha256Hex,
    this.kind = 'artifact',
  });

  /// 工作区内的相对路径（必须过 jail）。
  final String path;

  /// 壳读字节算出的 sha256（64 位十六进制）。
  final String sha256Hex;

  final String kind;

  Map<String, Object?> toCanonical() => <String, Object?>{
    'kind': kind,
    'path': path,
    'sha256': sha256Hex,
  };
}

/// 规范化 JSON 编码：**键排序、无空白**。
///
/// 手写而不是依赖 `jsonEncode` 的默认行为：Dart 的 `Map` 保持插入顺序，
/// 两个语义相同但插入顺序不同的 map 会编码成不同字符串。这不是理论问题——
/// Worker 给的 draft 与 Router 构造的 payload 天然顺序不同。
abstract final class CanonicalJson {
  static String encode(Object? value) {
    final StringBuffer out = StringBuffer();
    _write(out, value);
    return out.toString();
  }

  /// 解码（[encode] 的逆）。
  ///
  /// **为什么和 encode 放同一个类**：`plan_steps_v2.payloadJson` 列存的是
  /// [encode] 的产物，读回时若用别处的解码器（比如裸 `jsonDecode`），
  /// 两者对「null / 空 map / 数字形态」的处理会各写一份，迟早漂。
  /// 编解码成对放这里，是「同一判据只有一份实现」的最小落实。
  ///
  /// 解析失败返回 null（**不猜**：猜出来的 payload 会把 A 步当 B 步执行）。
  static Map<String, Object?>? decode(String raw) {
    if (raw.isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return null;
      return decoded;
    } on FormatException {
      return null;
    }
  }

  static void _write(StringBuffer out, Object? value) {
    if (value == null) {
      out.write('null');
      return;
    }
    if (value is bool || value is num) {
      out.write(value);
      return;
    }
    if (value is String) {
      out.write(jsonEncode(value));
      return;
    }
    if (value is List) {
      out.write('[');
      for (int i = 0; i < value.length; i++) {
        if (i > 0) out.write(',');
        _write(out, value[i]);
      }
      out.write(']');
      return;
    }
    if (value is Map) {
      final List<String> keys = <String>[
        for (final Object? k in value.keys) k.toString(),
      ]..sort();
      out.write('{');
      for (int i = 0; i < keys.length; i++) {
        if (i > 0) out.write(',');
        out.write(jsonEncode(keys[i]));
        out.write(':');
        _write(out, value[keys[i]]);
      }
      out.write('}');
      return;
    }
    // 未知类型：转字符串（宁可多一层引号，也不静默丢字段）。
    out.write(jsonEncode(value.toString()));
  }
}

/// `payloadHash` 的计算（§6.1.1）。
abstract final class PayloadHash {
  /// 计算。
  ///
  /// **不含 `planId` 与时间戳**：前者让同一 payload 在不同计划里 hash 相同，
  /// 后者让同一份需求在任意时刻冻结得到同一个值。
  static String of(List<FrozenStep> steps) {
    final List<FrozenStep> sorted = List<FrozenStep>.of(steps)
      ..sort(
        (FrozenStep a, FrozenStep b) => a.stepIndex.compareTo(b.stepIndex),
      );
    final String canonical = CanonicalJson.encode(<String, Object?>{
      'steps': <Object?>[for (final FrozenStep s in sorted) s.toCanonical()],
    });
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// 契约要求的是「完整 sha256」（不像 evidence_set_hash 取前 16 位）——
  /// 写链的 hash 用来判「确认的是不是同一份」，碰撞代价远高于记忆去重。
  static const int length = 64;
}

/// 四个**只能由壳铸造**的字段（§6.2.4；W2 的核心判据）。
///
/// Worker 若在 draft 里提供了其中任一，壳**丢弃该字段并写一条 error 级审计**
/// （不静默忽略、不因此整份拒绝）。丢弃保证账本键不可伪造；记审计保证
/// 「有人试图指定」这件事可查。
abstract final class ShellMintedFields {
  static const String planId = 'planId';
  static const String stepIndex = 'stepIndex';
  static const String operationId = 'operationId';
  static const String payloadHash = 'payloadHash';

  static const List<String> all = <String>[
    planId,
    stepIndex,
    operationId,
    payloadHash,
  ];

  /// 检查 draft 里有没有被注入的壳字段。
  ///
  /// 返回命中的字段名（空 = 干净）。调用方必须：丢弃它们 + 写 error 审计。
  static List<String> smuggled(Map<String, Object?> draft) {
    final List<String> hits = <String>[];
    for (final String field in all) {
      if (draft.containsKey(field)) hits.add(field);
    }
    return hits;
  }

  /// 同样要查 steps 里每一层（Worker 可能在步骤级注入）。
  static List<String> smuggledInSteps(Map<String, Object?> draft) {
    final Object? steps = draft['steps'];
    if (steps is! List) return const <String>[];
    final Set<String> hits = <String>{};
    for (final Object? step in steps) {
      if (step is! Map) continue;
      for (final String field in all) {
        if (step.containsKey(field)) hits.add('steps[].$field');
      }
    }
    return hits.toList()..sort();
  }
}
