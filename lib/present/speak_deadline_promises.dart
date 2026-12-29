part of 'speak_deadline_watch.dart';

/// 承诺未确认交付后的重试间隔：先短等一轮，再逐步拉开，避免每拍都叫人。
const Duration kPromiseRetryInitial = Duration(minutes: 1);
const Duration kPromiseRetrySecond = Duration(minutes: 5);
const Duration kPromiseRetryLater = Duration(minutes: 15);
const Duration kPromiseRetryMax = Duration(minutes: 30);

class _PromiseRetryState {
  const _PromiseRetryState({required this.attempts, required this.nextAt});
  final int attempts;
  final DateTime nextAt;
}

String promiseAttentionId(SpeakPromise promise) => 'promise:${promise.id}';

AttentionItem promiseAttentionItem({
  required SpeakPromise promise,
  required DateTime arrivedAt,
  required String? personaKey,
  required Future<void> Function(ReportSettlement outcome) onSettled,
}) {
  final String owner = personaKey?.trim() ?? '';
  return AttentionItem(
    id: promiseAttentionId(promise),
    kind: AttentionKind.promiseOrSilence,
    text: '承诺到点：${promise.reason}',
    arrivedAt: arrivedAt,
    personaKey: owner.isEmpty ? null : owner,
    requeueOnFailure: false,
    onSettled: onSettled,
  );
}

extension _SpeakPromiseDeliveryOps on SpeakDeadlineWatch {
  void _updatePersonaBinding({
    String? personaKey,
    String? Function()? personaKeyReader,
  }) {
    if (personaKeyReader != null) {
      _personaKeyReader = personaKeyReader;
      return;
    }
    // 已装配动态读取器时，后到的固定值不能把它退回锁定单个伙伴。
    if (personaKey != null && _personaKeyReader == null) {
      _personaKey = personaKey;
    }
  }

  String? _promisePersona(SpeakPromise promise) {
    final String own = promise.personaKey.trim();
    if (own.isNotEmpty) return own;
    final String fallback = personaKey?.trim() ?? '';
    return fallback.isEmpty ? null : fallback;
  }

  String _promiseKey(String? owner, String id) =>
      '${owner ?? ''}\u0000$id';

  Future<int> _offerDuePromises(
    List<SpeakPromise> due,
    DateTime now,
  ) async {
    // 每次只领取一条到期承诺；其余留在持久账本，等这条有结果或进入退避后
    // 再由下一拍处理。这样不会把多条承诺塞进同一轮，也不额外制造模型请求。
    int offered = 0;
    for (final SpeakPromise promise in due) {
      final String? owner = _promisePersona(promise);
      final String key = _promiseKey(owner, promise.id);
      final _PromiseRetryState? retry = _promiseRetries[key];
      if (retry != null && now.isBefore(retry.nextAt)) {
        _skippedPromiseRetry++;
        continue;
      }
      final AttentionItem item = promiseAttentionItem(
        promise: promise,
        arrivedAt: now,
        personaKey: owner,
        onSettled: (ReportSettlement outcome) =>
            _settlePromise(promise, outcome, owner: owner),
      );
      if (inbox.offer(item)) {
        offered++;
        _promisesOffered++;
      }
      break;
    }
    return offered;
  }

  Future<void> _settlePromise(
    SpeakPromise promise,
    ReportSettlement outcome, {
    required String? owner,
  }) async {
    final String key = _promiseKey(owner, promise.id);
    if (outcome == ReportSettlement.expressed) {
      final bool kept = await promises.markKept(
        promise.id,
        at: _clock(),
        personaKey: owner,
      );
      _promiseRetries.remove(key);
      if (kept) {
        _promisesDelivered++;
      }
      return;
    }
    final int attempts = (_promiseRetries[key]?.attempts ?? 0) + 1;
    final Duration delay = switch (attempts) {
      1 => kPromiseRetryInitial,
      2 => kPromiseRetrySecond,
      3 => kPromiseRetryLater,
      _ => kPromiseRetryMax,
    };
    // 重试次数与下次重试时刻只驻内存；进程重启后归零，未兑现承诺仍会从
    // 持久账本重新领取。
    _promiseRetries[key] = _PromiseRetryState(
      attempts: attempts,
      nextAt: _clock().add(delay),
    );
    inbox.forget(
      promiseAttentionId(promise),
      personaKey: owner,
    );
  }
}

/// 把进程级承诺登记表切到**落库实现**（批 D3，债 D64；**两个装配点共用**）。必须先装配再
/// ensureStarted：构造时就定下了用哪张表，而它幂等，谁先起谁锁定构造参数。已是落库实现就
/// 原样返回（重建会让在跑的看门狗与新表脱钩）；失败回落进程内存并留 WARN，不能因为库起
/// 不来就把开口整条链停掉。
SpeakPromiseLedger ensureProductionSpeakPromiseLedger({
  required PartnerDatabase database,
  required String personaKey,
  String? Function()? personaKeyReader,
}) {
  final SpeakPromiseLedger existing = SpeakPromiseLedger.instance;
  if (existing.isPersistent) {
    existing.bindPersonaSource(
      personaKey: personaKey,
      personaKeyReader: personaKeyReader,
    );
    return existing;
  }
  try {
    final SpeakPromiseLedger ledger = SpeakPromiseLedger(
      storage: SpeakPromiseStore(database: database),
      personaKey: personaKey,
      personaKeyReader: personaKeyReader,
    );
    SpeakPromiseLedger.bindProcessInstance(ledger);
    return ledger;
  } catch (error) {
    AppLogger.instance.w(
      '承诺登记表落库装配失败，回落内存 type=${error.runtimeType}',
      tag: LogTag.router,
    );
    return existing;
  }
}
