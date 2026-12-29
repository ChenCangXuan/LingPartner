/// 心智 MD 的存储门面：原子写、回读校验、同 persona 串行、journal 记账、
/// 遗忘、未决对象清理、启动崩溃恢复与只读查询
/// （契约 `04` §4.3.3、§4.3.4、§4.3.8、§4.9.2）。
///
/// 本文件为对外门面（Facade），对外签名、文件格式与行为保持完全不变；
/// 底层实现按职责拆至 `store/` 下的内部协作者：
/// - `store/memory_fs_atomic.dart`：原子写与 fsync、串行锁、快照、journal；
/// - `store/memory_write_ops.dart`：写入、共享画像写入、移入回收站删除；
/// - `store/memory_forget_ops.dart`：遗忘与未决对象批量转正；
/// - `store/memory_repair_ops.dart`：启动崩溃恢复与坏对象隔离；
/// - `store/memory_query_ops.dart`：读取、列举、检索打分、未决视图与巡检审计；
/// - `store/memory_store_models.dart`：辅助值对象与事件常量。
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'memory_path_jail.dart';
import 'memory_write_validator.dart';
import 'store/memory_forget_ops.dart';
import 'store/memory_fs_atomic.dart';
import 'store/memory_query_ops.dart';
import 'store/memory_repair_ops.dart';
import 'store/memory_store_models.dart';
import 'store/memory_write_ops.dart';

export 'store/memory_query_ops.dart'
    show MemorySearchMatch, MemorySearchMatcher;
export 'store/memory_store_models.dart';

/// 心智 MD 写入与查询门面。每个 persona 一把串行锁（§4.3.4）。
class MemoryStore {
  MemoryStore({
    required this.personasRoot,
    required this.jail,
    this.sharedUserRoot,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final String personasRoot;
  final MemoryPathJail jail;

  /// 用户共享连续域根（如 `<filesDir>/user`），承载跨伙伴共享的每日画像。
  final String? sharedUserRoot;

  bool get hasSharedUserRoot => (sharedUserRoot ?? '').trim().isNotEmpty;

  final DateTime Function() _clock;

  final Map<String, int> _writeVersions = <String, int>{};
  final List<void Function(String personaKey)> _writeListeners =
      <void Function(String personaKey)>[];
  final List<void Function(String personaKey, String objectId)>
      _forgetListeners = <void Function(String personaKey, String objectId)>[];

  Future<void> Function(File temp, String content)? _writeHook;

  late final MemoryFsAtomic _fs = MemoryFsAtomic(
    personasRoot: personasRoot,
    clock: _clock,
    isDerivedSnapshotObjectFn: _isDerivedSnapshotObject,
  );

  late final MemoryWriteOps _writeOps = MemoryWriteOps(
    personasRoot: personasRoot,
    jail: jail,
    sharedUserRoot: sharedUserRoot,
    clock: _clock,
    fs: _fs,
    resolveWriter: () => _writeHook ?? _writeAndFsync,
    validateWrite: _validateWrite,
    onWrite: _notifyWrite,
  );

  late final MemoryRepairOps _repairOps = MemoryRepairOps(
    personasRoot: personasRoot,
    clock: _clock,
    fs: _fs,
    quarantineCorrupt: _quarantineCorruptObject,
  );

  late final MemoryQueryOps _queryOps = MemoryQueryOps(
    personasRoot: personasRoot,
    jail: jail,
    sharedUserRoot: sharedUserRoot,
    clock: _clock,
    fs: _fs,
    repairOps: _repairOps,
  );

  late final MemoryForgetOps _forgetOps = MemoryForgetOps(
    personasRoot: personasRoot,
    clock: _clock,
    fs: _fs,
    writeOps: _writeOps,
    queryOps: _queryOps,
    onWrite: _notifyWrite,
    onForget: _notifyForget,
  );

  int writeVersion(String personaKey) => _writeVersions[personaKey] ?? 0;

  void addWriteListener(void Function(String personaKey) listener) {
    if (!_writeListeners.contains(listener)) {
      _writeListeners.add(listener);
    }
  }

  void removeWriteListener(void Function(String personaKey) listener) {
    _writeListeners.remove(listener);
  }

  void addForgetListener(
    void Function(String personaKey, String objectId) listener,
  ) {
    if (!_forgetListeners.contains(listener)) {
      _forgetListeners.add(listener);
    }
  }

  void removeForgetListener(
    void Function(String personaKey, String objectId) listener,
  ) {
    _forgetListeners.remove(listener);
  }

  void _notifyWrite(String personaKey) {
    _writeVersions[personaKey] = (_writeVersions[personaKey] ?? 0) + 1;
    for (final void Function(String) listener
        in List<void Function(String)>.of(_writeListeners)) {
      listener(personaKey);
    }
  }

  void _notifyForget(String personaKey, String objectId) {
    for (final void Function(String, String) listener
        in List<void Function(String, String)>.of(_forgetListeners)) {
      listener(personaKey, objectId);
    }
  }

  /// 落盘动作的测试缝：缺省走 [_writeAndFsync]，仅测试使用。
  @visibleForTesting
  void setWriteHookForTest(
    Future<void> Function(File temp, String content)? hook,
  ) {
    _writeHook = hook;
  }

  /// 串行执行一次写入（契约 `04` §4.3.8）。
  Future<MemoryWriteResult> write({
    required String personaKey,
    required String relativePath,
    required Map<String, Object?> frontMatter,
    required String body,
    required int existingRevision,
    bool supersedesSectionActive = false,
    MemoryValidationContextExtra? extra,
    String actorKind = 'consolidation',
    String note = '',
  }) =>
      _writeOps.write(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: body,
        existingRevision: existingRevision,
        supersedesSectionActive: supersedesSectionActive,
        extra: extra,
        actorKind: actorKind,
        note: note,
      );

  /// 读取用户共享画像 MD（`user/portrait/<date>.md`）。
  Future<String?> readSharedPortraitRaw(String relativePath) =>
      _queryOps.readSharedPortraitRaw(relativePath);

  /// 列出用户共享画像目录下的所有 `.md` 相对路径（`portrait/<YYYY-MM-DD>.md`）。
  Future<List<String>> listSharedPortraits() => _queryOps.listSharedPortraits();

  /// 向用户共享根目录写入 L4 画像快照（串行锁 + 原子写 + sha256 回读）。
  Future<MemoryWriteResult> writeSharedPortrait({
    required String sourcePersonaKey,
    required String relativePath,
    required Map<String, Object?> frontMatter,
    required String body,
    required int existingRevision,
    MemoryValidationContextExtra? extra,
  }) =>
      _writeOps.writeSharedPortrait(
        sourcePersonaKey: sourcePersonaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: body,
        existingRevision: existingRevision,
        extra: extra,
      );

  /// 读取一个心智对象的当前内容（回读/比对用）。
  Future<String?> readRaw(String personaKey, String relativePath) =>
      _queryOps.readRaw(personaKey, relativePath);

  /// 列出某个 area 下的全部对象文件（读取侧用）。
  Future<List<String>> listArea(String personaKey, MemoryArea area) =>
      _queryOps.listArea(personaKey, area);

  /// 列出某个 area 下的对象文件及其修改时间（只读元信息，不走写锁）。
  Future<List<({String relativePath, int mtimeMs})>> listAreaMeta(
    String personaKey,
    MemoryArea area,
  ) =>
      _queryOps.listAreaMeta(personaKey, area);

  /// persona 根目录是否存在（净差观察器的前置判断，不抛）。
  Future<bool> personaDirExists(String personaKey) =>
      _queryOps.personaDirExists(personaKey);

  /// 盘上全部对象的当前状态（净差观察器的输入，G4-1）。
  Future<List<MemoryObjectState>> objectStates(String personaKey) =>
      _queryOps.objectStates(personaKey);

  /// 当前人格的可遗忘对象清单（G7-3，「忘掉这件事」页的数据源）。
  Future<List<MemoryObjectBrief>> listObjects(String personaKey) =>
      _queryOps.listObjects(personaKey);

  /// 追加一条 journal 事件（串行落笔）。
  Future<void> appendEvent(String personaKey, JournalEvent event) =>
      _writeOps.appendEvent(personaKey, event);

  /// 删除一个心智对象：移入回收站，不直接 `File.delete`（G4-3）。
  Future<bool> deleteObject({
    required String personaKey,
    required String relativePath,
    String actorKind = 'manual',
    String note = 'trash',
  }) =>
      _writeOps.deleteObject(
        personaKey: personaKey,
        relativePath: relativePath,
        actorKind: actorKind,
        note: note,
      );

  /// 遗忘一个心智对象（G4-4）。
  Future<ForgetReport> forget({
    required String personaKey,
    required String objectId,
    required String requestedBy,
    Future<void> Function(String personaKey)? rebuildIndex,
  }) =>
      _forgetOps.forget(
        personaKey: personaKey,
        objectId: objectId,
        requestedBy: requestedBy,
        rebuildIndex: rebuildIndex,
      );

  /// 当前 journal 的最后一条事件（崩溃恢复的判据）。
  Future<String?> lastJournalLine(String personaKey) =>
      _fs.lastJournalLine(personaKey);

  /// 读 journal 事件（`since` 闭区间、`until` 开区间，坏行跳过不抛）。
  Future<List<JournalEvent>> readJournal(
    String personaKey, {
    DateTime? since,
    DateTime? until,
  }) =>
      _fs.readJournal(personaKey, since: since, until: until);

  /// 崩溃恢复（§4.3.3）：返回被修复的相对路径列表。
  Future<List<String>> repairOnStart(
    String personaKey,
    Iterable<String> relativePaths,
  ) =>
      _repairOps.repairOnStart(personaKey, relativePaths);

  /// 崩溃恢复的三档明细版（契约 `09` §9.4.4、`04` §4.3.3）。
  Future<MemoryRepairReport> repairOnStartDetailed(
    String personaKey,
    Iterable<String> relativePaths,
  ) =>
      _repairOps.repairOnStartDetailed(personaKey, relativePaths);

  /// 列出「等你决定去留」的可疑版本（契约 `09` §9.4.4 第 2 档只读出口）。
  Future<List<MemoryRepairOutcome>> pendingKeptUnsnapshotted(
    String personaKey,
  ) =>
      _queryOps.pendingKeptUnsnapshotted(personaKey);

  /// 只追加一行巡检审计（只写审计、不碰对象，带三键去重）。
  Future<void> recordInspectionAudit({
    required String personaKey,
    required String objectId,
    required String relativePath,
    required int revision,
    required String contentHash,
    required String note,
    String actorKind = 'system',
  }) =>
      _queryOps.recordInspectionAudit(
        personaKey: personaKey,
        objectId: objectId,
        relativePath: relativePath,
        revision: revision,
        contentHash: contentHash,
        note: note,
        actorKind: actorKind,
      );

  /// 批量转正当前「可疑版本」（`09` §9.4.4 第 2 档出口的批量形状）。
  Future<DismissUnresolvedResult> dismissUnresolvedObjects({
    required String personaKey,
    required Iterable<String> objectIds,
    String actorKind = 'system',
  }) =>
      _forgetOps.dismissUnresolvedObjects(
        personaKey: personaKey,
        objectIds: objectIds,
        actorKind: actorKind,
      );

  // ---------------------------------------------------------------------------
  // 内部协作者回调（兼保契约与接线符号锚点真实落于生产调用链）
  // ---------------------------------------------------------------------------

  Future<void> _validateWrite(
    MemoryWriteRequest request, {
    required MemoryValidationContext context,
    required MemoryPathJail? jail,
  }) =>
      MemoryWriteValidator.validate(request, context: context, jail: jail);

  Future<void> _writeAndFsync(File file, String content) =>
      _fs.writeAndFsync(file, content);

  static bool _isDerivedSnapshotObject(String objectId) =>
      MemoryFsAtomic.isDerivedSnapshotObject(objectId);

  Future<MemoryRepairOutcome> _quarantineCorruptObject(
    String personaKey,
    String display,
    File file,
  ) =>
      _repairOps.quarantineCorruptObject(personaKey, display, file);
}
