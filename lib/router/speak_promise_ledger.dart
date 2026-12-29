/// 承诺时刻登记表（D46；契约 `02` §2.11.1 的 `promise_or_silence`／§2.12.4 的跨重启要求）。
///
/// ## 它补的是什么
///
/// 模型用 `outreach_send_*` 说「我十分钟后叫你」时，这句话在修前只是
/// 一句文本：排卡成功后没有任何登记，十分钟后没人记得要开口。用户看到的是
/// 「她说了会来，但没来」——比不说更糟。
///
/// 本类把「承诺」变成一条**可查的时刻**：登记（[register]）→ 到点（[due]）→
/// 兑现（[markKept]）。`SpeakDeadlineWatch` 每拍先问 [due]，有到点承诺就投
/// 收件箱并兑现；没有到点承诺才走沉默兜底（**承诺为先**）。
///
/// ## 内存与落库是同一份逻辑、两种存法
///
/// 判定口径（同 id 不覆盖、满 [defaultCapacity] 丢最早登记、已兑现保留
/// [keptRetention]）**只写在这里**。构造时给 [SpeakPromiseStorage] 就走库
/// （生产：`lib/data/db/speak_promise_store.dart::SpeakPromiseStore`），
/// 不给就退回进程内存（单测不建库、用假时钟）。
///
/// 内存形态的代价说清：**进程重启即丢失**——App 被系统回收、用户重登之后，
/// 那些没兑现的「我十分钟后叫你」不会再被想起。批 D3（债 D64）把生产切到
/// 落库实现正是为了消掉这个代价；内存形态保留给单测与「库起不来」时的回落。
library;

import '../core/contracts/speak_promise_storage.dart';
import '../core/logging/app_logger.dart';

export '../core/contracts/speak_promise_storage.dart' show SpeakPromise;

/// 承诺登记表（内存 / 落库双实现，见文件头）。
class SpeakPromiseLedger {
  SpeakPromiseLedger({
    int capacity = defaultCapacity,
    DateTime Function()? clock,
    this.storage,
    this._personaKey = '',
    this._personaKeyReader,
  }) : capacity = capacity < 1 ? 1 : capacity,
       _clock = clock ?? DateTime.now;

  /// 进程内当前实例（端口登记、看门狗取用）。
  ///
  /// 生产启动时由装配处用 [bindProcessInstance] 换成落库实现；此后
  /// [instance] 的取用者自动拿到同一个实例——端口不必自己建库、看门狗不必
  /// 自己传参（谁先起谁锁参的幂等纪律，见
  /// `lib/present/speak_deadline_watch.dart::ensureStarted`）。
  static SpeakPromiseLedger _processInstance = SpeakPromiseLedger();

  static SpeakPromiseLedger get instance => _processInstance;

  /// 绑定进程级实例（生产装配用；重复绑定只保留最后一次）。
  static void bindProcessInstance(SpeakPromiseLedger ledger) {
    _processInstance = ledger;
  }

  /// 在册承诺上限。满时丢**最早登记**的一条并计数——有界留痕，
  /// 且丢弃可数，不做静默增长。
  static const int defaultCapacity = 200;

  /// 已兑现承诺保留多久（供诊断回看），过期的由 [expire] 清掉。
  static const Duration keptRetention = Duration(hours: 6);

  final int capacity;

  /// 归属人格（落库实现按它隔离；内存实现不用它）。
  String _personaKey;
  String? Function()? _personaKeyReader;

  /// 当前归属伙伴；装配了读取器时每次取用都读最新值，切伙伴不会锁死首位。
  String get personaKey {
    final String value = _personaKeyReader?.call() ?? _personaKey;
    return value.trim();
  }

  /// 绑定当前伙伴来源；有读取器时每次现读，否则更新固定兜底值。
  void bindPersonaSource({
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

  final DateTime Function() _clock;

  /// 落库实现；null = 走进程内存（单测与库起不来时的回落）。
  final SpeakPromiseStorage? storage;

  /// 内存实现的在册表；落库实现恒空——条数以 [pendingCount] 查库为准。
  final Map<String, SpeakPromise> _byId = <String, SpeakPromise>{};
  int _dropped = 0;

  static String _scopeKey(String personaKey, String id) =>
      '$personaKey\u0000$id';

  /// 是否走库（生产为 true；单测与回落为 false）。
  bool get isPersistent => storage != null;

  /// 内存实现的在册条数（落库实现返回 0，见 [_byId]）。
  int get length => _byId.length;

  /// 因容量上限被丢弃的条数（本进程内累计）。
  int get dropped => _dropped;

  /// 登记一条承诺。**返回是否新登记**（同 id 已存在则返回 false，不覆盖）。
  ///
  /// 不覆盖是刻意的：同一 id 重复登记意味着同一句承诺被模型说了两遍，
  /// 覆盖会把第一次的时刻悄悄改掉。
  Future<bool> register({
    required String id,
    required DateTime at,
    required String reason,
    String? worklineId,
    DateTime? now,
  }) async {
    final DateTime registeredAt = now ?? _clock();
    final String owner = personaKey;
    final SpeakPromise promise = SpeakPromise(
      id: id,
      at: at,
      reason: reason,
      registeredAt: registeredAt,
      worklineId: worklineId,
      personaKey: owner,
    );

    final SpeakPromiseStorage? store = storage;
    if (store == null) {
      final String key = _scopeKey(owner, id);
      if (_byId.containsKey(key)) return false;
      // 判满之前先清一次过期已兑现（见下标满分支的同一处注释）。
      await expire(now: registeredAt);
      while (_byId.values
              .where((SpeakPromise p) => p.personaKey == owner)
              .length >=
          capacity) {
        final String? victim = _oldestKey(owner);
        if (victim == null) break;
        _byId.remove(victim);
        _dropped++;
      }
      _byId[key] = promise;
      return true;
    }

    try {
      final bool inserted = await store.upsertIfAbsent(promise);
      if (!inserted) return false;
      // **判满之前先清过期已兑现**：计数与「最早一条」都不按兑现状态过滤，
      // 于是已兑现又没人清的旧行会一直占坑，最后被淘汰的很可能是一条
      // **还没兑现的**承诺——那正是「我十分钟后叫你」被悄悄丢掉的样子。
      // 登记是唯一的高频写入口，顺手清一次比另起定时器省事；插在 insert
      // 之后，插入本身失败时只留一条 WARN（判据 6 的「记一条」）。
      await expire(now: registeredAt);
      // 先插再判满：同 id 重复登记不该顺手丢掉别人一条。
      while (await store.countAll(owner) > capacity) {
        final String? victim = await store.oldestRegisteredId(owner);
        if (victim == null || victim == id) break;
        if (store is ScopedSpeakPromiseStorage) {
          await store.deleteForPersona(personaKey: owner, id: victim);
        } else {
          await store.deleteById(victim);
        }
        _dropped++;
      }
      return true;
    } catch (error) {
      _logFailure('register', error, id: id);
      return false;
    }
  }

  String? _oldestKey(String owner) {
    String? oldestKey;
    DateTime? at;
    for (final MapEntry<String, SpeakPromise> entry in _byId.entries) {
      final SpeakPromise p = entry.value;
      if (p.personaKey != owner) continue;
      if (at == null || p.registeredAt.isBefore(at)) {
        at = p.registeredAt;
        oldestKey = entry.key;
      }
    }
    return oldestKey;
  }

  /// 某条工作线名下未兑现的承诺（按承诺时刻升序）。
  Future<List<SpeakPromise>> pendingFor(String worklineId) async {
    final SpeakPromiseStorage? store = storage;
    final String owner = personaKey;
    if (store == null) {
      final List<SpeakPromise> out = <SpeakPromise>[
        for (final SpeakPromise p in _byId.values)
          if (p.personaKey == owner &&
              !p.isKept &&
              p.worklineId == worklineId)
            p,
      ];
      out.sort((SpeakPromise a, SpeakPromise b) => a.at.compareTo(b.at));
      return out;
    }
    try {
      return await store.listPending(
        personaKey: owner,
        worklineId: worklineId,
      );
    } catch (error) {
      _logFailure('pendingFor', error);
      return const <SpeakPromise>[];
    }
  }

  /// 到点未兑现的承诺（按承诺时刻升序）。
  Future<List<SpeakPromise>> due(DateTime now) async {
    final SpeakPromiseStorage? store = storage;
    final String owner = personaKey;
    if (store == null) {
      final List<SpeakPromise> out = <SpeakPromise>[
        for (final SpeakPromise p in _byId.values)
          if (p.personaKey == owner && !p.isKept && !p.at.isAfter(now)) p,
      ];
      out.sort((SpeakPromise a, SpeakPromise b) => a.at.compareTo(b.at));
      return out;
    }
    try {
      return await store.listDue(personaKey: owner, now: now);
    } catch (error) {
      _logFailure('due', error);
      return const <SpeakPromise>[];
    }
  }

  /// 全部未兑现承诺条数（看门狗判「有没有在等的事」用）。
  Future<int> get pendingCount async {
    final SpeakPromiseStorage? store = storage;
    final String owner = personaKey;
    if (store == null) {
      return _byId.values
          .where((SpeakPromise p) => p.personaKey == owner && !p.isKept)
          .length;
    }
    try {
      return await store.pendingCount(owner);
    } catch (error) {
      _logFailure('pendingCount', error);
      return 0;
    }
  }

  /// 兑现一条。返回是否真的由未兑现变成已兑现。
  Future<bool> markKept(
    String id, {
    DateTime? at,
    String? personaKey,
  }) async {
    final DateTime keptAt = at ?? _clock();
    final String owner = (personaKey ?? this.personaKey).trim();
    final SpeakPromiseStorage? store = storage;
    if (store == null) {
      final String key = _scopeKey(owner, id);
      final SpeakPromise? p = _byId[key];
      if (p == null || p.isKept) return false;
      _byId[key] = p.copyWith(keptAt: keptAt);
      return true;
    }
    try {
      if (store is ScopedSpeakPromiseStorage) {
        return await store.markKeptForPersona(
          personaKey: owner,
          id: id,
          at: keptAt,
        );
      }
      return await store.markKept(id, keptAt);
    } catch (error) {
      _logFailure('markKept', error, id: id);
      return false;
    }
  }

  /// 清掉已兑现且超过 [keptRetention] 的条目，返回清除条数。
  Future<int> expire({DateTime? now}) async {
    final DateTime cutoff = (now ?? _clock()).subtract(keptRetention);
    final SpeakPromiseStorage? store = storage;
    if (store == null) {
      final List<String> victims = <String>[
        for (final SpeakPromise p in _byId.values)
          if (p.isKept && p.keptAt!.isBefore(cutoff)) p.id,
      ];
      _byId.removeWhere(
        (String _, SpeakPromise p) =>
            p.isKept && p.keptAt!.isBefore(cutoff),
      );
      return victims.length;
    }
    try {
      return await store.deleteKeptBefore(cutoff);
    } catch (error) {
      _logFailure('expire', error);
      return 0;
    }
  }

  /// 诊断导出（**不含正文以外的内部结构**）。
  ///
  /// 落库实现只给一行概要：明细在库里，翻它的正确姿势是查
  /// `speak_promises`，不是把整表拉进日志。
  List<String> dumpForDiagnostics() {
    if (storage != null) {
      return <String>[
        'storage=speak_promises persona=$personaKey dropped=$_dropped',
      ];
    }
    final List<SpeakPromise> all = List<SpeakPromise>.of(_byId.values)
      ..sort((SpeakPromise a, SpeakPromise b) => a.at.compareTo(b.at));
    return <String>[
      for (final SpeakPromise p in all)
        '${p.id} at=${p.at.toIso8601String()} '
            'kept=${p.isKept} line=${p.worklineId ?? '-'}',
    ];
  }

  /// 清空（测试隔离用；落库实现连库一起清）。
  Future<void> clear() async {
    _byId.clear();
    _dropped = 0;
    final SpeakPromiseStorage? store = storage;
    if (store == null) return;
    try {
      await store.clear();
    } catch (error) {
      _logFailure('clear', error);
    }
  }

  void _logFailure(String op, Object error, {String? id}) {
    AppLogger.instance.w(
      '承诺登记失败 op=$op id=${id ?? '-'} ${AppLogger.summarizeError(error)}',
      tag: LogTag.router,
    );
  }
}
