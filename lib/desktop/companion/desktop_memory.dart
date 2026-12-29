import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../core/partner/persona_keys.dart';
import '../../data/db/databases.dart';
import '../../data/db/tables.dart';
import '../../data/memory/candidate_promoter.dart';
import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../data/memory/stamped_ids.dart';
import '../../data/session_history_store.dart';
import '../../router/acp_kernel/acp_prompts.dart' show kAcpDisclaimerLines;
import '../../router/input_ref.dart';
import '../../router/session_entry_json.dart';
import '../../router/session_registry.dart';
import '../../router/session_window.dart';
import '../../router/standing_budget.dart';
import '../local_rpc_types.dart';
import '../storage_root.dart';
import '../windows_named_pipe.dart';

part 'desktop_memory_evidence.dart';
part 'desktop_memory_preferences.dart';

/// 当前桌面用户、当前伙伴主对话的偏好和原话。调用方传入同一资料库的
/// database 与 storage，按伙伴共用实例。迁移、换用户或换伙伴时重建。
///
/// 两个读口不改聊天或记忆。没有记忆对象的明确陈述仍可按原件核查，
/// 不替用户确认，不修改旧消息。只有本人界面可调用 [remember]、
/// [retract]，不要将它们注册成模型工具或暴露给远端。
final class DesktopMemory {
  DesktopMemory({
    required PartnerDatabase database,
    required DesktopStorage storage,
    required String persona,
  }) : _storage = storage,
       _root = storage.root,
       _persona = persona,
       _evidence = _Evidence(database, storage.root, persona);

  final DesktopStorage _storage;
  final DesktopPaths _root;
  final String _persona;
  final _Evidence _evidence;
  Future<void> _tail = Future<void>.value();
  bool _closed = false;

  bool get _valid =>
      RegExp(r'^[a-zA-Z0-9_-]{1,96}$').hasMatch(_persona) &&
      !RegExp(
        r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$',
        caseSensitive: false,
      ).hasMatch(_persona) &&
      PartnerPersonaKeys.isAvailable(_persona);

  // 同一资料库的确认、撤回和读快照不可交错。存储租约覆盖真实操作，
  // 关闭时只等待自己发起的工作，借来的数据库与资料库仍由宿主关闭。
  Future<T> _run<T>(Future<T> Function() action) async {
    if (_closed) throw LocalRpcError.unavailable;
    if (!_valid) throw LocalRpcError.invalidParams;
    final next = _tail.then((_) async {
      try {
        if (!identical(_root, _storage.root)) throw LocalRpcError.unavailable;
        return await _storage.write(action);
      } on LocalRpcError {
        rethrow;
      } on StorageFailure {
        throw LocalRpcError.unavailable;
      } catch (_) {
        throw LocalRpcError.failed;
      }
    });
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// 只返回本轮相关的历史用户态摘录。空串表示不应注入。
  /// 置于当前发言之前，与本轮指令分隔。不要追加到系统提示或发送给工具。
  static bool isStatement(String text) => _statement(text.trim()) != null;

  /// Leave retracted, withdrawn or superseded preferences out of model
  /// context even while the original messages are visible in the transcript.
  Future<Set<String>> excluded(Iterable<String> recent) async {
    final candidates = recent.map((v) => v.trim()).where(isStatement).toSet();
    if (candidates.isEmpty) return {};
    final valid = await _run(() => _evidence.latest());
    return candidates.difference(
      valid.where((v) => v.usable).map((v) => v.text).toSet(),
    );
  }

  Future<String> forTurn(String current) async {
    if (_closed) throw LocalRpcError.unavailable;
    if (!_valid || current.trim().isEmpty || _changesPreference(current)) {
      return '';
    }
    return _run(() async {
      final subjects = _subjects(current);
      final relevant = _relevance(current, subjects);
      final entries = (await _evidence.latest(wanted: subjects))
          .where((item) => item.usable && relevant(item))
          .toList();
      entries.sort((a, b) {
        if (a.statement.correction != b.statement.correction) {
          return a.statement.correction ? -1 : 1;
        }
        if (a.recorded != b.recorded) return a.recorded ? -1 : 1;
        return b.seq.compareTo(a.seq);
      });
      const budget = StandingBudget();
      final out = StringBuffer(kAcpDisclaimerLines.join('\n'));
      var count = 0;
      for (final item in entries) {
        if (item.text.trim() == current.trim()) continue;
        final ref = item.recorded ? ' [${item.id}@${item.doc!.revision}]' : '';
        final quote = jsonEncode(item.text)
            .replaceAll('<', r'\u003c')
            .replaceAll('>', r'\u003e')
            .replaceAll('\u2028', r'\u2028')
            .replaceAll('\u2029', r'\u2029');
        final line = '${item.source} [user]$ref $quote';
        if (line.length > budget.itemChars ||
            out.length + 1 + line.length > budget.standingChars) {
          continue;
        }
        out.write('\n$line');
        if (++count == 5) break;
      }
      return count == 0 ? '' : out.toString();
    });
  }

  /// 本机界面只读。items 按最新原话优先，每条含 id、原话 text、
  /// source（主对话与消息序号）、seq、at（毫秒）、correction、
  /// recorded、canRetract。仅已生效对象附 revision，未确认原话使用
  /// `chat_<seq>` 作界面定位。total 为可见总数，more 表示超出单次管道预算。
  Future<RpcValues> inspect() => _run(() async {
    final entries = await _evidence.latest();
    final items = <RpcValues>[];
    var left = WindowsNamedPipe.maxBytes - 1024;
    for (final item in entries) {
      final data = item.toJson();
      left -= utf8.encode(jsonEncode(data)).length + 1;
      if (left < 0) break;
      items.add(data);
    }
    return {
      'items': items,
      'total': entries.length,
      'more': entries.length > items.length,
    };
  });

  /// 本人点击确认，传回 [inspect] 中完整、未经编辑的 text。只接受当前
  /// 有效原话，重复确认返回同一条 item。过期或无法核实抛 conflict。
  /// 使用环境事实（习惯）与单源晋升，绝不写入人格或共享画像。
  Future<RpcValues> remember(String text) => _run(() async {
    if (text.trim().isEmpty) throw LocalRpcError.invalidParams;
    final item = (await _evidence.latest())
        .where((entry) => entry.text == text)
        .firstOrNull;
    if (item == null) throw LocalRpcError.conflict;
    if (item.recorded) return item.toJson();

    final store = _evidence.store;
    final String id;
    final pendingId = item.doc?.id;
    if (pendingId == null) {
      final now = DateTime.now().toUtc();
      const type = MemoryType.environmentFact;
      id = '${type.prefix}-${StampedIds.timeSorted(now, item.seq & 0xfffff)}';
      final dir = Directory(p.join(store.personasRoot, _persona));
      await dir.create();
      await _evidence.checkWrite(id);
      await store.write(
        personaKey: _persona,
        relativePath: _factPath(id),
        existingRevision: 0,
        frontMatter: {
          'id': id,
          'persona_key': _persona,
          'type': type.wire,
          'revision': 1,
          'summary': item.text,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
          'occurred_at': item.at.toUtc().toIso8601String(),
          'sources': [item.source],
          'confidence': null,
          'status': MemoryStatus.candidate.wire,
          'backing_mode': BackingMode.retiring.wire,
        },
        body: item.text,
        extra: _evidence.context,
        actorKind: 'manual',
        note: '$_manualNote@${item.seq}',
      );
    } else {
      id = pendingId;
    }
    await _evidence.checkWrite(id);
    final ok = await CandidatePromoter(store: store).promoteObject(
      personaKey: _persona,
      relativePath: _factPath(id),
      verifiedSingleSource: true,
    );
    if (!ok) throw LocalRpcError.failed;
    final saved = (await _evidence.latest())
        .where((entry) => entry.id == id && entry.recorded)
        .firstOrNull;
    if (saved == null) throw LocalRpcError.conflict;
    return saved.toJson();
  });

  /// 本人撤回本模块已确认且 canRetract 的一条偏好。保留原话与历史版本。
  /// 只修改该记录状态，返回 id、retracted、revision。过期选择须重读。
  Future<RpcValues> retract(String id) => _run(() async {
    final item = (await _evidence.latest())
        .where((entry) => entry.id == id && entry.canRetract)
        .firstOrNull;
    if (item == null) throw LocalRpcError.conflict;
    final doc = item.doc!;
    await _evidence.checkWrite(id);
    final result = await _evidence.store.write(
      personaKey: _persona,
      relativePath: _factPath(id),
      existingRevision: doc.revision!,
      frontMatter: {
        ...doc.frontMatter,
        'revision': doc.revision! + 1,
        'status': MemoryStatus.retracted.wire,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      },
      body: doc.body,
      extra: _evidence.context,
      actorKind: 'manual',
      note: 'desktop_preference_retracted',
    );
    return {'id': id, 'retracted': true, 'revision': result.revision};
  });

  Future<void> close() {
    _closed = true;
    return _tail;
  }
}
