/// 资料入库与笔记挂载的共用业务操作（契约 `12` §12.6.3、`09` §9.6.3）。
///
/// ## 为什么抽到这里
///
/// 「添加资料」原本写在 `lib/app/records_page.dart` 的 `_addMaterial` 里：查重、
/// 写热层原件、登记资料行三步揉在一个页面回调里。手机 Worker 的「存入资料库」
/// 工具要做的是**同一件事**，复制一份就会立刻出现两套查重口径——一处按
/// `contentSha256` 复用，一处不看哈希直接插一行。所以三步抽成 [MaterialIntake]，
/// 页面与工具都只调它。
///
/// ## 三条纪律
///
/// 1. **一份原件**：同内容（sha256 相同）在用户资料库可见条目中只留一行，第二次
///    调用返回既有行并标 `reused: true`，不新增行、不重写文件
///    （`FileStorageService.storeHotFile` 本身就是 CAS 写入）；笔记专用原件不算
///    已收藏，明确入库时另建可见条目。
/// 2. **提交后通知**：列表刷新靠域事件，事件必须在事务提交之后发。写文件时
///    提前发一次会让列表在「行还没插进去」时重查一遍，看到的是旧列表。
/// 3. **写前复查**：查重在事务内再做一次。两次 intake 并发时，先到的那次提交，
///    后到的那次在事务里看到已有行就直接复用它，不会插出第二行。
library;

import 'dart:async';

import 'package:drift/drift.dart';

import '../../core/events/partner_domain_event_bus.dart';
import '../../data/db/record_tables_v2.dart';
import '../../data/db/databases.dart';
import '../../data/db/tables.dart' show AttachmentRefs;
import '../../data/repositories/attachment_refs_repository.dart';
import '../../data/repositories/file_library_repository.dart';
import 'file_storage_service.dart';

/// 本次本机任务能用的一个附件（按用户提交顺序，序号从 1 起）。
///
/// **字节已经在内存里**：它来自用户这一轮真实提交的批次，不是模型给的路径。
class MaterialAttachment {
  const MaterialAttachment({
    required this.name,
    required this.bytes,
    this.mime = '',
    this.collectionAuthorized = false,
  });

  final String name;
  final Uint8List bytes;
  final String mime;

  /// 只由手机提交入口依据用户原始输入写入，模型不能修改。
  final bool collectionAuthorized;

  bool get isEmpty => bytes.isEmpty;
}

/// 本机任务执行期的绑定（由壳侧在派活时写死，模型改不了）。
///
/// 三个字段回答「这次执行是谁」：哪个任务、哪篇笔记、哪个版本。工具只读它们，
/// 不接受模型自带的任务 id 或记录 id 作为写入目标。
class LocalMaterialBinding {
  const LocalMaterialBinding({
    required this.assignmentId,
    this.noteRecordId,
    this.noteVersion,
  });

  final String assignmentId;

  /// 用户在本轮指定的笔记（壳侧已核实唯一且有效）。
  final String? noteRecordId;

  /// 指定笔记的版本（乐观并发基线）。
  final int? noteVersion;
}

/// 本次批次附件的取件口。
///
/// 只按 [assignmentId] 取「这一条本机任务被绑定的那批」——不按会话猜，
/// 也不在进程里留一份会被下一次派活复用的全局缓存。
abstract interface class MaterialAttachmentSource {
  List<MaterialAttachment> attachmentsFor(String assignmentId);
}

/// 永远没有附件的来源（桌面环境与未注入装配时的诚实默认）。
class EmptyMaterialAttachmentSource implements MaterialAttachmentSource {
  const EmptyMaterialAttachmentSource();

  @override
  List<MaterialAttachment> attachmentsFor(String assignmentId) =>
      const <MaterialAttachment>[];
}

/// 当前本机任务 id 的 zone 键。
const Object _kLocalAssignmentZoneKey = #dshpartnerLocalAssignmentId;

/// 在「这一条本机任务」的作用域里跑一段代码。
///
/// 工具要靠它知道「现在是谁在调我」：附件批次、目标笔记、版本基线都按任务绑定。
/// 用 zone 而不是进程全局变量，是为了让两条并行本机任务各看各的附件。
Future<T> runWithLocalAssignment<T>(String assignmentId, Future<T> Function() body) {
  return runZoned<Future<T>>(() async => body(), zoneValues: <Object?, Object?>{
    _kLocalAssignmentZoneKey: assignmentId,
  });
}

/// 当前正在跑的本机任务 id（不在任务执行期时为 null）。
String? get currentLocalAssignmentId =>
    Zone.current[_kLocalAssignmentZoneKey] as String?;

/// 本机任务与本批附件、目标笔记的进程内绑定表。
///
/// ## 生命周期就是「这一条任务」
///
/// 派活时 [bind]，执行结束（成功、失败、取消都算）时 [release]。不清理的话，
/// 上一次派活的截图会在下一次派活里继续可见——那正是「按会话猜附件」的失败形态。
///
/// ## 为什么字节也留在这里
///
/// 聊天附件在用户提交时就已经在内存里；把它再写一份到磁盘只会多出一个要清理的
/// 落点。绑定表只活一次任务，内存占用是这一批附件的大小。
class BoundMaterialAttachments implements MaterialAttachmentSource {
  final Map<String, LocalMaterialBinding> _bindings =
      <String, LocalMaterialBinding>{};
  final Map<String, List<MaterialAttachment>> _attachments =
      <String, List<MaterialAttachment>>{};

  /// 绑定一次本机任务。同一 assignmentId 重复绑定会覆盖（重开续办时换新批次）。
  void bind({
    required LocalMaterialBinding binding,
    required List<MaterialAttachment> attachments,
  }) {
    final String id = binding.assignmentId.trim();
    if (id.isEmpty) return;
    _bindings[id] = binding;
    _attachments[id] = List<MaterialAttachment>.unmodifiable(attachments);
  }

  /// 取本次任务的绑定（没有则返回空绑定的任务 id，不猜）。
  LocalMaterialBinding bindingOf(String assignmentId) =>
      _bindings[assignmentId.trim()] ??
      LocalMaterialBinding(assignmentId: assignmentId.trim());

  @override
  List<MaterialAttachment> attachmentsFor(String assignmentId) =>
      _attachments[assignmentId.trim()] ?? const <MaterialAttachment>[];

  /// 释放一条任务的全部绑定（执行结束必调）。
  void release(String assignmentId) {
    final String id = assignmentId.trim();
    if (id.isEmpty) return;
    _bindings.remove(id);
    _attachments.remove(id);
  }

  /// 进程级一份（装配点与工具共用同一实例）。
  static final BoundMaterialAttachments shared = BoundMaterialAttachments();
}

/// 资料库条目的类型闭集（`12` §12.6.3 的四值：`pdf` / `image` / `html` / `other`）。
///
/// 只按**名字与 MIME** 判，不看内容：资料库的类型是给列表分组与图标用的，
/// 不是安全判据。判错最多是图标不对，判不出来的落 `other`。
String fileLibraryTypeOf(String name, String mime) {
  final String lower = name.toLowerCase();
  final String lowerMime = mime.toLowerCase();
  if (lower.endsWith('.pdf') || lowerMime == 'application/pdf') return 'pdf';
  if (lowerMime.startsWith('image/') ||
      RegExp(r'\.(jpg|jpeg|png|webp|gif|heic|heif|bmp)$').hasMatch(lower)) {
    return 'image';
  }
  if (lowerMime == 'text/html' || lower.endsWith('.html') || lower.endsWith('.htm')) {
    return 'html';
  }
  return 'other';
}

/// 一次入库的结果。
class MaterialIntakeResult {
  const MaterialIntakeResult({
    required this.code,
    this.entry,
    this.reused = false,
  });

  /// 稳定码：`ok` / `empty` / `write_failed`。
  final String code;

  /// 落库或复用的那一行（`ok` 时非空）。
  final FileLibraryEntryV2Row? entry;

  /// 是否复用了已有行（同内容第二次入库）。
  final bool reused;

  bool get ok => code == 'ok' && entry != null;
}

/// 明确入库的两种用户意图，避免调用方把自动来源写成资料库来源。
enum MaterialIntakeOrigin {
  manual(FileLibrarySource.manual),
  partner(FileLibrarySource.partner);

  const MaterialIntakeOrigin(this.source);

  final String source;
}

/// 资料入库（查重 + 写原件 + 登记）。
class MaterialIntake {
  MaterialIntake({
    required this.database,
    required this.storage,
    DateTime Function()? clock,
    String Function()? idFactory,
  }) : _clock = clock ?? DateTime.now,
       // ignore: prefer_initializing_formals —— 字段私有、参数公开，不能直接同步。
       _idFactory = idFactory;

  final RecordsDatabase database;
  final FileStorageService storage;
  final DateTime Function() _clock;
  final String Function()? _idFactory;

  int _sequence = 0;

  String _newId() {
    final String custom = _idFactory?.call().trim() ?? '';
    if (custom.isNotEmpty) return custom;
    _sequence += 1;
    return 'fl-${_clock().microsecondsSinceEpoch}-$_sequence';
  }

  /// 把一段字节存进资料库。
  ///
  /// 同内容已有未删除且属于用户资料库的行时直接复用（`reused: true`），
  /// 不写第二份原件、不插第二行；只挂在笔记里的附件不算已收藏。
  Future<MaterialIntakeResult> intakeBytes({
    required Uint8List bytes,
    required String fileName,
    String mime = '',
    MaterialIntakeOrigin origin = MaterialIntakeOrigin.manual,
  }) async {
    if (bytes.isEmpty) return const MaterialIntakeResult(code: 'empty');
    final String name = fileName.trim().isEmpty ? '未命名文件' : fileName.trim();
    final String sha = FileStorageService.computeSha256(bytes);
    final FileLibraryEntryV2Row? existing = await _findLiveBySha(sha);
    if (existing != null) {
      return MaterialIntakeResult(code: 'ok', entry: existing, reused: true);
    }

    final HotFileStorageResult stored = await storage.storeHotFile(
      bytes,
      name,
      notify: false,
    );
    final DateTime now = _clock();
    final String id = _newId();
    final FileLibraryEntryV2Row? row = await database.transaction(() async {
      // 事务内复查：并发的第二次入库会在这里看到先到的那一行。
      final FileLibraryEntryV2Row? race = await _findLiveBySha(sha);
      if (race != null) return race;
      await database
          .into(database.fileLibraryEntriesV2)
          .insert(
            FileLibraryEntriesV2Companion.insert(
              id: id,
              title: name,
              fileType: Value<String>(fileLibraryTypeOf(name, mime)),
              contentSha256: sha,
              originalFileName: Value<String>(name),
              originalFileUri: Value<String>(stored.uri),
              originalFileSize: Value<int>(bytes.length),
              source: Value<String>(origin.source),
              createdAt: now,
              updatedAt: now,
            ),
            mode: InsertMode.insertOrIgnore,
          );
      return _findLiveBySha(sha);
    });
    if (row == null) return const MaterialIntakeResult(code: 'write_failed');
    // **提交之后**才通知：提前发会让列表在行还没插进去时重查一遍。
    PartnerDomainEventBus.shared.emit(
      FileLibraryChangedEvent(documentId: row.id, occurredAt: now),
    );
    return MaterialIntakeResult(code: 'ok', entry: row, reused: row.id != id);
  }

  Future<FileLibraryEntryV2Row?> _findLiveBySha(String sha) =>
      (database.select(database.fileLibraryEntriesV2)
            ..where((FileLibraryEntriesV2 t) => t.contentSha256.equals(sha))
            ..where((FileLibraryEntriesV2 t) => t.deletedAt.isNull())
            ..where(
              (FileLibraryEntriesV2 t) =>
                  t.source.isIn(FileLibrarySource.visible),
            )
            ..limit(1))
          .getSingleOrNull();
}

/// 一次挂载/摘除的结果。
class MaterialLinkResult {
  const MaterialLinkResult({required this.code, this.entry, this.version});

  /// 稳定码：`ok` / `record_not_found` / `not_a_note` / `library_missing` /
  /// `library_deleted` / `version_conflict` / `attach_failed`。
  final String code;

  final FileLibraryEntryV2Row? entry;

  /// 目标笔记当前的版本（`ok` 与 `version_conflict` 时给值）。
  final int? version;

  bool get ok => code == 'ok';
}

/// 笔记与资料的引用关系（**只写引用，不动正文，不碰原件**）。
///
/// ## 为什么挂之前要读笔记行
///
/// 引用表的 `record_id` 只是一个字符串，写进去时不会有人问「这条笔记还在吗」。
/// 目标笔记被删掉之后再挂，就留下一条永远点不开的引用。所以这里先读笔记行：
/// 不存在、不是笔记类型、版本对不上，一律不写引用并如实回码。
///
/// ## 为什么不改正文
///
/// 「挂一份资料」是关系，不是内容。改正文会让用户正在编辑的稿子被后台覆盖
/// （契约 §12.15 的读改写纪律）；引用写的是另一张表，与正文互不影响。
class NoteMaterialLinker {
  NoteMaterialLinker({
    required this.database,
    AttachmentRefsRepository? refs,
  }) : _refs = refs ?? AttachmentRefsRepository(database);

  final RecordsDatabase database;
  final AttachmentRefsRepository _refs;

  /// 把资料 [libraryId] 挂到笔记 [recordId]。
  ///
  /// [expectedVersion] 给值时按乐观并发校验：笔记版本变了就回 `version_conflict`，
  /// 由调用方决定是否重读后再挂（重试不会重复挂，引用表是复合主键）。
  Future<MaterialLinkResult> attach({
    required String recordId,
    required String libraryId,
    int? expectedVersion,
  }) async {
    final RecordV2Row? record = await _readLiveRecord(recordId);
    if (record == null) return const MaterialLinkResult(code: 'record_not_found');
    if (record.typeKey != 'note') {
      return MaterialLinkResult(code: 'not_a_note', version: record.version);
    }
    if (expectedVersion != null && expectedVersion != record.version) {
      return MaterialLinkResult(code: 'version_conflict', version: record.version);
    }
    final FileLibraryEntryV2Row? file = await _readFile(libraryId);
    if (file == null) return const MaterialLinkResult(code: 'library_missing');
    if (file.deletedAt != null) {
      return MaterialLinkResult(code: 'library_deleted', entry: file);
    }
    final bool linked = await _refs.attach(
      recordId: record.id,
      attachmentId: file.id,
    );
    if (!linked) return const MaterialLinkResult(code: 'library_missing');
    // 读回确认：写成功但读不回来等于没挂上（下一次打开笔记就看不见）。
    final List<String> ids = await _refs.listFor(record.id);
    if (!ids.contains(file.id)) {
      return MaterialLinkResult(code: 'attach_failed', version: record.version);
    }
    return MaterialLinkResult(
      code: 'ok',
      entry: file,
      version: record.version,
    );
  }

  /// 摘掉一条引用（幂等）。**只影响这一篇**，不动资料行、不动别的笔记。
  Future<bool> detach({required String recordId, required String libraryId}) async {
    await _refs.detach(recordId: recordId, attachmentId: libraryId);
    final List<String> ids = await _refs.listFor(recordId);
    return !ids.contains(libraryId);
  }

  /// 这篇笔记挂着的全部资料行（**含已软删的**，由界面决定怎么提示）。
  Future<List<FileLibraryEntryV2Row>> referencedFiles(String recordId) async {
    final List<String> ids = await _refs.listFor(recordId);
    if (ids.isEmpty) return const <FileLibraryEntryV2Row>[];
    final List<FileLibraryEntryV2Row> rows =
        await (database.select(database.fileLibraryEntriesV2)
              ..where((FileLibraryEntriesV2 t) => t.id.isIn(ids)))
            .get();
    final Map<String, FileLibraryEntryV2Row> byId =
        <String, FileLibraryEntryV2Row>{
          for (final FileLibraryEntryV2Row row in rows) row.id: row,
        };
    return <FileLibraryEntryV2Row>[
      // 顺序跟着引用表（按 id 升序），保证两次导出可复现。
      for (final String id in ids)
        if (byId[id] != null) byId[id]!,
    ];
  }

  /// 一条资料被多少篇笔记引用（删除前的影响提示用）。
  Future<int> referenceCount(String libraryId) async {
    final List<AttachmentRefRow> rows = await (database.select(database.attachmentRefs)
          ..where((AttachmentRefs t) => t.attachmentId.equals(libraryId)))
        .get();
    return rows.length;
  }

  Future<RecordV2Row?> _readLiveRecord(String recordId) =>
      (database.select(database.recordsV2)
            ..where((RecordsV2 t) => t.id.equals(recordId))
            ..where((RecordsV2 t) => t.deletedAt.isNull())
            ..limit(1))
          .getSingleOrNull();

  Future<FileLibraryEntryV2Row?> _readFile(String id) =>
      (database.select(database.fileLibraryEntriesV2)
            ..where((FileLibraryEntriesV2 t) => t.id.equals(id))
            ..limit(1))
          .getSingleOrNull();
}
