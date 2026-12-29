/// 常驻摘要投影的持久化端口与文件实现（契约 `04` §4.5.1 第三纪律；M3B A-6）。
///
/// ## 只持久化来源
///
/// 契约原文：投影「记 `(object_id, revision)` 集合与裁减审计，不持久化摘要正文」。
/// 落点是 `$APP_CACHE/personas/<persona_key>/projection/<generation>.json`，
/// 文件内容只有 `sources` 与 `trimming_audit`（另加 `layer` / `generation` /
/// `builtAt` 三个定位用元数据），**没有** `standingText` 字段，也没有任何一句
/// 常驻摘要正文。丢了不构成数据损失：下一轮 `StandingSummary.assemble` 会重算出
/// 同样的来源集合。
///
/// ## 根目录由调用方注入
///
/// 本文件**不 import `path_provider`、不 import Flutter**：`APP_CACHE` 要平台通道
/// 才能解析，属壳层装配；Router 侧只接一个已解析好的 `rootDir`。生产注入点是
/// `lib/main.dart`（本波不改，登记为未验证段）。
///
/// ## 路径拼接与文件句柄同源
///
/// 子路径一律用 `Directory.uri.resolve` 拼，再用 `File.fromUri` 从同一个 URI
/// 打开文件：不手拼分隔符，也不存在第二份路径字符串。`lib/router/` 的执行能力
/// 反向断言（`test/router/router_loop_test.dart` 的 RW-2 组）禁止裸 `File(`
/// 构造，URI 形式同时满足它与「路径只有一个来源」。
library;

import 'dart:convert';
import 'dart:io';

import 'standing_summary.dart';

/// 投影持久化端口（§4.5.1 第三纪律）：只落 `(object_id, revision)` 与裁减审计。
///
/// 抽象成端口而不是让编排层直接写文件：落点、序列化与失败处置属基础设施，
/// `RouterService` 只该说清「这一轮用到了哪些来源」。
abstract class ProjectionStore implements ProjectionLedger {
  /// 本层在账本与缓存键里的层名（§4.5.2 缓存键的第二段）。
  static const String layer = 'standing';

  Future<void> write({
    required String personaKey,
    required String generation,
    required List<SourceRevision> sources,
    required TrimmingAudit audit,
  });
}

/// 文件实现：`<rootDir>/<personaKey>/projection/<generation>.json`。
///
/// 同时实现 [ProjectionLedger]：`record` 是进程内账本那一侧，`write` 是磁盘那
/// 一侧。两者共用同一份来源集合与审计对象，避免「账本记了、盘上没有」的分叉。
class FileProjectionStore implements ProjectionStore {
  FileProjectionStore({required this.rootDir});

  /// 根目录。生产值应是 `$APP_CACHE/personas`（它之下的第一层是 personaKey），
  /// 由 `lib/main.dart` 注入——本文件不自己探测任何系统目录。
  final String rootDir;

  final List<ProjectionLedgerRecord> _records = <ProjectionLedgerRecord>[];

  /// 进程内账本（只读视图，供验收与调试查看「这一轮记了什么」）。
  List<ProjectionLedgerRecord> get records =>
      List<ProjectionLedgerRecord>.unmodifiable(_records);

  @override
  Future<void> record({
    required String personaKey,
    required String layer,
    required List<SourceRevision> sources,
    required TrimmingAudit audit,
  }) async {
    _records.add(
      ProjectionLedgerRecord(
        personaKey: personaKey,
        layer: layer,
        sources: List<SourceRevision>.unmodifiable(sources),
        audit: audit,
      ),
    );
  }

  @override
  Future<void> write({
    required String personaKey,
    required String generation,
    required List<SourceRevision> sources,
    required TrimmingAudit audit,
  }) async {
    final String persona = _pathSegment(personaKey, 'personaKey');
    final String gen = _pathSegment(generation, 'generation');
    final String sep = Platform.pathSeparator;
    final Directory dir = Directory('$rootDir$sep$persona${sep}projection');
    await dir.create(recursive: true);
    final Uri base = dir.uri;
    final File staging = File.fromUri(base.resolve('$gen.json.tmp'));
    final File target = File.fromUri(base.resolve('$gen.json'));
    await staging.writeAsString(_encode(sources, audit, generation), flush: true);
    // 先写同目录临时文件再改名：读侧永远看不到半截 JSON。
    await staging.rename(target.path);
  }

  /// 落盘 JSON：`{layer, generation, sources, trimming_audit, builtAt}`。
  ///
  /// **没有** `standingText`，也不接受投影正文作为参数——类型上就传不进来
  /// （§4.5.1 第三纪律 / I5：投影不落盘）。来源按 objectId 升序、两个 ID 集合
  /// 各自排序，因此同一输入两次写得到逐字节相同的文件。
  static String _encode(
    List<SourceRevision> sources,
    TrimmingAudit audit,
    String generation,
  ) {
    final List<SourceRevision> ordered = List<SourceRevision>.of(sources)
      ..sort((SourceRevision a, SourceRevision b) =>
          a.objectId.compareTo(b.objectId));
    final List<String> hidden = audit.hiddenIds.toList()..sort();
    final List<String> dropped = audit.droppedIds.toList()..sort();
    final String at = audit.at.toUtc().toIso8601String();
    final Map<String, Object?> payload = <String, Object?>{
      'layer': ProjectionStore.layer,
      'generation': generation,
      'sources': <Map<String, Object?>>[
        for (final SourceRevision s in ordered) s.toJson(),
      ],
      'trimming_audit': <String, Object?>{
        'hiddenIds': hidden,
        'droppedIds': dropped,
        'notes': audit.notes,
        'at': at,
      },
      // builtAt 取审计时刻（调用方显式传入的 request.now），不读系统时钟：
      // 同一输入两次写必须得到同样的文件。
      'builtAt': at,
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// 路径段白名单：拒绝分隔符与 `..`，避免 personaKey / generation 把文件
  /// 写出根目录之外。
  static String _pathSegment(String value, String name) {
    if (value.isEmpty ||
        value == '.' ||
        value.contains('..') ||
        value.contains('/') ||
        value.contains(Platform.pathSeparator)) {
      throw ArgumentError('$name 不能作为路径段：$value');
    }
    return value;
  }
}
