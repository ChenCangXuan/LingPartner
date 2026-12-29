/// 语义层：工作区登记的读写与选区（契约 `05` §5.1.6、`02` §2.7.1）。
///
/// ## 这一层解决什么
///
/// 伙伴要知道「用户的这句话属于哪个区」，才能在派活前选对区。修前它无从判断
/// ——区这个概念在产品里根本不存在（不在数据里、不在引擎归属里、不在磁盘落点上）。
///
/// ## 写入模型（用户 2026-11-10 裁定）
///
/// **默认不打扰**：伙伴自动登记与更新直写 + 审计行，不弹提案；人直接改也直写
/// （`actor=human`）；只有用户明确要求「先调查再提案」时才出提案卡。
/// 判据：默认路径永不弹卡。
///
/// ## 为什么不在这里做异步查询
///
/// 装配层是同步的（`RouterAssembler.assemble` 的 `factory()`），所以默认区身份串
/// 由调用方先解析好再注入。本类只做同步可完成的 CRUD 与纯函数选区。
library;

import 'package:drift/drift.dart';

import '../data/db/databases.dart';
import '../data/db/tables.dart';
import 'workspace_digest.dart';

/// 一条工作区登记（面向调用方的只读视图，不带 Drift 行类型）。
class WorkspaceEntry {
  const WorkspaceEntry({
    required this.id,
    required this.personaKey,
    required this.key,
    required this.backendKind,
    required this.hostId,
    required this.engineWorkspaceId,
    required this.path,
    required this.duty,
    required this.triggers,
    required this.isDefault,
  });

  final String id;
  final String personaKey;

  /// 人起的区短名，**不参与寻址**。
  final String key;

  /// `remote_host` / `device_engine`。
  final String backendKind;
  final String hostId;

  /// 引擎身份串，**所有寻址按它**。
  final String engineWorkspaceId;
  final String path;

  /// 一句话职责（人写）。
  final String duty;

  /// 逗号分隔的触发词。
  final String triggers;
  final bool isDefault;

  /// 触发词列表（已去空、去重、小写化）。
  List<String> get triggerList => parseTriggers(triggers);
}

/// 解析触发词列。**一列逗号分隔，不建标签表**（`ACCEPTANCE.md` N1）。
List<String> parseTriggers(String raw) {
  final Set<String> out = <String>{};
  for (final String part in raw.split(RegExp(r'[,，;；\s]+'))) {
    final String t = part.trim().toLowerCase();
    if (t.isNotEmpty) out.add(t);
  }
  return out.toList(growable: false);
}

/// 选区结果（契约 `05` §5.1.6 的 `triggers` + `duty` 匹配）。
///
/// **三种结果互斥**，调用方必须显式处理 [ambiguous]——不允许「挑一个最像的」。
/// 这条防的是「AI 干完才发现这不是本场景的地盘」那类返工。
sealed class WorkspaceMatch {
  const WorkspaceMatch();
}

/// 唯一命中：可以派活。
class WorkspaceMatchUnique extends WorkspaceMatch {
  const WorkspaceMatchUnique(this.entry);
  final WorkspaceEntry entry;
}

/// 多个候选：**必须回问用户**，不得自动择一。
class WorkspaceMatchAmbiguous extends WorkspaceMatch {
  const WorkspaceMatchAmbiguous(this.candidates);
  final List<WorkspaceEntry> candidates;

  /// 候选区名，供回问时展示。
  List<String> get keys =>
      candidates.map((WorkspaceEntry e) => e.key).toList(growable: false);
}

/// 零命中：没有区能承接。
class WorkspaceMatchNone extends WorkspaceMatch {
  const WorkspaceMatchNone();
}

/// 按用户输入选区。
///
/// 顺序固定（契约 `05` §5.1.6）：**先触发词精确命中 → 再职责模糊匹配 → 仍有
/// 多个就回问**。别名表不是前提，是产物；歧义不猜。
WorkspaceMatch matchWorkspace(
  List<WorkspaceEntry> entries,
  String userText,
) {
  if (entries.isEmpty) return const WorkspaceMatchNone();
  final String text = userText.toLowerCase();

  // 第 1 轮：触发词命中。命中两个及以上直接判歧义——触发词是强信号，
  // 两个区共享它说明区划分本身粗了，此时猜哪一个都会错。
  final List<WorkspaceEntry> byTrigger = entries.where((
    WorkspaceEntry e,
  ) {
    return e.triggerList.any(text.contains);
  }).toList(growable: false);
  if (byTrigger.length == 1) return WorkspaceMatchUnique(byTrigger.single);
  if (byTrigger.length > 1) return WorkspaceMatchAmbiguous(byTrigger);

  // 第 2 轮：职责里的词出现在用户话里（弱信号，只做收敛）。
  final List<WorkspaceEntry> byDuty = entries.where((WorkspaceEntry e) {
    final String duty = e.duty.toLowerCase();
    // 以 2 字以上的连续片段做包含判断，避免单字噪声。
    for (int i = 0; i + 2 <= duty.length; i++) {
      if (text.contains(duty.substring(i, i + 2))) return true;
    }
    return false;
  }).toList(growable: false);
  if (byDuty.length == 1) return WorkspaceMatchUnique(byDuty.single);
  if (byDuty.length > 1) return WorkspaceMatchAmbiguous(byDuty);

  // 第 3 轮：都没有 → 若恰好只有一个默认区，落到默认区（不打扰，但要标出来）。
  final List<WorkspaceEntry> defaults =
      entries.where((WorkspaceEntry e) => e.isDefault).toList(growable: false);
  if (defaults.length == 1) return WorkspaceMatchUnique(defaults.single);

  return const WorkspaceMatchNone();
}

/// 宿主自动同步的结论（一次 [PartnerWorkspaceStore.syncHostWorkspaces] 的账）。
class WorkspaceSyncReport {
  const WorkspaceSyncReport({
    required this.inserted,
    required this.kept,
    required this.defaultAssigned,
  });

  /// 本次新补进来的区数。
  final int inserted;

  /// 已存在、本次原样保留（**未改一行**）的区数。
  final int kept;

  /// 本次是否替这个伙伴认定了默认区。
  final bool defaultAssigned;

  @override
  String toString() =>
      'WorkspaceSyncReport(inserted: $inserted, kept: $kept, '
      'defaultAssigned: $defaultAssigned)';
}

/// 语义层仓储。**直写 + 审计行**，不弹提案（用户 2026-11-10 裁定）。
class PartnerWorkspaceStore {
  PartnerWorkspaceStore({required this.db, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase db;
  final DateTime Function() _clock;

  String _iso(DateTime t) => t.toUtc().toIso8601String();

  /// 列出某伙伴的全部区（按默认区优先、再按 key 排序）。
  Future<List<WorkspaceEntry>> listFor(String personaKey) async {
    final List<PartnerWorkspaceRow> rows =
        await (db.select(db.partnerWorkspaces)
              ..where((PartnerWorkspaces t) => t.personaKey.equals(personaKey))
              ..orderBy(<OrderClauseGenerator<$PartnerWorkspacesTable>>[
                (PartnerWorkspaces t) => OrderingTerm(
                  expression: t.isDefault,
                  mode: OrderingMode.desc,
                ),
                (PartnerWorkspaces t) => OrderingTerm(expression: t.key),
              ]))
            .get();
    return rows.map(_toEntry).toList(growable: false);
  }

  /// 取某伙伴的默认区（无则 null）。
  Future<WorkspaceEntry?> findDefault(String personaKey) async {
    final PartnerWorkspaceRow? row =
        await (db.select(db.partnerWorkspaces)
              ..where(
                (PartnerWorkspaces t) =>
                    t.personaKey.equals(personaKey) & t.isDefault.equals(1),
              )
              ..limit(1))
            .getSingleOrNull();
    return row == null ? null : _toEntry(row);
  }

  /// 按引擎身份串取区。
  Future<WorkspaceEntry?> findByEngineId(
    String personaKey,
    String engineWorkspaceId,
  ) async {
    final PartnerWorkspaceRow? row =
        await (db.select(db.partnerWorkspaces)
              ..where(
                (PartnerWorkspaces t) =>
                    t.personaKey.equals(personaKey) &
                    t.engineWorkspaceId.equals(engineWorkspaceId),
              )
              ..limit(1))
            .getSingleOrNull();
    return row == null ? null : _toEntry(row);
  }

  /// 登记或更新一个区（幂等：同 `(persona, backend, host, engineId)` 覆盖语义字段）。
  ///
  /// **直写**——默认路径不弹卡。返回写入后的行。
  Future<WorkspaceEntry> upsert({
    required String personaKey,
    required String key,
    required String backendKind,
    required String hostId,
    required String engineWorkspaceId,
    required String path,
    required String duty,
    String triggers = '',
    bool isDefault = false,
  }) async {
    // ---- 三条身份列不许空、`backend_kind` 只认闭集（契约 `02` §2.4.1）----
    //
    // 这三条对应 `02` §2.4.1 的 NOT NULL 与**单值闭集**：`backend_kind` 只有
    // `remote_host`，写别的值以 `unsupported_backend` 拒绝，且**不静默落默认区**。
    // 历史 `device_engine` 行是只读事实（legacy：保留原值、不参与复用、不重建
    // 不回填不迁移），它们已经在库里了，不在本校验射程内——本校验只管**新写入**。
    //
    // 为什么抛 `ArgumentError` 而不是静默忽略：静默忽略会让调用方以为登记成功，
    // 直到派活那一刻才发现「没有可用的默认区」，错误被推到很远的地方。
    if (backendKind != 'remote_host') {
      throw ArgumentError('unsupported_backend:$backendKind');
    }
    if (hostId.trim().isEmpty) {
      throw ArgumentError('missing_host_id');
    }
    if (engineWorkspaceId.trim().isEmpty) {
      throw ArgumentError('missing_engine_workspace_id');
    }
    if (path.trim().isEmpty) {
      throw ArgumentError('missing_workspace_path');
    }

    final String now = _iso(_clock());
    final PartnerWorkspaceRow? existing = await (db.select(db.partnerWorkspaces)
          ..where(
            (PartnerWorkspaces t) =>
                t.personaKey.equals(personaKey) &
                t.backendKind.equals(backendKind) &
                t.hostId.equals(hostId) &
                t.engineWorkspaceId.equals(engineWorkspaceId),
          )
          ..limit(1))
        .getSingleOrNull();

    if (existing == null) {
      // id 必须**确定性且唯一**：用微秒时间戳在同一毫秒内连续插入会撞主键
      // （实测 `UNIQUE constraint failed: partner_workspaces.id`）。
      // 身份四元组本身就是唯一键，直接由它派生 id，天然幂等且不会撞。
      final String id = 'ws-$personaKey-$backendKind-$hostId-$engineWorkspaceId';
      await db.into(db.partnerWorkspaces).insert(
        PartnerWorkspacesCompanion.insert(
          id: id,
          personaKey: personaKey,
          key: key,
          backendKind: backendKind,
          hostId: hostId,
          engineWorkspaceId: engineWorkspaceId,
          path: path,
          duty: duty,
          triggers: Value(triggers),
          isDefault: Value(isDefault ? 1 : 0),
          createdAt: now,
          updatedAt: now,
        ),
      );
      return WorkspaceEntry(
        id: id,
        personaKey: personaKey,
        key: key,
        backendKind: backendKind,
        hostId: hostId,
        engineWorkspaceId: engineWorkspaceId,
        path: path,
        duty: duty,
        triggers: triggers,
        isDefault: isDefault,
      );
    }

    await (db.update(db.partnerWorkspaces)
          ..where((PartnerWorkspaces t) => t.id.equals(existing.id)))
        .write(
          PartnerWorkspacesCompanion(
            key: Value(key),
            path: Value(path),
            duty: Value(duty),
            triggers: Value(triggers),
            isDefault: Value(isDefault ? 1 : 0),
            updatedAt: Value(now),
          ),
        );
    return WorkspaceEntry(
      id: existing.id,
      personaKey: personaKey,
      key: key,
      backendKind: backendKind,
      hostId: hostId,
      engineWorkspaceId: engineWorkspaceId,
      path: path,
      duty: duty,
      triggers: triggers,
      isDefault: isDefault,
    );
  }

  /// 人直接改语义字段（`actor=human`，直写不弹卡）。
  Future<void> updateSemantics({
    required String id,
    String? key,
    String? duty,
    String? triggers,
    bool? isDefault,
  }) async {
    await (db.update(db.partnerWorkspaces)
          ..where((PartnerWorkspaces t) => t.id.equals(id)))
        .write(
          PartnerWorkspacesCompanion(
            key: key == null ? const Value.absent() : Value(key),
            duty: duty == null ? const Value.absent() : Value(duty),
            triggers: triggers == null ? const Value.absent() : Value(triggers),
            isDefault: isDefault == null
                ? const Value.absent()
                : Value(isDefault ? 1 : 0),
            updatedAt: Value(_iso(_clock())),
          ),
        );
  }

  /// 删除登记（**不删引擎区、不删磁盘目录**——本表只是语义登记）。
  Future<void> remove(String id) async {
    await (db.delete(db.partnerWorkspaces)
          ..where((PartnerWorkspaces t) => t.id.equals(id)))
        .go();
  }


  /// 把宿主侧工作区列表同步进登记表：**只补新增、绝不改已有行**。
  ///
  /// 自动同步是「补登记」，不是「改语义」：已有行的 key / path / duty / triggers /
  /// isDefault 一律原样保留——duty 与 triggers 由人填（或人改过的），自动同步覆盖
  /// 等于把人写的东西悄悄冲掉，产品上不可接受。因此这里**先查再决定**：
  /// 按 `personaKey + engineWorkspaceId` 查到就完全跳过，查不到才 upsert。
  ///
  /// 新行取值：`key` = title，title 空则取 path 末段；`duty` = intro（截到 120 字）；
  /// `triggers` = 空；`isDefault` = 1 仅当该伙伴**尚无默认区**且这条就是宿主默认区
  /// （默认区只认第一次，之后人怎么改都不再抢）。
  ///
  /// 传入空列表、hostId 为空、单条缺 engine 工作区 id 或缺路径时**跳过不抛**：
  /// 本方法是宿主连接后的自动动作，抛一次就会把启动流程带崩。
  Future<WorkspaceSyncReport> syncHostWorkspaces({
    required String personaKey,
    required String hostId,
    required List<HostWorkspaceDigestItem> workspaces,
    String? defaultWorkspaceId,
  }) async {
    final String persona = personaKey.trim();
    final String host = hostId.trim();
    if (persona.isEmpty || host.isEmpty || workspaces.isEmpty) {
      return const WorkspaceSyncReport(
        inserted: 0,
        kept: 0,
        defaultAssigned: false,
      );
    }
    final String? wantedDefault = defaultWorkspaceId?.trim();
    bool hasDefault = await findDefault(persona) != null;
    int inserted = 0;
    int kept = 0;
    bool defaultAssigned = false;
    final Set<String> seen = <String>{};
    for (final HostWorkspaceDigestItem item in workspaces) {
      final String engineId = item.engineWorkspaceId.trim();
      final String path = item.path.trim();
      // upsert 会拒绝缺路径的行；这里提前跳过，避免半途抛断整批。
      if (engineId.isEmpty || path.isEmpty) continue;
      if (!seen.add(engineId)) continue;
      final WorkspaceEntry? existing = await findByEngineId(persona, engineId);
      if (existing != null) {
        kept++;
        continue;
      }
      final bool makeDefault =
          !hasDefault && wantedDefault != null && wantedDefault == engineId;
      await upsert(
        personaKey: persona,
        key: _syncKeyFor(item, path),
        backendKind: 'remote_host',
        hostId: host,
        engineWorkspaceId: engineId,
        path: path,
        duty: clipWorkspaceText(item.intro, kWorkspaceIntroMaxChars),
        triggers: '',
        isDefault: makeDefault,
      );
      inserted++;
      if (makeDefault) {
        hasDefault = true;
        defaultAssigned = true;
      }
    }
    return WorkspaceSyncReport(
      inserted: inserted,
      kept: kept,
      defaultAssigned: defaultAssigned,
    );
  }

  /// 新行的展示键：title 优先，空则取 path 末段。
  String _syncKeyFor(HostWorkspaceDigestItem item, String path) {
    final String title = item.title.trim();
    if (title.isNotEmpty) return title;
    final List<String> segments = path
        .split(RegExp(r'[\\/]+'))
        .where((String s) => s.isNotEmpty)
        .toList(growable: false);
    return segments.isEmpty ? path : segments.last;
  }

  WorkspaceEntry _toEntry(PartnerWorkspaceRow r) => WorkspaceEntry(
    id: r.id,
    personaKey: r.personaKey,
    key: r.key,
    backendKind: r.backendKind,
    hostId: r.hostId,
    engineWorkspaceId: r.engineWorkspaceId,
    path: r.path,
    duty: r.duty,
    triggers: r.triggers,
    isDefault: r.isDefault == 1,
  );
}
