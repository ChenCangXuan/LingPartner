/// 伙伴对话运行器的进程内池（W4-2）。
///
/// ## 为什么要有池
///
/// 生产装配点有两个：轻量层提交入口（`lib/main.dart::_assembleLightweightRunner`）
/// 与伙伴完整对话页（`lib/ui/partner_conversation_page.dart::_wireRunner`）。
/// 修前两处各建各的 `PartnerConversationRunner`，同一个会话在两条链路上各有一份
/// 实例——写回状态虽然已经跟着窗口持有物走了（K-1），但「这一轮是谁跑的、
/// 装配是哪一份」在两条链路上仍可能是两份答案。
///
/// ## 为什么必须做引用计数
///
/// 池化之后两个装配点会**各持一份引用**。页面退出时若无脑 `dispose()`，
/// 被共享的那个实例就被打成已关闭，轻量层下一次提交直接拿到死实例。
/// 所以这里只做减法、归零才真关：
///
/// - [acquire] 命中：计数 +1，返回同一实例；
/// - [release]：计数 -1，**归零才** `dispose()` 并从池里移除；
/// - [evict] / [evictPersona]：无条件强制 —— 直接 `dispose()` 并清表，忽略计数
///   （这两个是「这个实例不该再被任何人拿到」的语义，不是「我不用了」）。
///
/// 引用计数是让两条要求同时成立的最小代价：页面退出必须先放手（手册要求），
/// 而两个装配点又共用一个实例（池化要求）。
///
/// ## 与装配台账的关系
///
/// 实例被 [evict] 或归零关闭时**不通知** `ProductionAssemblyLedger`：
/// 台账按人格记录、与实例生命周期解耦，「A 人格最近一次跑过一轮用的是哪份装配」
/// 不会因为实例被回收而变成假信息。反过来，池只为台账提供一条事实：
/// [originEntryOf]（这个实例最初由哪个入口建）。
///
/// ## 依赖方向
///
/// 池向装配台账提供只读查询，结算时无需依赖池或运行器。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/config/router_settings.dart';
import 'conversation_runner.dart';
import 'production_assembly_ledger.dart';

/// 一条池内记录：实例 + 它最初由谁建 + 当前引用计数。
class _PooledRunner {
  _PooledRunner({
    required this.personaKey,
    required this.sessionId,
    required this.runner,
    required this.originEntry,
  });

  final String personaKey;
  final String sessionId;
  final PartnerConversationRunner runner;

  /// 建这个实例的那个入口的稳定码（[PartnerConversationRunner.assemblyEntry]）。
  ///
  /// 空串表示建它的入口没声明入口码（单测直造）；那时 [PartnerRunnerPool.originEntryOf]
  /// 也回空串，台账侧据此不填 `reusedFrom`。
  final String originEntry;

  final int configRevision = RouterSettings.changeRevision.value;
  int refCount = 1;
}

/// 进程内唯一池。
class PartnerRunnerPool {
  PartnerRunnerPool._() {
    ProductionAssemblyLedger.shared.bindRunnerOrigin(originEntryOf);
  }

  /// 进程内唯一实例。两处生产装配点与测试都只认它。
  static final PartnerRunnerPool shared = PartnerRunnerPool._();

  final Map<String, _PooledRunner> _entries = <String, _PooledRunner>{};
  final _inflight = <PartnerConversationRunner, int>{};
  final _finishing = <PartnerConversationRunner>{};

  /// Changing a selection can release both views of the old session. Keep
  /// the existing send alive, but never lend the retired runner out again.
  Future<PartnerReply> send(PartnerConversationRunner runner, PartnerUtterance utterance) async {
    _inflight[runner] = (_inflight[runner] ?? 0) + 1;
    try {
      return await runner.send(utterance);
    } finally {
      final remaining = _inflight[runner]! - 1;
      if (remaining == 0) {
        _inflight.remove(runner);
        if (_forgetFinishing(runner)) await runner.dispose();
      } else {
        _inflight[runner] = remaining;
      }
    }
  }

  Future<void> _retire(_PooledRunner entry) async {
    if (entry.configRevision != RouterSettings.changeRevision.value &&
        RouterSettings.lastChangeWasSelection && _inflight.containsKey(entry.runner)) {
      if (_finishing.isEmpty) RouterSettings.addConfigChangeListener(_onSettings);
      _finishing.add(entry.runner);
      return;
    }
    await entry.runner.dispose();
  }

  bool _forgetFinishing(PartnerConversationRunner runner) {
    if (!_finishing.remove(runner)) return false;
    if (_finishing.isEmpty) RouterSettings.removeConfigChangeListener(_onSettings);
    return true;
  }

  void _onSettings() {
    if (!RouterSettings.lastChangeWasSelection) unawaited(_stopFinishing((_) => true));
  }

  Future<void> _stopFinishing(bool Function(PartnerConversationRunner) matches) async {
    final old = _finishing.where(matches).toList();
    for (final runner in old) {
      _forgetFinishing(runner);
    }
    await Future.wait(old.map((runner) => runner.dispose()));
  }

  /// 池内是否有任意未关闭的会话正在执行用户主动轮（供在场层统一推导）。
  bool get anyUserTurnBusy => _finishing.any((runner) => runner.busySnapshot.isUserTurnBusy) || _entries.values.any(
        (_PooledRunner e) =>
            !e.runner.isDisposed && e.runner.busySnapshot.isUserTurnBusy,
      );

  /// 池内是否有任意未关闭的会话正在吐出可见流式正文（驱动 `ArtSlot.speaking`）。
  bool get anyUserTurnStreaming => _finishing.any((runner) => runner.isUserTurnStreaming) || _entries.values.any(
        (_PooledRunner e) =>
            !e.runner.isDisposed && e.runner.isUserTurnStreaming,
      );

  /// 键：`'$personaKey::$sessionId'`（人格与会话各一段，跨人格/跨会话互不干扰）。
  static String _keyFor(String personaKey, String sessionId) =>
      '$personaKey::$sessionId';

  /// 取这个键上的实例：命中就 +1 计数并返回同一份，未命中才调 [build]。
  ///
  /// [build] 只会在未命中时被调一次；命中路径**不调用**它（调用方把构造逻辑
  /// 留在原地，池不重复装配）。
  Future<PartnerConversationRunner> acquire({
    required String personaKey,
    required String sessionId,
    required PartnerConversationRunner Function() build,
  }) async {
    final String key = _keyFor(personaKey, sessionId);
    final _PooledRunner? existing = _entries[key];
    if (existing != null && existing.configRevision == RouterSettings.changeRevision.value) {
      existing.refCount += 1;
      return existing.runner;
    }
    if (existing != null) {
      _entries.remove(key);
      _retire(existing).ignore();
    }
    final PartnerConversationRunner runner = build();
    _entries[key] = _PooledRunner(
      personaKey: personaKey,
      sessionId: sessionId,
      runner: runner,
      originEntry: runner.assemblyEntry,
    );
    return runner;
  }

  /// 放掉一份引用；计数归零才真 `dispose()` 并移出池。
  ///
  /// 键不存在（已被 [evict] 或别人先归零）时什么都不做：放手是幂等的。
  Future<void> release(
    String personaKey,
    String sessionId, {
    PartnerConversationRunner? expectedRunner,
  }) async {
    final String key = _keyFor(personaKey, sessionId);
    final _PooledRunner? entry = _entries[key];
    if (entry == null ||
        (expectedRunner != null && !identical(entry.runner, expectedRunner))) {
      return;
    }
    if (entry.refCount > 0) entry.refCount -= 1;
    if (entry.refCount > 0) return;
    _entries.remove(key);
    await _retire(entry);
  }

  /// 强制关掉一个键上的实例（忽略计数）。
  Future<void> evict(String personaKey, String sessionId) async {
    final _PooledRunner? entry = _entries.remove(_keyFor(personaKey, sessionId));
    final retired = _stopFinishing((runner) => runner.personaKey == personaKey && runner.sessionId == sessionId);
    if (entry == null) return retired;
    entry.refCount = 0;
    await Future.wait([entry.runner.dispose(), retired]);
  }

  /// 强制关掉某个人格**全部**会话上的实例（忽略计数）；别的人格不受影响。
  Future<void> evictPersona(String personaKey) async {
    final retired = _stopFinishing((runner) => runner.personaKey == personaKey);
    final List<String> keys = _entries.entries
        .where((MapEntry<String, _PooledRunner> e) => e.value.personaKey == personaKey)
        .map((MapEntry<String, _PooledRunner> e) => e.key)
        .toList();
    for (final String key in keys) {
      final _PooledRunner? entry = _entries.remove(key);
      if (entry == null) continue;
      entry.refCount = 0;
      await entry.runner.dispose();
    }
    await retired;
  }

  /// 这个键上的实例最初由哪个入口建（见 [_PooledRunner.originEntry]）。
  ///
  /// 台账侧用它填 `reusedFrom`：与 runner 自己的 `assemblyEntry` 不同，
  /// 说明这一轮跑的是别人建的实例。
  String? originEntryOf(String personaKey, String sessionId) =>
      _entries[_keyFor(personaKey, sessionId)]?.originEntry;

  /// 当前引用计数（键不在池里时为 0）。**只给测试用**。
  @visibleForTesting
  int debugRefCount(String personaKey, String sessionId) =>
      _entries[_keyFor(personaKey, sessionId)]?.refCount ?? 0;

  /// 清空池表（**只给测试用**；不调 `dispose()`，用例自己负责把实例放干净）。
  @visibleForTesting
  void reset() {
    _entries.clear();
    for (final runner in _finishing.toList()) {
      _forgetFinishing(runner);
    }
  }
}
