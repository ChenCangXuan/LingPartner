
/// L2 自我状态快照的只读视图。
///
/// 只读 front-matter，不写回；键名与 self_state_renderer.dart 的 persist
/// 写入完全对齐。读不到就如实报 missing/unreadable，绝不编造默认数值。
library;

import '../data/memory/memory_document.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import 'self_state_computer.dart';

enum SelfStateReadStatus { ok, missing, unreadable }

class SelfStateView {
  const SelfStateView({
    required this.personaKey,
    required this.revision,
    required this.relationshipDepth,
    required this.trust,
    required this.tone,
    required this.sampleSize,
    required this.computedAt,
    required this.algorithmVersion,
  });

  final String personaKey;
  final int revision;
  final double? relationshipDepth;
  final double? trust;
  final SelfStateTone tone;
  final int sampleSize;
  final String? computedAt;
  final String? algorithmVersion;
}

class SelfStateReadResult {
  const SelfStateReadResult({required this.status, this.view});

  final SelfStateReadStatus status;
  final SelfStateView? view;

  bool get ok => view != null;
}

abstract final class SelfStateReader {
  static Future<SelfStateReadResult> read({
    required MemoryStore store,
    required String personaKey,
  }) async {
    final String? raw;
    try {
      raw = await store.readRaw(personaKey, MemoryArea.selfState.segment);
    } catch (_) {
      return const SelfStateReadResult(status: SelfStateReadStatus.unreadable);
    }
    if (raw == null || raw.isEmpty) {
      return const SelfStateReadResult(status: SelfStateReadStatus.missing);
    }
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) {
      return const SelfStateReadResult(status: SelfStateReadStatus.unreadable);
    }
    final Map<String, Object?> fm = doc.frontMatter;
    final SelfStateTone? tone = SelfStateTone.tryParse(fm['tone']);
    if (tone == null) {
      return const SelfStateReadResult(status: SelfStateReadStatus.unreadable);
    }
    final Object? sample = fm['sample_size'];
    if (sample is! int) {
      return const SelfStateReadResult(status: SelfStateReadStatus.unreadable);
    }
    final Object? revision = fm['revision'];
    final Object? computedAt = fm['computed_at'];
    final Object? algorithmVersion = fm['algorithm_version'];
    return SelfStateReadResult(
      status: SelfStateReadStatus.ok,
      view: SelfStateView(
        personaKey: personaKey,
        revision: revision is int ? revision : 0,
        relationshipDepth: _asDouble(fm['relationship_depth']),
        trust: _asDouble(fm['trust']),
        tone: tone,
        sampleSize: sample,
        computedAt: computedAt is String ? computedAt : null,
        algorithmVersion: algorithmVersion is String ? algorithmVersion : null,
      ),
    );
  }
}

/// int 与 double 都接受；其它（含 null）当 null，null 是合法值。
double? _asDouble(Object? value) {
  if (value is num) return value.toDouble();
  return null;
}
