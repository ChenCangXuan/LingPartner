/// `self_state.md`（L2 自我状态快照）的落盘。
///
/// ## 这个文件补的是什么
///
/// 契约 `03` §3.2.2 的 L2 定义原文：
///
/// > **L2 自我状态量** | 关系深度、信任、当前基调。**可重算的数值，不靠模型自评**
/// > | 日级 | 巩固时确定性重算 | `personas/<personaKey>/self_state.md`
///
/// 契约 `04` §4.2.1 补了写入纪律：
///
/// > `self_state.md` 每次重算把 `revision` +1 并覆盖当前快照，**不保留历史
/// > revision 快照**，只在 `journal/` 留最近 5 份供一致性比对——它是派生量，
/// > 历史版本没有审计价值，只有比对价值。
///
/// ## 修前的状态
///
/// `SelfStateComputer` 与 `ComputedL2SnapshotSource` 都实现了，
/// 但 `L2Snapshot` **只在内存里流转**（喂给候选生成），**从不落盘**。
/// 设备实测 `ls files/personas/dafeiyu/self_state.md` → `No such file`。
///
/// 后果：L2 快照的「可重算、可比对」价值全丢了——每次重算都在内存里算完就扔，
/// 没有任何持久化痕迹可以回答「上周的关系深度是多少」。
///
/// 这是本工程反复出现的形态：**计算在、落盘没接**。
library;

import '../core/logging/app_logger.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import 'self_state_computer.dart';

abstract final class SelfStateRenderer {
  /// 把一次 `SelfState` 写成 `self_state.md`（覆盖，`revision` +1）。
  ///
  /// 返回是否真的写了。`unknown` 三件套（深度/信任/tone 全无）**不写**：
  /// 那与「快照坏了」在盘上长得一样；`null` 在 front-matter 里是合法值，
  /// 但一个全 `null` 的快照没有比对价值。
  static Future<bool> persist({
    required MemoryStore store,
    required String personaKey,
    required SelfState state,
    DateTime Function()? clock,
  }) async {
    if (state.relationshipDepth == null &&
        state.trust == null &&
        state.tone == SelfStateTone.unknown) {
      AppLogger.instance.i(
        'self_state 跳过 reason=all-unknown persona=$personaKey',
        tag: LogTag.db,
      );
      return false;
    }

    final DateTime now = (clock ?? DateTime.now)();
    final ({
      int revision,
      String? inputsDigest,
      String? algorithmVersion,
    }) current = await _currentSnapshotMeta(store, personaKey);
    final int diskRevision = current.revision;
    if (diskRevision > 0 &&
        current.inputsDigest == state.inputsDigest &&
        current.algorithmVersion == state.algorithmVersion) {
      AppLogger.instance.i(
        'self_state 跳过 reason=unchanged-digest persona=$personaKey rev=$diskRevision',
        tag: LogTag.db,
      );
      return false;
    }
    try {
      await store.write(
        personaKey: personaKey,
        relativePath: MemoryArea.selfState.segment,
        frontMatter: <String, Object?>{
          // 契约 §4.2.2：`self_state` 的 id 是 `ss-<personaKey>`。
          'id': 'ss-$personaKey',
          // 契约 §4.2.1：每次重算 `revision` +1 并覆盖，不保留历史快照。
          'revision': diskRevision + 1,
          'persona_key': personaKey,
          // 派生量：可以回原处重算，所以是 `recheckable`。
          // 但 `recheckable` 要求 `sources.first` 是业务域指针——
          // 快照的来源是经历对象，不是业务事实，所以退到 `retiring`
          // （与 `memory_index_renderer` 同一处理）。
          'backing_mode': 'retiring',
          'type': 'self_state',
          // 恒 `active`：只有当前快照，无迁移（契约 §4.2.1）。
          'status': 'active',
          'summary': 'L2 自我状态快照（派生量，巩固时确定性重算）',
          'updated_at': now.toUtc().toIso8601String(),
          'sources': <String>['self_state:$personaKey'],
          // ---- 契约 §3.2.2 点名的三个量 ----
          'relationship_depth': state.relationshipDepth,
          'trust': state.trust,
          'tone': state.tone.wire,
          'sample_size': state.sampleSize,
          // `computedAt` 在 `SelfState` 里已经是 ISO 字符串，不再格式化。
          'computed_at': state.computedAt,
          'source_hash': state.sourceHash,
          'inputs_digest': state.inputsDigest,
          'algorithm_version': state.algorithmVersion,
        },
        body: _renderBody(state),
        existingRevision: diskRevision,
        extra: MemoryValidationContextExtra(
          // `sources` 的 `self_state:` 前缀不在可解析清单里，
          // 用 `knownObjectIds` 兜底（`_isResolvableSource` 的默认分支）。
          knownObjectIds: <String>{'self_state:$personaKey'},
        ),
        actorKind: 'consolidation',
        note: 'L2 自我状态重算（契约 03 §3.2.2 / 04 §4.2.1）',
      );
      AppLogger.instance.i(
        'self_state 写入 persona=$personaKey revision=${diskRevision + 1} '
        'tone=${state.tone.wire} samples=${state.sampleSize}',
        tag: LogTag.db,
      );
      return true;
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        'self_state 写入失败 code=${error.code.name} detail=${error.detail} '
        'persona=$personaKey',
        tag: LogTag.db,
      );
      return false;
    } catch (error) {
      AppLogger.instance.w(
        'self_state 写入失败 type=${error.runtimeType} persona=$personaKey',
        tag: LogTag.db,
      );
      return false;
    }
  }

  /// 正文：给人读的一句话快照。
  ///
  /// **不重复 front-matter 的数值**——那是给程序读的；正文只回答
  /// 「现在大概是什么状态」，供阅读与导出。
  static String _renderBody(SelfState state) {
    final List<String> lines = <String>[];
    final double? depth = state.relationshipDepth;
    final double? trust = state.trust;
    if (depth != null) {
      lines.add('- 关系深度：${(depth * 100).round()}%');
    }
    if (trust != null) {
      lines.add('- 信任：${(trust * 100).round()}%');
    }
    lines.add('- 当前基调：${toneLabel(state.tone)}');
    lines.add('- 样本量：${state.sampleSize}');
    if (state.sampleSize < 5) {
      // 诚实标注：样本太少时上面的数只是粗略估计。
      lines.add('');
      lines.add('（样本不足 5 条，以上数值仅供参照）');
    }
    return lines.join('\n');
  }

  static String toneLabel(SelfStateTone tone) => switch (tone) {
    SelfStateTone.calm => '平静',
    SelfStateTone.warm => '亲近',
    SelfStateTone.focused => '专注',
    SelfStateTone.strained => '紧绷',
    // `unknown` **不是**「中性」——中性也是一种判断（契约原文）。
    SelfStateTone.unknown => '未判定',
  };

  /// 读当前快照的 revision 与输入指纹（不存在返回 revision=0）。
  static Future<
    ({int revision, String? inputsDigest, String? algorithmVersion})
  >
  _currentSnapshotMeta(MemoryStore store, String personaKey) async {
    try {
      final String? raw = await store.readRaw(
        personaKey,
        MemoryArea.selfState.segment,
      );
      if (raw == null || raw.isEmpty) {
        return (revision: 0, inputsDigest: null, algorithmVersion: null);
      }
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      final Object? rev = doc?.frontMatter['revision'];
      final Object? rawDigest =
          doc?.frontMatter['inputs_digest'] ?? doc?.frontMatter['source_hash'];
      final Object? rawVersion = doc?.frontMatter['algorithm_version'];
      return (
        revision: rev is int ? rev : 0,
        inputsDigest: rawDigest is String ? rawDigest : null,
        algorithmVersion: rawVersion is String ? rawVersion : null,
      );
    } catch (_) {
      return (revision: 0, inputsDigest: null, algorithmVersion: null);
    }
  }
}
