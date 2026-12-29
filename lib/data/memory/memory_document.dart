/// 心智对象的 front-matter 文档模型（契约 `04` §4.2.2、§4.2.5）。
///
/// 一个 `.md` 文件 = YAML front-matter + 空行 + 正文。解析必须**严格**：
/// 写入侧 fail-closed（不合法就拒），读取侧 fail-open（不合法就当 stale 跳过）
/// ——两者分开（§4.2.3 与 §4.2.4）。本文件提供两侧共用的解析原语，
/// 但「严格」与「宽容」的选择由调用方（校验器 vs 读取器）决定。
library;

import 'package:yaml/yaml.dart';

import 'memory_types.dart';

/// 一份心智对象的解析结果。
///
/// `raw` 保留原始字段表，因为校验器需要区分「字段缺失」与「字段为 null」——
/// 两者在 front-matter 里是不同的，前者是漏写，后者是显式写空。
class MemoryDocument {
  const MemoryDocument({
    required this.frontMatter,
    required this.body,
    required this.rawText,
  });

  final Map<String, Object?> frontMatter;
  final String body;

  /// 原始全文，用于回读 sha256 比对（§4.3.3 第 9 项）。
  final String rawText;

  // ---- 强类型读取器：只做「取到就转」，不做校验 ----
  // 校验归 MemoryWriteValidator；这里返回 null 表示「缺失或类型不对」，
  // 让校验器能给出精确的字段名而不是一个笼统的「解析失败」。

  String? get id => _string('id');
  String? get personaKey => _string('persona_key');
  String? get summary => _string('summary');
  String? get updatedAt => _string('updated_at');
  int? get revision => _int('revision');

  MemoryType? get type => MemoryType.tryParse(frontMatter['type']);
  MemoryStatus? get status => MemoryStatus.tryParse(frontMatter['status']);
  BackingMode? get backingMode =>
      BackingMode.tryParse(frontMatter['backing_mode']);

  double? get confidence {
    final Object? value = frontMatter['confidence'];
    if (value == null) return null;
    if (value is num) return value.toDouble();
    return null;
  }

  /// `confidence` 字段是否存在（用于区分「写了 null」与「没写」）。
  bool get hasConfidenceKey => frontMatter.containsKey('confidence');

  List<String>? get sources => _stringList('sources');

  // ---- 按类型附加字段 ----

  String? get occurredAt => _string('occurred_at');

  double? get salience {
    final Object? value = frontMatter['salience'];
    if (value is num) return value.toDouble();
    return null;
  }

  /// episode 的覆盖区间起点（`period.start`，§4.1.3）。
  ///
  /// 与 `occurred_at`（生成时刻）和 `updated_at`（最后改写时刻）是三个不同的量：
  /// 前者说「这段经历覆盖哪一段时间」，后两者说「这份文档什么时候写的」。
  ///
  /// 兼容两种形态：episode 用嵌套 `period.start`（§4.1.3），L4 快照用顶层
  /// `period_start`（`05` §5.3.1）。两种都是「覆盖区间起点」，读侧统一成
  /// 一个 getter，避免每个消费者自己判形态。
  String? get periodStart => _period('start') ?? _string('period_start');

  /// episode 的覆盖区间终点（`period.end`，左闭右开）/ L4 的 `period_end`。
  String? get periodEnd => _period('end') ?? _string('period_end');

  /// L4 是否结转快照（`05` §5.3.1，缺省 false）。
  bool get carried {
    final Object? value = frontMatter['carried'];
    return value is bool && value;
  }

  /// 结转来源日期（只在 `carried: true` 时出现，`05` §5.3.1）。
  String? get carriedFrom => _string('carried_from');

  String? _period(String key) {
    final Object? value = frontMatter['period'];
    if (value is! Map) return null;
    final Object? inner = value[key];
    return inner is String ? inner : null;
  }

  String? get sectionKey => _string('section_key');
  String? get counterparty => _string('counterparty');
  String? get supersedes => _string('supersedes');
  String? get evidenceSetHash => _string('evidence_set_hash');
  int? get baselineRevision => _int('baseline_revision');

  /// `evidence_refs`：元素是 `{kind, id, revision}` 的 mapping（§4.2.2）。
  List<Map<String, Object?>>? get evidenceRefs {
    final Object? value = frontMatter['evidence_refs'];
    if (value == null) return null;
    if (value is! List) return null;
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Object? item in value) {
      if (item is! Map) return null;
      out.add(<String, Object?>{
        for (final MapEntry<Object?, Object?> e in item.entries)
          e.key.toString(): e.value,
      });
    }
    return out;
  }

  String? _string(String key) {
    final Object? value = frontMatter[key];
    return value is String ? value : null;
  }

  int? _int(String key) {
    final Object? value = frontMatter[key];
    return value is int ? value : null;
  }

  List<String>? _stringList(String key) {
    final Object? value = frontMatter[key];
    if (value is! List) return null;
    final List<String> out = <String>[];
    for (final Object? item in value) {
      if (item is! String) return null;
      out.add(item);
    }
    return out;
  }

  /// 解析一份 MD。front-matter 缺失或不是 mapping 时返回 null。
  ///
  /// 注意：**这里不判字段齐全**。字段校验是写入校验器的第 3 项，读取容错
  /// 则只记一条 `memory-invalid` 观察事件后按 stale 参与索引（§4.2.4）。
  /// 解析器只负责「切开 front-matter 与正文」这一件事。
  static MemoryDocument? tryParse(String raw) {
    if (raw.isEmpty) return null;
    // front-matter 必须以 `---` 起头（允许 BOM 与前置空行）。
    final String text = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
    final int firstDelimiter = text.indexOf('---');
    if (firstDelimiter < 0) return null;
    // 允许 delimiter 前只有空白。
    if (text.substring(0, firstDelimiter).trim().isNotEmpty) return null;

    final int bodyStart = text.indexOf('\n', firstDelimiter);
    if (bodyStart < 0) return null;

    // 找结束 delimiter：必须是行首的 `---`。
    final RegExp endPattern = RegExp(r'^---\s*$', multiLine: true);
    final String afterStart = text.substring(bodyStart + 1);
    final RegExpMatch? closing = endPattern.firstMatch(afterStart);
    if (closing == null) return null;

    final String yamlText = afterStart.substring(0, closing.start);
    final String body = afterStart.substring(closing.end);

    Object? parsed;
    try {
      parsed = loadYaml(yamlText);
    } catch (_) {
      return null;
    }
    if (parsed is! Map) return null;

    return MemoryDocument(
      frontMatter: <String, Object?>{
        for (final MapEntry<Object?, Object?> e in parsed.entries)
          e.key.toString(): e.value,
      },
      body: body.startsWith('\n') ? body.substring(1) : body,
      rawText: raw,
    );
  }

  /// 序列化回 MD 文本。**这是唯一的写入形态**：front-matter 字段顺序固定，
  /// 保证「同样内容两次渲染逐字节相同」（G5/M10 的字节稳定性判据）。
  String toMarkdown() => renderForWrite(frontMatter, body);

  /// 静态渲染入口：给定 front-matter 与正文，输出**确定字节**形态。
  ///
  /// 与 [toMarkdown] 同一实现，差别只是不必先构造一个 document。
  /// 写入器用它，测试也用它——同一函数才能保证「测的」与「写的」是同一形态。
  static String renderForWrite(
    Map<String, Object?> frontMatter,
    String body,
  ) {
    final StringBuffer buffer = StringBuffer('---\n');
    for (final String key in _orderedKeys) {
      if (!frontMatter.containsKey(key)) continue;
      final Object? value = frontMatter[key];
      if (value == null) {
        buffer.writeln('$key: null');
        continue;
      }
      buffer.write(_renderField(key, value));
    }
    buffer.writeln('---');
    buffer.writeln();
    buffer.write(body);
    return buffer.toString();
  }

  /// 固定的字段顺序。为什么不用插入序：Map 的插入序取决于构造路径，
  /// 同一逻辑对象从不同路径构造会得到不同字节，破坏 G5 的「逐字节相同」。
  ///
  /// ## 2026-11-09 补四个 L2 键
  ///
  /// 修前这张表不含 `relationship_depth` / `trust` / `tone` / `sample_size`，
  /// 而 `SelfStateRenderer.persist`（`self_state_renderer.dart`）**会写**
  /// 这四个键。于是它们**在写盘时被静默丢弃**——盘上 `self_state.md` 的
  /// front-matter 只剩通用字段，L2 数值只活在正文的 `- 关系深度：62%` 里。
  ///
  /// 后果有两层：
  /// 1. **读侧拿不到结构化数值**：任何按 front-matter 读 L2 的消费者都得去
  ///    解析正文中文，那是脆弱的第二套格式；
  /// 2. **写盘说谎**：渲染器以为写了，落盘的是另一个东西——`memory_document`
  ///    静默丢字段而不报错，是「写入成功但内容不对」这类最难查的形态。
  ///
  /// 加进本表即修复：`renderForWrite` 按本表顺序输出，表里没有的键一律丢弃。
  static const List<String> _orderedKeys = <String>[
    'id',
    'persona_key',
    'type',
    'revision',
    'summary',
    'created_at',
    'updated_at',
    'sources',
    'confidence',
    'status',
    'backing_mode',
    'occurred_at',
    'salience',
    // episode 的覆盖区间（§4.1.3）。2026-11-12 补：此前表里没有这个键，
    // 于是 `period` 被静默丢弃，落盘的 episode 全都缺 period.start/end。
    'period',
    // ---- L4 画像专用（`05` §5.3.1）----
    // 2026-11-14 补：这四个键此前不在本表里，L4 快照写盘时会被静默丢弃，
    // 于是「当天快照」与「结转快照」在盘上无法区分。形态与 §5.3.1 一致：
    // 顶层日期键（不是嵌套 `period` 映射）——画像不是「覆盖一段区间」，
    // 而是「这一天的结论」；`carried` / `carried_from` 同理。
    'period_start',
    'period_end',
    'carried',
    'carried_from',
    'section_key',
    'evidence_refs',
    'evidence_set_hash',
    'supersedes',
    'baseline_revision',
    'counterparty',
    // ---- L2（self_state）专用，2026-11-09 补 + V1.3-W5b 对齐 ----
    'relationship_depth',
    'trust',
    'tone',
    'sample_size',
    'computed_at',
    'source_hash',
    'algorithm_version',
    'inputs_digest',
  ];

  static String _renderField(String key, Object value) {
    if (value is String) {
      // 需要引号的情形：含特殊字符、看似数字/布尔、首尾有空白。
      final bool needsQuote =
          value.isEmpty ||
          value.contains(':') ||
          value.contains('#') ||
          value.contains('\n') ||
          value.trim() != value ||
          RegExp(r'^[\d.+-]+$').hasMatch(value) ||
          <String>{'true', 'false', 'null', '~'}.contains(value.toLowerCase());
      return needsQuote
          ? '$key: "${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"\n'
          : '$key: $value\n';
    }
    if (value is num || value is bool) return '$key: $value\n';
    if (value is List) return _renderList(key, value);
    if (value is Map) {
      // 一层嵌套 map（2026-11-12 补）。此前这里无条件输出 `{}`，于是
      // episode 的 `period: {start, end}` 落盘后读回来是空 map——字段「写了」
      // 但盘上没有，正是最难查的形态。只支持一层：更深的嵌套在契约里没有，
      // 出现即说明字段设计变了，应当改契约而不是在这里继续加层。
      if (value.isEmpty) return '$key: {}\n';
      final StringBuffer out = StringBuffer('$key:\n');
      for (final MapEntry<Object?, Object?> entry in value.entries) {
        final Object? inner = entry.value;
        if (inner is Map || inner is List) {
          // 二层容器没有渲染形态：显式抛错，不静默写空。
          throw ArgumentError.value(
            key,
            'frontMatter',
            '嵌套只支持一层标量：$key.${entry.key} 是容器',
          );
        }
        out.writeln('  ${entry.key}: ${_scalar(inner)}');
      }
      return out.toString();
    }
    return '$key: ${value.toString()}\n';
  }

  static String _renderList(String key, List<Object?> value) {
    // 空列表必须写成 `[]`：写成 `key:` 在 YAML 里是 **null**，读回来
    // `sources` 就不是 List 了——空画像（§5.8.5 要求 `evidence_refs: []`）
    // 会因此写得出、读不回。
    if (value.isEmpty) return '$key: []\n';
    final StringBuffer out = StringBuffer('$key:\n');
    for (final Object? item in value) {
      if (item is String) {
        final bool needsQuote =
            item.isEmpty ||
            item.contains(':') ||
            item.contains('#') ||
            item.trim() != item;
        out.writeln(
          needsQuote
              ? '  - "${item.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"'
              : '  - $item',
        );
      } else if (item is Map) {
        // {kind, id, revision} 形态：先输出 `- kind: ...`，其余缩进两格。
        bool first = true;
        for (final MapEntry<Object?, Object?> e in item.entries) {
          final String prefix = first ? '  - ' : '    ';
          out.writeln('$prefix${e.key}: ${_scalar(e.value)}');
          first = false;
        }
      } else {
        out.writeln('  - ${_scalar(item)}');
      }
    }
    return out.toString();
  }

  static String _scalar(Object? value) {
    if (value == null) return 'null';
    if (value is String) {
      final bool needsQuote =
          value.isEmpty || value.contains(':') || value.contains('#');
      return needsQuote
          ? '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"'
          : value;
    }
    return value.toString();
  }
}
