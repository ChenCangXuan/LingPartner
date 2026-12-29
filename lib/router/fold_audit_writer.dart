/// 折叠审计 JSONL 的配额写入器（契约 `04` §4.7.8；M3B W4 MAJ-2）。
///
/// 契约原文（§4.7.8「配额与分片」）：唯一持久面是
/// `fold_audit/gen-<generation>.jsonl`；单文件上限 8 MiB，超出后轮转为
/// `gen-<generation>-<k>.jsonl`（k 从 1 递增，同代际内有序）；保留最近 30 天、
/// 最多 64 个分片，超出按时间删最旧的；写入是单写者——同一
/// `(persona_key, generation)` 同一时刻只允许一个写入者，每行一次追加并 flush。
///
/// ## 单行超过上限（契约例外，显式定义）
///
/// 契约的 8 MiB 上限是**分片**上限，前提是「一行能放得下」。一行本身序列化后
/// 就超过 `maxBytes` 时它不可再切分，本类的行为是：
///
/// 1. 当前分片若有内容，先**封口**（下一条不再并入它）；
/// 2. 该行**独占一个新分片**，允许这一片超过 `maxBytes`；
/// 3. 片内只有这一行——不与其他行混装，读侧按行解析不受影响；
/// 4. 其余记录仍按「当前片 + 本行 <= maxBytes」轮转，**普通行的每一片都不超上限**。
///
/// 这条例外不需要告警也算诚实：超限可被 `lengthSync()` 直接量到，用例
/// `单条记录超过 maxBytes` 把它写死；不做「截断」是因为截断会丢掉审计事实。
///
/// ## 为什么从 RouterService 抽出来
///
/// 配额四条全是「文件系统状态 + 时间」的算术：要能拿小上限（几十字节、几个分片）
/// 与可控时钟直接验，而不是靠往真实缓存目录里写 8 MiB 去撞边界。
/// [RouterService] 只保留「什么时候搬审计」的编排与失败处置（失败只 WARN、
/// 不改 fold 结果），落点与配额全在本文件。
///
/// ## 路径拼接与文件句柄同源
///
/// 子路径一律用 `Directory.uri.resolve` 拼，再用 `File.fromUri` 从同一个 URI
/// 打开文件：与 `lib/router/projection_store.dart` 同一口径，也满足 `lib/router/`
/// 的反向断言「Router 不调裸 File 构造」。
///
/// ## 单写者的边界
///
/// 本类的串行化只在**进程内**成立（一个实例一条 Future 链）。契约明写
/// 「多实例并发追加未定义——同一 persona 起两个 Router 是配置错误」，
/// 所以这里不做跨进程文件锁：加锁会把一个配置错误变成「看起来能用」。
///
/// ## 批次半程失败：返回已写行数，重试只补尾部（W13 修 MAJ-2 残留）
///
/// 一批多行可能跨两个分片。第一片写完、第二片抛错时，整批重试会把第一片的行
/// **重写一遍**（实测重试后 seqs=[1, 4, 1]，第一行出现两次）。因此 [appendAll]
/// 返回「本次确认写入并 flush 的行数」；半程失败时抛 [FoldAuditAppendFailure]
/// 带上这个数，调用方据此只重试剩余尾部——同一批在任何一次重试后盘上都不出现
/// 重复行，原批次的行也一条不少。
///
/// 不做「写前重读分片、按内容指纹去重」：那要按已写字节线性扫描整片，而本次
/// 调用自己就知道写了几行——这个数本来就在手上。
///
/// 残留窗口：进程崩在「写入返回」与「调用方推进计数」之间时，行可能已落盘而
/// 调用方以为没写，重试会重复一次。`flush: true` 把窗口压到一次系统调用内；
/// 而且同一次崩溃也会带走进程级待写队列。跨进程崩溃的严格去重需要写侧带序号，
/// 不在本类范围（与「单写者只在进程内成立」同性质）。
///
/// ## 超标存量在写入前收敛（W13 修 MAJ-2 残留）
///
/// 只在「新建分片」时删一片是不够的：目录里已经有 70 片（`maxShards = 64`）时，
/// 一次 append 之后仍是 70 片（实测 OVERCAP after=70）——超限永远不收敛。
/// 因此每次写入前把存量裁到 `maxShards - 1` 片（按最后写入时间删最旧），给本次
/// 写入留一个位置：写完之后分片数只会 ≤ `maxShards`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'segment_digest.dart';

/// 单分片上限（§4.7.8）：8 MiB。
const int kFoldAuditMaxBytes = 8 * 1024 * 1024;

/// 单代际最多分片数（§4.7.8）：64。
const int kFoldAuditMaxShards = 64;

/// 分片保留期（§4.7.8）：30 天。
const Duration kFoldAuditRetention = Duration(days: 30);

/// 一批审计「写了一半」的失败：前 [written] 行已确认落盘。
///
/// 只有当一批多行**已经写进去一部分**之后才抛；第一行就失败时
/// [FoldAuditWriter.appendAll] 抛的是原始异常。调用方的正确反应是只重试剩余
/// 尾部（第 [written] 行及其之后），不要整批重来：整批重试会把前 [written] 行
/// 在盘上再写一遍，审计里就出现重复行。
///
/// [cause] 只用来取 runtimeType 作稳定日志码，**不要把它 toString 进日志**：
/// 文件异常的正文里带完整路径。
class FoldAuditAppendFailure implements Exception {
  const FoldAuditAppendFailure({
    required this.written,
    required this.cause,
    required this.stackTrace,
  });

  /// 本次调用里已经确认写入并 flush 的行数（从批次头数起）。
  final int written;

  /// 拦下写入的那个异常。
  final Object cause;

  /// 原始失败栈（需要时由调用方重放；本类不打印它）。
  final StackTrace stackTrace;

  @override
  String toString() =>
      'FoldAuditAppendFailure(written=$written, cause=${cause.runtimeType})';
}

/// 把一个 persona 的 fold_audit 目录当成一个有配额的追加日志。
///
/// `root` 就是 `<APP_CACHE>/personas/<persona_key>/fold_audit` 本身，
/// 不再往下拼 persona 段：persona 隔离由调用方保证，本类只认一个目录。
class FoldAuditWriter {
  FoldAuditWriter({
    required String root,
    DateTime Function()? clock,
    this.maxBytes = kFoldAuditMaxBytes,
    this.maxShards = kFoldAuditMaxShards,
    this.retention = kFoldAuditRetention,
  }) : _root = Directory(root),
       _clock = clock ?? DateTime.now {
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', '必须为正字节数');
    }
    // 上限为 1 时「删旧片再建新片」没有落点：删掉唯一一片就没有可写的目标。
    if (maxShards < 2) {
      throw ArgumentError.value(maxShards, 'maxShards', '至少 2 个分片');
    }
    if (retention <= Duration.zero) {
      throw ArgumentError.value(retention, 'retention', '必须为正时长');
    }
  }

  /// 本 writer 独占的目录（persona 的 `fold_audit`）。
  final Directory _root;

  /// 时钟注入点：过期清理按它的「现在」算，测试可以把它钉死。
  final DateTime Function() _clock;

  /// 单个分片的字节上限。写之前先算「当前分片大小 + 本行字节」，超出即轮到下一片。
  ///
  /// 唯一例外是单行本身超过它：那种行独占一片（见类文档「单行超过上限」），
  /// 该片允许超过本上限，因为一行不可再切分。
  final int maxBytes;

  /// 单代际分片数硬上限。达到上限再轮转时，先按时间删最旧的一片。
  final int maxShards;

  /// 分片保留期：最后写入时间早于「现在 - retention」的分片在每次写入前被删。
  final Duration retention;

  /// 串行化用的 Future 链尾（单写者，见类文档）。
  Future<void> _tail = Future<void>.value();

  /// 追加一条审计（一行一次 append + flush）。
  Future<void> append(String generation, FoldAuditRecord record) =>
      appendAll(generation, <FoldAuditRecord>[record]);

  /// 追加一批审计，返回**本次调用确认写入并 flush 的行数**（满额即
  /// [records] 的长度）。
  ///
  /// **整批在同一个串行段里**：轮转判定与逐行追加不会被另一批的中间态插进来。
  ///
  /// 行内容在入队前就编码好：编码是纯函数，不需要占住串行段；
  /// 真正需要串行的只有「看文件多大 → 决定写哪片 → 追加」这三步。
  ///
  /// 半程失败（第 2 行及之后）抛 [FoldAuditAppendFailure] 并带上已写行数；
  /// 第一行就失败时抛原始异常——此时没有「写了一半」这回事，调用方整批重试
  /// 即可，盘上不会因此出现重复行。
  Future<int> appendAll(
    String generation,
    List<FoldAuditRecord> records,
  ) {
    if (records.isEmpty) return Future<int>.value(0);
    final String label = _generationLabel(generation);
    final List<String> lines = <String>[
      for (final FoldAuditRecord record in records)
        '${jsonEncode(record.toJson())}\n',
    ];
    return _serialized<int>(() async {
      await _root.create(recursive: true);
      final DateTime now = _clock();
      _evictExpired(now);
      // 先把超标存量裁进上限，再决定写哪片（见类文档「超标存量在写入前收敛」）。
      // 真的裁过就封口当前片：本次写入要占掉「留出来的那个位置」，写完之后
      // 分片数才回到上限（63 + 1 = 64），而不是把新行塞进旧片、只留 63 片。
      final bool trimmed = _trimToCapacity(label);
      int written = 0;
      for (final String line in lines) {
        try {
          await _appendLine(label, line, sealCurrent: trimmed && written == 0);
        } catch (error, stackTrace) {
          if (written == 0) rethrow;
          throw FoldAuditAppendFailure(
            written: written,
            cause: error,
            stackTrace: stackTrace,
          );
        }
        written += 1;
      }
      return written;
    });
  }

  /// 把 [body] 排进串行链：前一步结束（无论成功还是失败）才轮到下一步。
  ///
  /// 失败的 Future 不能留在链上，否则后续每次写入都会被同一个历史错误带走，
  /// 所以这里把异常装进独立 Completer 交回调用方，链本身永远继续。
  Future<T> _serialized<T>(Future<T> Function() body) {
    final Completer<T> result = Completer<T>();
    _tail = _tail.then<void>((_) async {
      try {
        result.complete(await body());
      } catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      }
    });
    return result.future;
  }

  /// 追加一行：先看当前分片够不够大，再决定写哪一片。
  ///
  /// 三种落点，覆盖类文档「单行超过上限」的定义：
  /// - 装得下（`当前片 + 本行 <= maxBytes`）→ 续写当前片；
  /// - 装不下 → 封口当前片，轮到下一片（序号 +1）；
  /// - **单行本身 > maxBytes** → 独占一片：当前片非空就封口，空片可直接承载。
  ///   该片允许超过 `maxBytes`，因为一行不可再切分（截断只会丢掉审计事实）。
  ///
  /// [sealCurrent] 只由「本次写入前裁过超标存量」置真：那一刀已经把位置留好，
  /// 这一行必须开新片去占它，否则裁完只剩 `maxShards - 1` 片，超限只是被
  /// 换成「永远填不满」的另一种不收敛。
  Future<void> _appendLine(
    String label,
    String line, {
    bool sealCurrent = false,
  }) async {
    final int bytes = utf8.encode(line).length;
    final List<File> shards = _shardsOf(label);
    File target;
    if (shards.isEmpty) {
      target = _fileFor(label, 0);
    } else {
      final File current = shards.last;
      final int size = current.existsSync() ? current.lengthSync() : 0;
      final bool oversized = bytes > maxBytes;
      if (!oversized && !sealCurrent && size + bytes <= maxBytes) {
        target = current;
      } else if (size == 0) {
        // 已经有一个空片：它就是这一条该占的位置，不必再开一片。
        target = current;
      } else {
        _freeSlotIfFull(label, shards, current);
        target = _fileFor(label, _orderOfShard(label, current) + 1);
      }
    }
    await target.writeAsString(line, mode: FileMode.append, flush: true);
  }

  /// 轮转落到最后一个名额时腾一个位置：按最后写入时间删最旧的一片。
  ///
  /// 三条自我约束：
  /// 1. **不删刚写的那个**（[current]）——删了它就丢掉刚追加过的内容；
  /// 2. 时间戳相同时按分片序号判旧（k 小的更旧），因为同一秒内连写两片
  ///    在 Windows 的粗粒度 mtime 上完全可能相等，靠时间单独排序会随机删；
  /// 3. **只删一片**。超标存量（存量 > 上限）的收敛不靠这里——它在每次写入前由
  ///    [_trimToCapacity] 一次裁到 `maxShards - 1` 片；走到这里时片数已在上限内，
  ///    本方法只是轮转路径上的兜底（上限是硬上限，不靠「先写后删」短暂超限）。
  void _freeSlotIfFull(String label, List<File> shards, File current) {
    if (shards.length < maxShards) return;
    final File? oldest = _oldestOtherThan(label, shards, current);
    if (oldest == null) return;
    if (oldest.existsSync()) oldest.deleteSync();
  }

  /// 写入前把本代际的分片裁到 `maxShards - 1` 片，给本次写入留一个位置。
  ///
  /// **为什么必须每次写入前裁，而不是只在新建分片时裁**：目录里可能已存在
  /// 超过上限的存量（旧版本留下的，或从别处拷进来的）。轮转路径一次只删一片，
  /// 存量 70、上限 64 时，一次 append 之后仍是 70 片——超限永不收敛。裁到
  /// `maxShards - 1`（不是 `maxShards`）是因为本次写入可能还要轮转出一片：先留好
  /// 位置，写完之后的总数才恰好 ≤ `maxShards`。
  ///
  /// 「谁最新」的口径与 [_oldestOtherThan] 一致：先比最后写入时间，同一时刻比 k
  /// （k 小的更旧）。排序只决定删谁，不决定写哪片。
  ///
  /// 返回**是否真的删过片**：删过就说明本次写入要占掉那个位置，第一行必须开新片
  /// （否则裁完只剩 `maxShards - 1` 片，超限换成了「永远填不满」的另一种不收敛）。
  bool _trimToCapacity(String label) {
    final List<File> shards = _shardsOf(label);
    final int keep = maxShards - 1;
    if (shards.length <= keep) return false;
    final List<File> ordered = List<File>.of(shards)
      ..sort((File a, File b) {
        final int byTime = a.statSync().modified.compareTo(
          b.statSync().modified,
        );
        if (byTime != 0) return byTime;
        return _orderOfShard(label, a).compareTo(_orderOfShard(label, b));
      });
    final int victims = ordered.length - keep;
    for (int index = 0; index < victims; index += 1) {
      final File victim = ordered[index];
      if (victim.existsSync()) victim.deleteSync();
    }
    return true;
  }

  /// 按「最后写入时间」挑最旧的一片，时间相同时 k 小的更旧。
  ///
  /// **分片序号一律按调用方已知的 [label] 解析，不从文件名反推**：
  /// 反推时把基准片 `gen-2.jsonl` 读成「代际 gen、k=2」，同 mtime 下就会
  /// 把 `gen-2-1` 判得比基准片老，删错片（W5 修 B 条非阻塞项）。
  File? _oldestOtherThan(String label, List<File> shards, File current) {
    File? oldest;
    DateTime? oldestAt;
    int oldestOrder = 0;
    for (final File shard in shards) {
      if (shard.path == current.path) continue;
      final int order = _orderOfShard(label, shard);
      final DateTime at = shard.statSync().modified;
      final DateTime? seenAt = oldestAt;
      if (oldest == null ||
          seenAt == null ||
          at.isBefore(seenAt) ||
          (at.isAtSameMomentAs(seenAt) && order < oldestOrder)) {
        oldest = shard;
        oldestAt = at;
        oldestOrder = order;
      }
    }
    return oldest;
  }

  /// 过期清理：每次写入前扫一遍目录，删掉超过保留期的分片。
  ///
  /// 判据是**最后写入时间**（`stat.modified`），不是文件名里的代际号：
  /// 代际号没有时间序语义，跨代际对账要的是「这代最近有没有人写」。
  void _evictExpired(DateTime now) {
    final DateTime cutoff = now.subtract(retention);
    for (final FileSystemEntity entity in _root.listSync()) {
      if (entity is! File) continue;
      final String name = _nameOf(entity);
      if (!name.endsWith('.jsonl')) continue;
      if (entity.statSync().modified.isBefore(cutoff)) {
        entity.deleteSync();
      }
    }
  }

  /// 代际名必须是单段路径：它直接进文件名（`<label>.jsonl`），
  /// 带分隔符就能把审计写到根目录之外。
  static String _generationLabel(String value) {
    if (value.isEmpty ||
        value == '.' ||
        value.contains('..') ||
        value.contains('/') ||
        value.contains(Platform.pathSeparator)) {
      throw ArgumentError('generation 不能作为文件名：$value');
    }
    return value;
  }

  /// 该代际现有的分片，按分片序号升序（0 是 `<label>.jsonl`）。
  List<File> _shardsOf(String label) {
    final List<File> shards = <File>[];
    for (final FileSystemEntity entity in _root.listSync()) {
      if (entity is! File) continue;
      if (_orderOfName(_nameOf(entity), label) == null) continue;
      shards.add(entity);
    }
    shards.sort(
      (File a, File b) =>
          _orderOfName(_nameOf(a), label)!.compareTo(_orderOfName(_nameOf(b), label)!),
    );
    return shards;
  }

  /// 分片序号：`<label>.jsonl` 是 0，`<label>-<k>.jsonl` 是 k（k >= 1）。
  static int? _orderOfName(String name, String label) {
    const String suffix = '.jsonl';
    if (!name.endsWith(suffix)) return null;
    if (name == '$label$suffix') return 0;
    final String prefix = '$label-';
    if (!name.startsWith(prefix)) return null;
    final String middle = name.substring(prefix.length, name.length - suffix.length);
    if (middle.isEmpty || !RegExp(r'^\d+$').hasMatch(middle)) return null;
    final int? order = int.tryParse(middle);
    return (order == null || order < 1) ? null : order;
  }

  /// 按**调用方传入的** [label] 解析分片序号；解析不出（别的代际的片）按 0 算。
  static int _orderOfShard(String label, File file) =>
      _orderOfName(_nameOf(file), label) ?? 0;

  /// 从同一份 `Directory.uri` 派生文件名：不手拼分隔符，也没有第二份路径字符串。
  File _fileFor(String label, int order) {
    final String name = order == 0 ? '$label.jsonl' : '$label-$order.jsonl';
    return File.fromUri(_root.uri.resolve(name));
  }

  static String _nameOf(FileSystemEntity entity) =>
      entity.uri.pathSegments.last;
}
