import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'execution_view_contract.dart';

abstract final class ExecutionViewCodec {
  static String? string(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;

  static int? nonNegativeInt(Object? value) =>
      value is int && value >= 0 ? value : null;

  static int? turnNumber(Object? value) =>
      value is int && value > 0 ? value : null;

  static int? explicitVersion(Object? value) => nonNegativeInt(value);

  static Map<String, Object?>? object(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return <String, Object?>{
        for (final entry in value.entries) entry.key.toString(): entry.value,
      };
    }
    return null;
  }

  static String digest(Object? value) =>
      sha256.convert(utf8.encode(canonicalJson(value))).toString();

  static String bodyRef(
    ExecutionSourceRef source,
    String? turn,
    String item,
    TimelineKind kind,
  ) {
    final key = canonicalJson(<Object?>[
      source.provider.name,
      source.service,
      source.identity,
      source.thread,
      source.epoch,
      turn,
      item,
      kind.name,
    ]);
    return 'body.${sha256.convert(utf8.encode(key)).toString().substring(0, 32)}';
  }

  static String canonicalJson(Object? value) => jsonEncode(_canonical(value));

  static String safeCode(
    Object? value, {
    required Set<String> allowed,
    String fallback = 'unavailable',
  }) {
    final candidate = value is String ? value : null;
    return candidate != null && allowed.contains(candidate)
        ? candidate
        : fallback;
  }

  static Object? _canonical(Object? value) {
    if (value is Map) {
      final entries = value.entries.toList(growable: false)
        ..sort(
          (left, right) => left.key.toString().compareTo(right.key.toString()),
        );
      return <String, Object?>{
        for (final entry in entries)
          entry.key.toString(): _canonical(entry.value),
      };
    }
    if (value is Iterable) {
      return <Object?>[for (final item in value) _canonical(item)];
    }
    if (value == null || value is num || value is bool || value is String) {
      return value;
    }
    return value.toString();
  }
}
