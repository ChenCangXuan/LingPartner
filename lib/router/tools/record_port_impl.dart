/// T2 记录读写端口的生产实现（契约 `02` §2.2.2B T2；验收 T12/T13/T14、RW-23）。
///
/// ## 这一层补的是什么
///
/// 到 2026-11-04 为止，`RouterService` 的工具面里 T2 装的还是 `AbsentRecordPort`：
/// 模型能问「今天有什么任务」，但问「我上次那篇关于 Flutter 布局的笔记写了什么」
/// 会得到稳定码 `no_port:T2`。任务域通、记录域不通，用户感受到的是
/// **伙伴只会记得待办，不记得我写下来的东西**。
///
/// ## 四条纪律（每条都有可执行形式）
///
/// 1. **写走门禁**：所有写入经 [RecordRepository]，它持有 `RecordTypeGate`
///    与 `FolderPathRules`。本文件**不直接碰 drift**——绕过去就等于把
///    T12（未注册 type 拒绝）与 T13（folderPath 校验）的判据本体拆了。
/// 2. **写须先读**（`12` §12.15）：端口侧每个写方法第一件事是
///    `context.enforceReadFirst()`；仓储的 `ReadGuard` 会再查一遍。
/// 3. **未知键拒绝**（fail-closed）：模型多传一个契约里没有的字段，
///    静默丢掉会让它以为写成功了。拒绝时给键名（键名是 schema 面的事实）。
/// 4. **id 是字符串**：记录 id 本来就是 `String`（与任务表的整数相反），
///    所以这里**没有**任务端口那种 id 转换——转换越少越好。
library;

import 'dart:convert';

import '../../business/folder_path.dart';
import '../../business/record_gate.dart';
import '../../business/record_repository.dart';
import '../../data/db/databases.dart';
import '../../data/memory/local_day.dart';
import 'domain_ports.dart';

/// 记录域端口的 JSON 投影：**只暴露契约字段闭集**（§12.6.1 的列集）。
///
/// 为什么不做「把行 toJson 全量倒出去」：`RecordV2Row` 带内部字段与类型名，
/// 全量倒会污染模型 transcript；而且一旦给表加列，模型就会自动看到
/// 一个契约里没有的字段——那等于字段真源失效。
Map<String, Object?> recordRowToRecord(RecordV2Row r) => <String, Object?>{
  'id': r.id,
  'typeKey': r.typeKey,
  // **kind 原样返回，不折叠成 memo**（§12.6.1 原文）。
  // null 表示「没填」，折叠成 memo 是把「没填」变成「填了 memo」——
  // 那是编造事实。
  'kind': r.kind,
  'title': r.title,
  'content': r.content,
  'format': r.format,
  'folderPath': r.folderPath,
  'occurredAt': _isoRecordOrNull(r.occurredAt),
  'fields': _tryDecodeFields(r.fieldsJson),
  'source': r.source,
  'version': r.version,
  'createdAt': _isoRecord(r.createdAt),
  'updatedAt': _isoRecord(r.updatedAt),
};

/// T3 的记录摘要投影（W3：摘要不算读过，所以它必须少一些字段）。
///
/// 少掉的正是「改的时候会踩坑」的那几个：`content` 全文、`fields` 明细。
/// 摘要里没有它们，模型就没法凭摘要改对——这不是省 token，是**让 W3 有牙**。
Map<String, Object?> recordRowToSummary(RecordV2Row r) => <String, Object?>{
  'id': r.id,
  'typeKey': r.typeKey,
  'kind': r.kind,
  'title': r.title,
  'folderPath': r.folderPath,
  'occurredAt': _isoRecordOrNull(r.occurredAt),
  'updatedAt': _isoRecord(r.updatedAt),
  // 预览长度进摘要（模型能判断「是不是这条」），但**正文不进**。
  'previewLength': r.content.length,
};

String _isoRecord(DateTime dt) => IsoTime.local(dt.toLocal());

String? _isoRecordOrNull(DateTime? dt) =>
    dt == null ? null : IsoTime.local(dt.toLocal());

Map<String, Object?>? _tryDecodeFields(String raw) {
  if (raw.trim().isEmpty) return null;
  // 解析失败返回 null 而**不抛**：一行损坏的 fieldsJson 不该让
  // 整次读失败（用户还在等着看自己的笔记）。
  try {
    final Object? decoded = jsonDecode(raw);
    if (decoded is Map) {
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> e in decoded.entries)
          '${e.key}': e.value,
      };
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// T2 记录读写端口的生产实现。
class RecordPortImpl implements RecordPort {
  RecordPortImpl({required this.repository});

  /// 记录域唯一读写通道（**持有门禁与读守卫**，写路径全部经它）。
  final RecordRepository repository;

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord?> readRecord(String recordId) async {
    final RecordV2Row? row = await repository.readRecord(recordId);
    // `readRecord` 已经把 id 记进仓储的读守卫；端口侧的 ledger 由工具层记。
    return row == null ? null : recordRowToRecord(row);
  }

  @override
  Future<List<DomainRecord>> readRecords(List<String> recordIds) async {
    final List<DomainRecord> out = <DomainRecord>[];
    for (final String id in recordIds) {
      final DomainRecord? row = await readRecord(id);
      if (row != null) out.add(row);
    }
    return out;
  }

  @override
  Future<List<DomainRecord>> readRecordTypes() async {
    final List<RecordTypeV2Row> rows =
        await (repository.database.select(repository.database.recordTypesV2))
            .get();
    final Set<String> seenKeys = <String>{
      for (final RecordTypeV2Row r in rows) r.typeKey,
    };
    final List<DomainRecord> out = <DomainRecord>[];
    for (final RegisteredRecordType def
        in RecordTypeGate.defaultRegistry().values) {
      if (seenKeys.add(def.typeKey)) {
        out.add(<String, Object?>{
          'typeKey': def.typeKey,
          'label': def.typeKey == 'note' ? '笔记' : def.typeKey,
          'icon': def.typeKey == 'note' ? 'file-text' : def.typeKey,
          'color': def.typeKey == 'note' ? 'primary' : '',
          'schemaJson': def.schemaJson,
          'isActive': def.isActive,
          'sortOrder': 0,
        });
      }
    }
    for (final RecordTypeV2Row r in rows) {
      out.add(<String, Object?>{
        'typeKey': r.typeKey,
        'label': r.label,
        'icon': r.icon,
        'color': r.color,
        // **schemaJson 是门禁的真源**：模型要写记录就得先看它
        // 允许哪些字段、哪些必填。
        'schemaJson': r.schemaJson,
        'isActive': r.isActive,
        'sortOrder': r.sortOrder,
      });
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 写（**端口侧再查一次读纪律**）
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord> createRecord(
    DomainRecord fields, {
    required WriteContext context,
  }) async {
    // W4：新增不校验读取，但批量上限与形态校验仍走同一条闸门。
    context.enforceReadFirst();
    final _RecordFields parsed = _parseFields(fields, creating: true);
    final RecordWriteResult result = await repository.createRecord(
      typeKey: parsed.typeKey!,
      title: parsed.title!,
      content: parsed.content ?? '',
      kind: parsed.kind,
      folderPath: parsed.folderPath,
      fields: parsed.extra,
    );
    return _settleAsync(result);
  }

  @override
  Future<List<DomainRecord>> createRecords(
    List<DomainRecord> items, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    if (items.isEmpty) return const <DomainRecord>[];
    final List<DomainRecord> out = <DomainRecord>[];
    for (final DomainRecord item in items) {
      out.add(await createRecord(item, context: context));
    }
    return out;
  }

  @override
  Future<DomainRecord> updateRecord(
    String recordId,
    DomainRecord patch, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final _RecordFields parsed = _parseFields(patch, creating: false);
    final RecordWriteResult result = await repository.updateRecord(
      recordId,
      title: parsed.title,
      content: parsed.content,
      kind: parsed.kind,
      folderPath: parsed.folderPath,
    );
    return _settleAsync(result);
  }

  @override
  Future<List<DomainRecord>> updateRecords(
    List<DomainRecord> patches, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final List<DomainRecord> out = <DomainRecord>[];
    for (final DomainRecord entry in patches) {
      final String id = '${entry['id']}';
      final DomainRecord patch = <String, Object?>{
        for (final MapEntry<String, Object?> e in entry.entries)
          if (e.key != 'id') e.key: e.value,
      };
      out.add(await updateRecord(id, patch, context: context));
    }
    return out;
  }

  @override
  Future<void> deleteRecord(
    String recordId, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final RecordWriteResult result = await repository.deleteRecord(recordId);
    if (!result.ok) throw _failureOf(result);
  }

  // ---------------------------------------------------------------------------
  // 映射
  // ---------------------------------------------------------------------------

  /// 把端口面的 `DomainRecord` 解析成仓储要的形状。
  ///
  /// **未知键一律拒绝，不静默丢弃**（§12.7 fail-closed 的同一条纪律）：
  /// 模型多传一个 `tags` 或 `aiTags`，静默丢掉会让它以为写成功了，
  /// 而用户会发现「我说了要加标签，加完就没了」。拒绝时给出键名。
  ///
  /// 契约清单外的键**进入 `fields`**（那是类型专属结构字段的正确去处），
  /// 但会再过一遍门禁：schema 没声明的字段一样被拒。
  /// 这一层分工不能混：这里是「哪个键放哪」，schema 合规是门禁的事。
  static _RecordFields _parseFields(
    DomainRecord raw, {
    required bool creating,
  }) {
    String? typeKey;
    String? title;
    String? content;
    String? kind;
    String? folderPath;
    final Map<String, Object?> extra = <String, Object?>{};

    for (final MapEntry<String, Object?> entry in raw.entries) {
      final String key = entry.key;
      final Object? value = entry.value;
      switch (key) {
        case 'typeKey':
          typeKey = _asString(value, key);
        case 'title':
          title = _asString(value, key);
        case 'content':
        // `bodyMd` 是旧契约里的同义键（`05` 章的表定义用过），
        // 两个都收，值进同一列。
        case 'bodyMd':
          content = _asString(value, key);
        case 'kind':
          kind = _asNullableString(value, key);
        case 'folderPath':
        // `folder` 是旧契约同义键。
        case 'folder':
          folderPath = _asNullableString(value, key);
        case 'fields':
          final Object? nested = value;
          if (nested is Map) {
            for (final MapEntry<Object?, Object?> e in nested.entries) {
              extra['${e.key}'] = e.value;
            }
          } else if (nested != null) {
            throw const DomainFailure('bad_argument:fields', '字段必须是对象');
          }
        case 'format':
        // `format` 是 `markdown`/`plain` 二值闭集，但**仓储的写方法不收它**
        // （编辑器不许改格式，格式由入库时定）。收下并**明确拒绝**，
        // 比静默忽略好：模型会知道这条路不通。
          throw const DomainFailure('field_not_writable', 'format');
        case 'id':
        case 'source':
        case 'version':
        case 'createdAt':
        case 'updatedAt':
        case 'deletedAt':
        case 'occurredAt':
        case 'contentSha256':
          // 这些列**不接受模型写**：id 与时间戳由壳铸造，`source` 由调用方
          // 标（用户/伙伴/导入），版本只由仓储递增，sha 由正文算。
          // 静默收下会让模型能伪造「这条是用户写的」。
          if (creating) {
            throw DomainFailure('field_not_writable', key);
          }
          throw DomainFailure('field_not_writable', key);
        default:
          // 契约清单外的键进类型专属字段（会再过门禁）。
          extra[key] = value;
      }
    }

    if (creating) {
      if (typeKey == null || typeKey.trim().isEmpty) {
        throw const DomainFailure('missing_argument', 'typeKey');
      }
      if (title == null || title.trim().isEmpty) {
        throw const DomainFailure('missing_argument', 'title');
      }
    }
    return _RecordFields(
      typeKey: typeKey,
      title: title,
      content: content,
      kind: kind,
      folderPath: folderPath,
      extra: extra,
    );
  }

  /// 把仓储的写结果翻成「回读后的行」或稳定失败。
  ///
  /// **为什么必须回读**：模型需要看到「库里的样子」，而不是它提交的补丁。
  /// 两者的差别正是「哪些字段被门禁判定为不合法」的唯一可见面——
  /// 直接把补丁回给模型，它会以为全部写成功了。
  ///
  /// **失败不返回旧行/空对象**：那会让模型以为写成功了。
  Future<DomainRecord> _settleAsync(RecordWriteResult result) async {
    if (!result.ok) throw _failureOf(result);
    final RecordV2Row? row = await repository.readRecord(result.recordId!);
    if (row == null) {
      throw const DomainFailure('not_found:record', '写入后回读为空');
    }
    return recordRowToRecord(row);
  }

  /// 仓储的失败码 → 端口面的稳定码。
  ///
  /// 两套码不是重复：仓储说的是「写这件事怎么了」（`gate-blocked`），
  /// 端口要的是「哪个域、哪条、哪个字段」（`gate-blocked:record:content`）。
  /// 带域号是因为模型一次可能同时拿到任务与记录的失败，没有域号它分不清。
  static DomainFailure _failureOf(RecordWriteResult result) {
    switch (result.code) {
      case 'must-read-first':
        return const DomainFailure('must-read-first');
      case 'not-found':
        return const DomainFailure('not_found:record');
      case 'folder-invalid':
        final FolderPathError? err = result.folderError;
        return DomainFailure('folder-invalid', err?.wire);
      case 'gate-blocked':
        final RecordGateResult? gate = result.gate;
        // **回执不含用户正文**：只带字段名与稳定码。
        final List<String> fields = gate?.fields ?? const <String>[];
        final String detail = fields.isEmpty
            ? 'schema'
            : fields.join(',');
        return DomainFailure('gate-blocked', detail);
      case 'version-conflict':
        return const DomainFailure('version-conflict');
      default:
        return DomainFailure(result.code);
    }
  }

  static String _asString(Object? value, String key) {
    if (value is String) return value;
    throw DomainFailure('bad_argument:$key', value?.runtimeType.toString());
  }

  static String? _asNullableString(Object? value, String key) {
    if (value == null) return null;
    if (value is String) {
      if (value.trim().isEmpty) return null;
      return value;
    }
    throw DomainFailure('bad_argument:$key', value.runtimeType.toString());
  }
}

/// 解析后的记录字段（内部形状，不对外）。
class _RecordFields {
  const _RecordFields({
    required this.typeKey,
    required this.title,
    required this.content,
    required this.kind,
    required this.folderPath,
    required this.extra,
  });

  final String? typeKey;
  final String? title;
  final String? content;
  final String? kind;
  final String? folderPath;
  final Map<String, Object?> extra;
}
