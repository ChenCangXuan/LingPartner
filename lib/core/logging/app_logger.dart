/// 应用日志（契约 `13` §13.1–§13.5）。
///
/// 服务对象是 Agent 不是人（§13.1）：日志的全部设计目标只有三条——
/// 能被机械拉取、能定位到「哪一次」、能区分壳与引擎。
/// 因此这里不实现任何 UI 相关的东西，只有落盘、轮转、标记。
///
/// 三条实现纪律：
/// 1. **落盘失败不得抛给调用方**。日志是诊断设施，它的失败不能升级成功能故障；
///    失败时 `init` 返回 [LogStorage.unavailable]，由调用方如实显示。
/// 2. **ERROR 走同步写**。进程随时可能被杀，缓冲里的错误行等于不存在。
/// 3. **不记录正文**。`e()` 只接受异常对象，`summarizeError` 只取运行时类型，
///    绝不调用 `toString()`——异常文本里常带用户内容与完整路径。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:drift/native.dart' show SqliteException;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/app_version.dart';
import 'capture_policy.dart';
import 'log_breadcrumbs.dart';
import 'log_storage.dart';

import '../platform/storage_channel.dart';

export 'capture_policy.dart';
export 'log_storage.dart' hide bindLogStorageEdition;
export 'log_tag.dart';

/// 一条待落盘日志。
@immutable
class _Entry {
  const _Entry(this.line, {required this.level, required this.immediate});

  final String line;
  final String level;
  final bool immediate;
}

/// 审计通道闭集（契约 `10` §10.2.6 的日志目录五文件）。
///
/// 与 [LogTag] 的分工：Tag 回答「谁写的」（壳侧/引擎侧），通道回答
/// 「这份文件回答哪一问」。一个写提醒求值的行 tag 是 `Router`，通道是
/// `reminders`——两者都不是多余的：按 Tag 数能判谁的错，按通道读能答问。
///
/// **闭集**：新增通道等于新增一个导出物，必须同时改契约与导出器。
abstract final class AuditLogChannel {
  /// 提醒求值与投递（「提醒为何触发或沉默」的唯一答案来源）。
  static const String reminders = 'reminders';

  /// 引擎动作时间序视图（与 `伙伴/audit/engine_actions.yaml` 同源）。
  static const String engineActions = 'engine-actions';

  static const List<String> all = <String>[reminders, engineActions];
}

/// 应用日志单例。
class AppLogger with LogBreadcrumbs {
  AppLogger._();

  static AppLogger? _instance;

  static AppLogger get instance => _instance ??= AppLogger._();

  /// 仅供测试：丢弃单例与全部状态，让下一个测试从干净状态开始。
  @visibleForTesting
  static void resetForTesting() {
    _instance?._close();
    _instance = null;
    diagnosticsProvider = null;
  }

  String? _previousLogDir;
  String? get previousLogDir => _previousLogDir;

  /// 重新探测落点并接着写。**生产路径用这个，不要用 [resetForTesting]。**
  ///
  /// 存在的理由：存储权限是运行时授予的，授权前后落点不同（私有 → 公共）。
  /// 落点被单例缓存，权限变了不会自动跟上；没有这个方法，调用方只能：
  /// (a) 一直显示旧落点；(b) 借测试专用 API 丢单例——(b) 会让缓冲里的行
  /// 静默消失，而它可能正是授权过程留下的证据。
  ///
  /// 实现上刻意复用同一个实例：先 flush 缓冲，再重跑探测，最后重新开文件。
  Future<LogStorage> refreshStorage({String? overrideDir}) async {
    await flush();
    final previous = logDirPath;
    _initializing = null;
    _initialized = false;
    _currentFileName = '';
    _currentBytes = 0;
    final next = await init(overrideDir: overrideDir);
    if (previous != null && !p.equals(previous, next.dirPath)) {
      _previousLogDir = previous;
    }
    return next;
  }

  /// 版本信息注入点。测试注入固定值，生产默认走 package_info_plus。
  ///
  /// 为什么做成注入：`writeMarker` 的 `appVersion` / `versionCode` 是 I6 的判据字段，
  /// 若只能从平台通道取，单元测试就永远验证不了那两个字段是否真的写进去了。
  static Future<({String version, int versionCode})> Function()? appInfoProvider;

  /// 运行时非隐私诊断快照注入点（由装配层绑定，上传日志时随包附带，绝不抛错）。
  static Future<Map<String, Object?>> Function()? diagnosticsProvider;

  /// 落点。
  static const String publicLogDirPath = '/storage/emulated/0/dshpartner/logs';
  static const int defaultMaxFiles = 36;
  static const int defaultMaxFileBytes = 2 * 1024 * 1024;
  static const int _maxDiagFiles = 12;

  /// 单条面包屑的字符上限（转发给混入，调用方与测试不必知道它定义在哪）。
  static const int maxBreadcrumbChars = LogBreadcrumbs.maxBreadcrumbChars;

  /// 面包屑时间戳与日志行共用同一格式。
  @override
  String formatBreadcrumbStamp(DateTime t) => formatLogTimestamp(t);

  LogStorage _storage = LogStorage.unavailable;
  final List<_Entry> _pending = <_Entry>[];
  int _maxFiles = defaultMaxFiles;
  int _maxFileBytes = defaultMaxFileBytes;
  String _currentFileName = '';
  int _currentBytes = 0;
  Future<LogStorage>? _initializing;
  bool _initialized = false;
  int _recentErrorCount = 0;
  DateTime? _lastErrorAt;

  String? get logDirPath => _storage.isAvailable ? _storage.dirPath : null;
  bool get isInitialized => _initialized;
  int get recentErrorCount => _recentErrorCount;
  DateTime? get lastErrorAt => _lastErrorAt;
  LogStorage get storage => _storage;

  /// 仅供测试：模拟达到滚动阈值后的换文件，验证新文件头。
  @visibleForTesting
  void rotateForTesting() => _openNewFileLocked();

  /// 当前这次运行正在写的日志文件名（未初始化或写不进去时为 null）。
  ///
  /// 「上传日志」只带这一份：历史日志属于上一次运行，对定位当前问题没有价值。
  String? get currentLogFileName =>
      _currentFileName.isEmpty ? null : _currentFileName;

  /// 初始化落点。幂等：并发调用共享同一次初始化。
  Future<LogStorage> init({
    String? overrideDir,
    int? maxFiles,
    int? maxFileBytes,
  }) {
    return _initializing ??= _doInit(
      overrideDir: overrideDir,
      maxFiles: maxFiles ?? defaultMaxFiles,
      maxFileBytes: maxFileBytes ?? defaultMaxFileBytes,
    );
  }

  Future<LogStorage> _doInit({
    required String? overrideDir,
    required int maxFiles,
    required int maxFileBytes,
  }) async {
    _maxFiles = maxFiles;
    _maxFileBytes = maxFileBytes;
    try {
      _storage = await _resolveStorage(overrideDir);
      if (!_storage.isAvailable) {
        _initialized = true;
        return _storage;
      }
      await _rotateExisting();
      _openNewFileLocked();
      _initialized = true;
    } catch (error) {
      _storage = LogStorage.unavailable;
      _initialized = true;
      _recordOwnError('日志目录初始化失败', error);
    }
    return _storage;
  }

  Future<LogStorage> _resolveStorage(String? overrideDir) async {
    if (overrideDir != null && overrideDir.isNotEmpty) {
      final Directory dir = Directory(overrideDir);
      await dir.create(recursive: true);
      return LogStorage(
        dirPath: dir.path,
        isPublic: false,
        isFallback: false,
      );
    }

    if (Platform.isAndroid && LogStorage.prefersPublicDirectory) {
      // 先问原生「这个目录能不能用」。直接 dart:io 建目录在 targetSdk=28 +
      // 未授权存储时会抛，而抛出来的原因（权限 vs 路径）在 Dart 侧不可分辨；
      // 走通道能拿到明确的 null / 路径，且给了原生一个发起授权的入口。
      try {
        final String? nativeDir = await StorageChannel().publicLogDir();
        if (nativeDir != null && nativeDir.isNotEmpty) {
          final Directory publicDir = Directory(nativeDir);
          // 建得出来不等于写得进去：分区存储/权限收紧时 create 成功、写失败。
          final File probe = File(p.join(publicDir.path, '.write_probe'));
          await probe.writeAsString('probe', flush: true);
          await probe.delete();
          return LogStorage(
            dirPath: publicDir.path,
            isPublic: true,
            isFallback: false,
          );
        }
      } catch (_) {
        // 通道不可用（原生未注册）或写入失败：落到下面的私有目录分支。
      }
    }

    try {
      final Directory support = await getApplicationSupportDirectory();
      final Directory dir = Directory(p.join(support.path, 'logs'));
      await dir.create(recursive: true);
      return LogStorage(
        dirPath: dir.path,
        isPublic: false,
        isFallback: LogStorage.prefersPublicDirectory,
      );
    } catch (error) {
      _recordOwnError('日志备用目录创建失败', error);
      return LogStorage.unavailable;
    }
  }

  static bool isDiagnosticLogName(String name) =>
      name.endsWith('-crash.log') ||
      name.endsWith('-anr.log') ||
      name.endsWith('-exit.log') ||
      name.endsWith('-native.log');

  /// 轮转：普通 `app-*.log` 最多保留 [_maxFiles] 个，异常/ANR/退出/原生诊断日志
  /// 单独按 [_maxDiagFiles] 保留，防止日常流水把崩溃和 ANR 现场文件顶掉。
  Future<void> _rotateExisting() async {
    final Directory dir = Directory(_storage.dirPath);
    final List<File> normal = <File>[];
    final List<File> diag = <File>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (name.startsWith('app-') && name.endsWith('.log')) {
        if (isDiagnosticLogName(name)) {
          diag.add(entity);
        } else {
          normal.add(entity);
        }
      }
    }
    Future<void> trim(List<File> list, int cap) async {
      if (list.length <= cap) return;
      list.sort((File a, File b) {
        final DateTime am = a.statSync().modified;
        final DateTime bm = b.statSync().modified;
        return am.compareTo(bm); // 最旧在前
      });
      final int removeCount = list.length - cap;
      for (int i = 0; i < removeCount; i++) {
        try {
          await list[i].delete();
        } catch (error) {
          _recordOwnError('日志轮转删除失败', error);
        }
      }
    }

    await trim(normal, _maxFiles);
    await trim(diag, _maxDiagFiles);
  }

  /// 用「当前时间」开一个新文件。调用前必须已确定落点可用。
  void _openNewFileLocked() {
    final DateTime now = DateTime.now();
    if (_currentFileName.isEmpty ||
        !_currentFileName.startsWith('app-') ||
        !_currentFileName.endsWith('.log')) {
      final String stamp = logDateStamp(now);
      // 先试当天的基名，装不下才往 `-2`、`-3` 顺延。**不能反过来先抢 -2**：
      // 那样每次冷启动都落在 `app-<日期>-2.log` 上，按基名找当天日志的读方
      // （导出、上传、崩溃排查）会全部落空。
      _currentFileName = _pickLogNameForStamp(stamp, allowBase: true);
    } else {
      final String stamp = logDateStamp(now);
      final File current = File(p.join(_storage.dirPath, _currentFileName));
      if (current.existsSync() && current.lengthSync() >= _maxFileBytes) {
        _currentFileName = _pickLogNameForStamp(stamp, allowBase: false);
      }
    }
    final File file = File(p.join(_storage.dirPath, _currentFileName));
    try {
      final bool isNew = !file.existsSync() || file.lengthSync() == 0;
      file.createSync(recursive: true);
      if (isNew) _writeFileHeaderLocked(file, now);
      _currentBytes = file.lengthSync();
    } catch (error) {
      _currentBytes = 0;
      _recordOwnError('日志文件头写入失败', error);
    }
  }

  /// 选一个当天还能写的文件名：基名([allowBase] 为真时)或 `-2`、`-3` 顺延。
  ///
  /// 判据是「不存在或还没写满」——文件不存在当然能写，写满了才往下一个号走。
  String _pickLogNameForStamp(String stamp, {required bool allowBase}) {
    if (allowBase) {
      final File base = File(p.join(_storage.dirPath, 'app-$stamp.log'));
      if (!base.existsSync() || base.lengthSync() < _maxFileBytes) {
        return 'app-$stamp.log';
      }
    }
    int n = 2;
    while (true) {
      final String candidate = 'app-$stamp-$n.log';
      final File f = File(p.join(_storage.dirPath, candidate));
      if (!f.existsSync() || f.lengthSync() < _maxFileBytes) return candidate;
      n += 1;
    }
  }

  void _writeFileHeaderLocked(File file, DateTime now) {
    final String line = '${_formatTimestamp(now)} | header | '
        'version=${AppVersion.version} mode=${AppVersion.buildMode}';
    file.writeAsStringSync('$line\n', mode: FileMode.append);
  }
  /// 一行日志的时间戳。**本地时间 + 显式偏移**（P8 缺陷 7）。
  ///
  /// 为什么不能直接用 `DateTime.toIso8601String()`：Dart 对**本地** [DateTime]
  /// 返回的是 `2026-11-07T02:38:04.123`（**没有偏移**），只有 UTC 才带 `Z`。
  /// 两种形态在文本上都「像」ISO8601，读者无从判断这是哪个时区的时间——
  /// 那正是缺陷 7 的现场：同一个 `08:00` 被读成两小时前。
  String _formatTimestamp(DateTime t) => formatLogTimestamp(t);

  /// `<yyyy-MM-ddTHH:mm:ss.SSS±HH:MM>`（本地时间 + 显式偏移）。
  ///
  /// **这是日志时间戳的唯一实现**：`app-*.log`、`reminders-*.log`、
  /// `engine-actions-*.log` 三处必须同形，否则按时间窗筛日志的读取方要
  /// 为每种文件各写一套解析。
  static String formatLogTimestamp(DateTime t) {
    String three(int v) => v.toString().padLeft(3, '0');
    String two(int v) => v.toString().padLeft(2, '0');
    final Duration offset = t.timeZoneOffset;
    final String sign = offset.isNegative ? '-' : '+';
    final Duration abs = offset.abs();
    return '${t.year}-${two(t.month)}-${two(t.day)}'
        'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}'
        '.${three(t.millisecond)}'
        '$sign${two(abs.inHours)}:${two(abs.inMinutes % 60)}';
  }

  /// 文件名里的日期段（`yyyyMMdd`，**本地日**）。
  ///
  /// 与导出的 `日志/reminders-<date>.log` 命名同一口径（契约 `10` §10.2.6）：
  /// 文件名按本地日切，日志行时间戳自带偏移——两者合起来才能回答
  /// 「这一行属于哪一天」。
  static String logDateStamp(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    final DateTime local = t.toLocal();
    return '${local.year}${two(local.month)}${two(local.day)}';
  }

  /// 拼一行。换行一律压成空格：日志是「一行一条」的格式，多行会破坏 grep 判据。
  String _line({
    required String level,
    required String tag,
    required String message,
  }) {
    final String flat = message.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    return '${_formatTimestamp(DateTime.now())} | $level | tag=$tag | $flat';
  }

  void _record(
    String level,
    String message, {
    required String tag,
    required bool immediate,
  }) {
    final String line = _line(level: level, tag: tag, message: message);
    // debug 下同时写 stdout：marionette 的 print zone 会把这一行喂进 logCollector，
    // 于是 MCP 的 `get_logs` 能看到应用日志（§13.7.2 的 M2 目的）。
    // 只在 debug 开：release 下 stdout 没人消费，白白多一次 IO。
    if (kDebugMode) {
      // ignore: avoid_print - 这一行本身就是「把日志交给 print zone」的手段。
      print(line);
    }
    if (immediate) {
      _appendSync(line);
    } else {
      _pending.add(_Entry(line, level: level, immediate: false));
      // 周期刷盘：只靠 flush() 显式调用是不够的——实测「点了按钮、日志文件里
      // 一行都没有」，因为进程被杀时缓冲随内存一起消失。诊断设施的核心判据是
      // 「出事之后还拿得到」，所以 INFO 也必须在秒级内落盘。
      // WARN/INFO 攒 1 秒一批：单条同步写的 IO 代价在大日志量下不可接受。
      _scheduleFlush();
    }
  }

  Timer? _flushTimer;

  void _scheduleFlush() {
    if (_flushTimer != null) return;
    _flushTimer = Timer(const Duration(seconds: 1), () {
      _flushTimer = null;
      // 故意不 await：调用方是同步的日志 API，不能因为落盘慢而阻塞业务。
      unawaited(flush());
    });
  }

  /// 同步追加一行。用于 ERROR：缓冲里的错误行在进程被杀时等于不存在。
  void _appendSync(String line) {
    if (!_storage.isAvailable) return;
    try {
      if (_currentFileName.isEmpty) _openNewFileLocked();
      // 超限先换文件，避免单文件无限增长（§13.2.1 的「按大小滚动」）。
      // 换文件只改 `_currentFileName`，下面统一按它构造目标文件。
      if (_currentBytes >= _maxFileBytes) _openNewFileLocked();
      final File target = File(p.join(_storage.dirPath, _currentFileName));
      target.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
      _currentBytes = target.lengthSync();
    } catch (error) {
      _recordOwnError('日志同步写失败', error);
    }
  }

  /// 把内存缓冲写入磁盘。
  Future<void> flush() async {
    if (_pending.isEmpty) return;
    if (!_storage.isAvailable) {
      _pending.clear();
      return;
    }
    final List<_Entry> batch = List<_Entry>.of(_pending);
    _pending.clear();
    try {
      if (_currentFileName.isEmpty) _openNewFileLocked();
      final StringBuffer buffer = StringBuffer();
      for (final _Entry entry in batch) {
        buffer.write(entry.line);
        buffer.write('\n');
      }
      if (_currentBytes >= _maxFileBytes) _openNewFileLocked();
      final File file = File(p.join(_storage.dirPath, _currentFileName));
      await file.writeAsString(
        buffer.toString(),
        mode: FileMode.append,
        flush: true,
      );
      _currentBytes = await file.length();
    } catch (error) {
      _recordOwnError('日志批量写失败', error);
    }
  }

  void d(String message, {String tag = '-'}) =>
      _record('DEBUG', message, tag: tag, immediate: false);

  void i(String message, {String tag = '-'}) =>
      _record('INFO', message, tag: tag, immediate: false);

  void w(String message, {String tag = '-'}) =>
      _record('WARN', message, tag: tag, immediate: false);

  void e(
    String message, {
    String tag = '-',
    Object? error,
    StackTrace? stackTrace,
  }) {
    _recentErrorCount++;
    _lastErrorAt = DateTime.now();
    final StringBuffer text = StringBuffer(message);
    if (error != null) {
      text.write(' | ${summarizeError(error)}');
    }
    // 首帧必留，同时抽取最多 6 帧脱敏包内代码坐标，避免底层工具帧掩盖真调用源。
    if (stackTrace != null) {
      final List<String> frames = _extractSafeFrames(stackTrace, maxFrames: 6);
      if (frames.isNotEmpty) {
        text.write(' | at=${frames.first}');
        if (frames.length > 1) {
          text.write(' | trace=${frames.join(' <- ')}');
        }
      }
    }
    // 只存剥掉线索段的短摘要：完整消息已经进日志行，面包屑再存一份就会
    // 在连续卡顿时自我扩张（见 stripEmbeddedCrumbs 的说明）。
    recordBreadcrumb('err:$tag', LogBreadcrumbs.stripEmbeddedCrumbs(message));
    _record('ERROR', text.toString(), tag: tag, immediate: true);
  }

  static final RegExp _absLibPrefixRe = RegExp(r'file:///[^\s)]+/lib/');

  static List<String> _extractSafeFrames(
    StackTrace stackTrace, {
    int maxFrames = 6,
  }) {
    final List<String> raw = stackTrace
        .toString()
        .split('\n')
        .map((String l) => l.trim())
        .where((String l) => l.isNotEmpty && l != '<asynchronous suspension>')
        .toList();
    if (raw.isEmpty) return const <String>[];

    String sanitize(String frame) =>
        frame.replaceAll(_absLibPrefixRe, 'package:dshpartner/');

    final List<String> chosen = <String>[];
    final String first = sanitize(raw.first);
    chosen.add(first);
    for (final String candidate in raw.skip(1)) {
      if (chosen.length >= maxFrames) break;
      final String s = sanitize(candidate);
      if (s.contains('package:dshpartner/') ||
          candidate.contains('package:dshpartner/')) {
        chosen.add(s);
      }
    }
    // 若工程内帧不足，再补原始顶层几帧助定位。
    for (final String candidate in raw.skip(1)) {
      if (chosen.length >= maxFrames) break;
      final String s = sanitize(candidate);
      if (!chosen.contains(s)) chosen.add(s);
    }
    return chosen;
  }

  /// 写上报标记（§13.4）。调用前先把缓冲落盘，否则标记指向的时间窗里缺行。
  Future<File> writeMarker({required String route, String? note}) async {
    await flush();
    final DateTime now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final String stamp = '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final ({String version, int versionCode}) info = await _readAppInfo();
    final List<String> files = await _listLogFileNames();
    final Map<String, Object?> payload = <String, Object?>{
      'at': _isoWithOffset(now),
      'appVersion': info.version,
      'versionCode': info.versionCode,
      'route': route,
      'recentErrorCount': _recentErrorCount,
      'lastErrorAt':
          _lastErrorAt == null ? null : _isoWithOffset(_lastErrorAt!),
      'logFiles': files,
      'note': note ?? '',
    };
    File marker=File(p.join(_storage.dirPath,'mark-$stamp.json'));
    for(int sequence=1;;sequence++){
      try{
        await marker.create(exclusive:true);
        break;
      }on FileSystemException{
        if(!await marker.exists()||sequence>1000) rethrow;
        marker=File(p.join(_storage.dirPath,'mark-$stamp-$sequence.json'));
      }
    }
    await marker.writeAsString(
      const JsonEncoder.withIndent('  ').convert(payload),
      flush: true,
    );
    return marker;
  }

  /// 本地时间 + 时区偏移，形如 `2026-11-02T14:23:11+08:00`。
  ///
  /// 为什么不用 `toIso8601String()`：它输出 UTC 或本地无偏移两种形态，
  /// Agent 按时间窗筛日志时无法判断这是哪个时区的时间。
  String _isoWithOffset(DateTime t) {
    final Duration offset = t.timeZoneOffset;
    final String sign = offset.isNegative ? '-' : '+';
    final Duration abs = offset.abs();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)}'
        'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}'
        '$sign${two(abs.inHours)}:${two(abs.inMinutes % 60)}';
  }

  Future<List<String>> _listLogFileNames() async {
    if (!_storage.isAvailable) return const <String>[];
    final List<String> names = <String>[];
    try {
      await for (final FileSystemEntity entity
          in Directory(_storage.dirPath).list(followLinks: false)) {
        if (entity is! File) continue;
        final String name = p.basename(entity.path);
        if (name.startsWith('app-') && name.endsWith('.log')) {
          names.add(name);
        }
      }
    } catch (error) {
      _recordOwnError('日志文件列举失败', error);
      return const <String>[];
    }
    names.sort();
    return names;
  }

  /// 启动阶段取版本号的只读入口：让启动行与文件头使用同一套来源。
  ///
  /// 不暴露可变状态；测试可注入 [appInfoProvider] 得到精确断言。
  static Future<({String version, int versionCode})> readAppInfoForTesting() =>
      AppLogger.instance._readAppInfo();

  Future<({String version, int versionCode})> _readAppInfo() async {
    final Future<({String version, int versionCode})> Function()? provider =
        appInfoProvider;
    if (provider != null) {
      try {
        return await provider();
      } catch (error) {
        _recordOwnError('版本信息提供器失败', error);
        return (version: 'unknown', versionCode: 0);
      }
    }
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      return (version: info.version, versionCode: int.tryParse(info.buildNumber) ?? 0);
    } catch (error) {
      _recordOwnError('版本信息读取失败', error);
      return (version: 'unknown', versionCode: 0);
    }
  }

  /// 清日志（§13.5 L4）。只删自己写的文件，不碰业务数据、不碰同目录其他文件。
  Future<void> clear() async {
    _pending.clear();
    if (!_storage.isAvailable) return;
    try {
      await for (final FileSystemEntity entity
          in Directory(_storage.dirPath).list(followLinks: false)) {
        if (entity is! File) continue;
        final String name = p.basename(entity.path);
        final bool mine = (name.startsWith('app-') && name.endsWith('.log')) ||
            (name.startsWith('mark-') && name.endsWith('.json')) ||
            name == '.write_probe';
        if (mine) await entity.delete();
      }
    } catch (error) {
      _recordOwnError('日志清理失败', error);
    }
    _recentErrorCount = 0;
    _lastErrorAt = null;
    _openNewFileLocked();
  }

  void _close() {
    // 先落盘再丢缓冲：_close 的调用方（resetForTesting / 热重启）之后不会再有
    // 机会写这几行，直接 clear 等于把它们删掉。
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    clearBreadcrumbs();
    _storage = LogStorage.unavailable;
    _initialized = false;
    _currentFileName = '';
  }

  /// 写一行**审计通道**日志（契约 `10` §10.2.6）。
  ///
  /// 与 [i] / [w] 的差别只在落点：`app-<date>.log` 是壳侧流水，而
  /// `reminders-<date>.log` / `engine-actions-<date>.log` 是**导出包的第二输入**
  /// ——导出器按文件名逐日取用（`bundle_exporter.dart` 的 `_writeLogs`）。
  ///
  /// ## 为什么同步写
  ///
  /// 这两份文件是导出动作的输入。走 [i] 的 1 秒缓冲，会让「刚做出的决定」
  /// 在导出那一刻还不存在——表现为「日志文件里什么都没有」，而调用方
  /// 明明调过日志 API。缺陷 8/9 的判据是**文件内容**，不是「调用过方法」，
  /// 所以这里必须是同步落盘。
  ///
  /// ## 失败静默
  ///
  /// 与全部日志设施同一纪律：落盘失败不得升级成业务故障（契约 `13` §13.1）。
  void audit(
    String channel,
    String event,
    Map<String, String> fields, {
    DateTime? at,
  }) {
    assert(
      AuditLogChannel.all.contains(channel),
      '未知审计通道 $channel（闭集见 AuditLogChannel.all）',
    );
    if (!_storage.isAvailable) return;
    final DateTime now = at ?? DateTime.now();
    final StringBuffer line = StringBuffer()
      ..write(formatLogTimestamp(now))
      ..write(' | ')
      ..write(event);
    for (final MapEntry<String, String> e in fields.entries) {
      line
        ..write(' | ')
        ..write(e.key)
        ..write('=')
        ..write(e.value);
    }
    try {
      File(
        p.join(_storage.dirPath, '$channel-${logDateStamp(now)}.log'),
      ).writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
    } catch (error) {
      _recordOwnError('独立日志写失败', error);
    }
  }

  // ---------------------------------------------------------------------------

  void _recordOwnError(String action, Object error) {
    // 日志设施自身的失败不能把业务带崩，留下的类型与码是唯一可追溯信息。
    debugPrint('$action ${summarizeError(error)}');
  }

  // 静态工具：给业务侧打日志时用，保证「不记正文」这条纪律只有一个实现。
  // ---------------------------------------------------------------------------

  /// `len=<长度> hash=<sha1 前 12>`。不含原文。
  static String summarizeText(String? text) {
    if (text == null || text.isEmpty) return 'len=0';
    return AppLogCapturePolicyState.summarize(text);
  }

  /// `type=<runtimeType> code=<code>`。
  ///
  /// **不读取 `toString()` / `message` / `path`**（`AGENTS` §9）：仅解包 [DriftRemoteException]
  /// 并从已知标准异常提取数字或稳定错误码字段。
  static String summarizeError(Object? error, {String? code}) {
    Object? root = error;
    while (root is DriftRemoteException) {
      root = root.remoteCause;
    }
    final String type = root == null ? 'null' : root.runtimeType.toString();
    String? resolvedCode = code;
    if (resolvedCode == null && root != null) {
      if (root is PlatformException) {
        if (root.code.isNotEmpty) resolvedCode = root.code;
      } else if (root is SqliteException) {
        resolvedCode = 'sqlite_${root.extendedResultCode}';
      } else if (root is SocketException) {
        final int? osCode = root.osError?.errorCode;
        if (osCode != null) resolvedCode = 'os_$osCode';
      } else if (root is FileSystemException) {
        final int? osCode = root.osError?.errorCode;
        if (osCode != null) resolvedCode = 'os_$osCode';
      }
      resolvedCode ??= _structuredCodeOf(root);
    }
    return resolvedCode == null ? 'type=$type' : 'type=$type code=$resolvedCode';
  }

  /// 取异常自带的**结构化错误码**（形如 `code` 的 String 属性），取不到给 null。
  ///
  /// 为什么要有这一处：宿主回 `ok:false` 时抛的是 `DshRemoteException`，它的
  /// `code` 是上游稳定码（`gateway/bad-request`、`session/not-found`、
  /// `session/agent-busy` 等）。只记 `type=DshRemoteException` 等于什么都没记：
  /// 2026-12-01 报告回收 2350 条翻页失败，日志里全是这个类型名，宿主侧同期
  /// 只有成功行，两边都定不出真因。
  ///
  /// 判据刻意用 `Object?` 加 dynamic（与 `hostErrorCodeOf` 同一条思路）：本文件
  /// 不引 vendored 协议包，凡是有 String `code` 属性的异常（`DshRemoteException`、
  /// `HostLinkError`、`PlatformException`）都命中。**只取码，不取 message**。
  static String? _structuredCodeOf(Object? error) {
    if (error == null) return null;
    try {
      final Object? code = (error as dynamic).code;
      return code is String && code.isNotEmpty ? code : null;
    } on Object {
      // 没有 code 属性的异常（`StateError` / `TimeoutException`）走这里。
      return null;
    }
  }
}