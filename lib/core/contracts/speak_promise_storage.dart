/// 承诺的取值与存储抽象（批 D3，债 D64；契约 `02` §2.11.1／§2.12.4）。
///
/// ## 为什么放 `lib/core/contracts`
///
/// 判定逻辑在 Router（`lib/router/speak_promise_ledger.dart::SpeakPromiseLedger`），
/// 落库实现在数据层（`lib/data/db/speak_promise_store.dart::SpeakPromiseStore`）。
/// 两边都要用同一个值类型与同一份接口，放哪一侧都成了反向依赖：
/// data → router 会让「Router 改模型、数据层跟着编译失败」，router → data
/// 会让纯逻辑被迫认识 drift。`lib/core/` 是叶子层，谁都能依赖它
/// （既有先例：`lib/data/models/filter_result.dart` 用
/// `lib/core/contracts/record_filter.dart`）。
///
/// 本文件因此**只在本层自足**：不 import data / present / router / app。
library;

/// 一条承诺。
class SpeakPromise {
  const SpeakPromise({
    required this.id,
    required this.at,
    required this.reason,
    required this.registeredAt,
    this.worklineId,
    this.keptAt,
    this.personaKey = '',
  });

  /// 稳定键：同一句话重复登记只算一条。
  final String id;

  /// 归属人格（伙伴域按人格隔离；内存实现留空串，落库实现必填）。
  final String personaKey;

  /// 承诺兑现时刻（模型说的时间）。
  final DateTime at;

  /// **登记时的理由**（模型给的原话摘要）：到点投收件箱时要带上它，
  /// 否则叫醒 Router 的那条事件只有一句「该开口了」，没有「为什么」。
  final String reason;

  final DateTime registeredAt;

  /// 关联的工作线（可空：整段对话级的承诺）。
  final String? worklineId;

  /// 兑现时刻（null = 尚未兑现）。
  final DateTime? keptAt;

  bool get isKept => keptAt != null;

  SpeakPromise copyWith({DateTime? keptAt}) => SpeakPromise(
    id: id,
    at: at,
    reason: reason,
    registeredAt: registeredAt,
    worklineId: worklineId,
    keptAt: keptAt ?? this.keptAt,
    personaKey: personaKey,
  );
}

/// 承诺的存取面（`speak_promises` 表的一层薄封装）。
///
/// 全部方法是异步的：落库实现不可避免要 await，而内存实现同步完成即可——
/// 让接口只保留一种形态，调用方不必按实现分支 await。
///
/// **实现方各自吞异常**：库不可用（锁冲突、文件损坏、迁移没跑到）时
/// 返回「没有 / 0 / false」并把异常类型名记一条 WARN，绝不向上抛——
/// 承诺登记是副产物，不该让它把开口的主流程炸掉（契约 `02` §2.12.4）。
/// 调用方（[SpeakPromiseLedger]）另有一层兜底，两侧都不许抛出去。
abstract interface class SpeakPromiseStorage {
  /// 登记一条。**已存在同 id 时返回 false 且不覆盖任何列**。
  Future<bool> upsertIfAbsent(SpeakPromise promise);

  /// 兑现一条。返回是否真的由「未兑现」变成「已兑现」；
  /// id 不存在或已兑现都返回 false（首次兑现时刻不被后来的调用改写）。
  Future<bool> markKept(String id, DateTime at);

  /// 某人格到点未兑现的承诺（按承诺时刻升序）。
  Future<List<SpeakPromise>> listDue({
    required String personaKey,
    required DateTime now,
  });

  /// 某人格下某工作线未兑现的承诺（按承诺时刻升序）。
  ///
  /// [worklineId] 为 null 时只取「没有关联工作线」的整段对话级承诺。
  Future<List<SpeakPromise>> listPending({
    required String personaKey,
    String? worklineId,
  });

  /// 某人格未兑现的条数（看门狗判「有没有在等的事」用）。
  Future<int> pendingCount(String personaKey);

  /// 某人格在册总条数（含已兑现、待清理的行）——容量淘汰按它判满。
  Future<int> countAll(String personaKey);

  /// 某人格**最早登记**的那条 id（容量淘汰的牺牲者），空表返回 null。
  ///
  /// 按登记时刻排，不按承诺时刻：丢的该是「最早许下的话」，
  /// 而不是「最早到期的提醒」。
  Future<String?> oldestRegisteredId(String personaKey);

  /// 删一条（容量淘汰用）。
  Future<void> deleteById(String id);

  /// 删掉已兑现且兑现时刻早于 [cutoff] 的行，返回删除条数。
  Future<int> deleteKeptBefore(DateTime cutoff);

  /// 清空**整表**（跨人格，不带 personaKey 过滤）。
  ///
  /// 只给测试隔离用，生产链不得调用：要做「忘掉这个人的承诺」，按人格
  /// 列出后逐条 `deleteById`，否则会连带清掉别的人格的行（`09` §9.1.2）。
  Future<void> clear();
}

/// 需要按伙伴隔离同一逻辑承诺 id 的存储补充能力。
///
/// 旧接口的 `markKept(id)` / `deleteById(id)` 没有伙伴作用域；生产存储实现
/// 本接口后，账本必须把当前承诺所属伙伴一并传下，避免甲的回执销掉乙的同号
/// 承诺。只做内存或旧测试替身的存储可以继续只实现 [SpeakPromiseStorage]。
abstract interface class ScopedSpeakPromiseStorage
    implements SpeakPromiseStorage {
  Future<bool> markKeptForPersona({
    required String personaKey,
    required String id,
    required DateTime at,
  });

  Future<void> deleteForPersona({
    required String personaKey,
    required String id,
  });
}
