import 'dart:io';

import '../router/tools/domain_ports.dart';

/// 工作区当日活动的**真实执行器**（方案 P2-c）。
///
/// ## 为什么改成纯 Dart 扫描
///
/// 旧实现从 App 进程 `Process.run` rootfs 里的 Python
/// （`/opt/python/bin/python3.12`）。Android 内置腿上这个二进制要靠 proot
/// 才能 exec，而 proot 是 APK 的 native 库、Dart 侧没有那条链路——设备实测
/// `run-as ... python3.12 --version` 直接 `No such file or directory`，
/// 于是工具永远返回 `unknown/python-unavailable`，等于把「查不到」硬编码了。
///
/// 但 [workspaceRoot] 本来就是 App 私有目录（`filesDir`），Dart 用 `dart:io`
/// 直接读得到。当前工程真正的「当日落盘」分布在三处（见 `docs/STATE.md`
/// 与设备 `run-as ... ls -R files/` 实测）：
///
/// | 区域 | 物理位置 | 算什么 |
/// |---|---|---|
/// | 应用日志 | `files/logs/app-YYYYMMDD.log` | 当日运行与交付记录 |
/// | 心智 MD | `files/personas/**/*.md` | 记忆、episode、叙事正文 |
/// | 业务库 / 资料 | `files/db/*`、`files/inbox/*`、`files/exports/*` | 当天被写过的结构化事实 |
///
/// 三态语义保持 P2-c 不变：
///
/// | 情形 | 三态 |
/// |---|---|
/// | 根不可读 / 三处都不存在 / 扫描出错 | `unknown`（带稳定 reason） |
/// | 可读且当天零落盘 | `none`（**确定没有**） |
/// | 当天有落盘 | `has`（带 count / totalBytes / asOf / files） |
///
/// 纯 Dart 也更贴合「调一次工具就够，不必派活」——连子进程都不起，
/// `create_assignment` 计数恒 0。宿主侧 `assets/tools/ledger_day.py` 保留，
/// 供桌面宿主腿的外部脚本流程使用；本类不再依赖它。
///
/// [pythonExecutable] / [scriptPath] / [timeout] 保留在构造签名里是为兼容
/// 既有装配点，纯 Dart 路径不读取它们。
class LedgerDayRunner {
  LedgerDayRunner({
    this.pythonExecutable = '',
    this.scriptPath = '',
    required this.workspaceRoot,
    this.timeout = const Duration(seconds: 20),
  });

  /// 兼容字段：纯 Dart 扫描不使用（见类注释）。
  final String pythonExecutable;
  final String scriptPath;

  /// App 私有目录绝对路径（`filesDir`）。
  final String workspaceRoot;

  /// 兼容字段：纯 Dart 同步扫描不使用。
  final Duration timeout;

  /// 单轮扫描的实体预算，超出即 unknown（不把「没扫完」说成「没有」）。
  static const int _maxEntities = 5000;

  Future<WorkspaceActivityReport> call({
    String? workspaceKey,
    String? date,
  }) async {
    final DateTime? parsed = (date == null || date.trim().isEmpty)
        ? DateTime.now()
        : DateTime.tryParse(date.trim());
    if (parsed == null) return _unknown(workspaceKey, date, 'bad-date');

    final Directory base = Directory(workspaceRoot);
    if (!base.existsSync()) {
      return _unknown(workspaceKey, date, 'workspace-not-readable');
    }

    final List<Directory> roots = <Directory>[
      Directory('$workspaceRoot/logs'),
      Directory('$workspaceRoot/personas'),
      Directory('$workspaceRoot/db'),
      Directory('$workspaceRoot/inbox'),
      Directory('$workspaceRoot/exports'),
    ].where((Directory d) => d.existsSync()).toList(growable: false);
    if (roots.isEmpty) {
      return _unknown(workspaceKey, date, 'no-known-roots');
    }

    final DateTime start = DateTime(parsed.year, parsed.month, parsed.day);
    final DateTime end = start.add(const Duration(days: 1));
    final String dateLabel = _dateLabel(start);
    final String asOf = _minuteLabel(DateTime.now());
    final DateTime now = DateTime.now();
    final List<Map<String, Object?>> files = <Map<String, Object?>>[];
    int totalBytes = 0;
    int seen = 0;

    for (final Directory root in roots) {
      final List<FileSystemEntity> entities;
      try {
        entities = root.listSync(recursive: true, followLinks: false);
      } catch (_) {
        return _unknown(workspaceKey, date, 'root-read-failed');
      }
      for (final FileSystemEntity entity in entities) {
        if (++seen > _maxEntities) {
          return _unknown(workspaceKey, date, 'scan-budget-exceeded');
        }
        if (entity is! File || !_countsAsLedger(entity.path)) continue;
        final FileStat stat = entity.statSync();
        if (stat.modified.isBefore(start) || !stat.modified.isBefore(end)) {
          continue;
        }
        files.add(<String, Object?>{
          'path': entity.path,
          'bytes': stat.size,
          'mtime': _secondLabel(stat.modified),
          'entry_id': '',
          'writing': now.difference(stat.modified).inSeconds < 90,
        });
        totalBytes += stat.size;
      }
    }

    if (files.isEmpty) {
      return WorkspaceActivityReport(
        state: WorkspaceActivityState.none,
        workspaceKey: workspaceKey ?? '',
        date: dateLabel,
        asOf: asOf,
      );
    }
    files.sort(
      (Map<String, Object?> a, Map<String, Object?> b) =>
          (a['mtime'] as String).compareTo(b['mtime'] as String),
    );
    return WorkspaceActivityReport(
      state: WorkspaceActivityState.has,
      workspaceKey: workspaceKey ?? '',
      date: dateLabel,
      asOf: asOf,
      count: files.length,
      totalBytes: totalBytes,
      files: files,
    );
  }

  /// 只有「会被人读到的当日事实」进报告：日志、MD、库文件与资料文件。
  /// 排除 SQLite 的 `-wal` / `-shm` 这类实现细节，避免把内部抖动当落盘。
  bool _countsAsLedger(String path) {
    final String lower = path.toLowerCase();
    if (lower.endsWith('-wal') || lower.endsWith('-shm') ||
        lower.endsWith('.journal') || lower.endsWith('.tmp')) {
      return false;
    }
    return lower.endsWith('.log') ||
        lower.endsWith('.md') ||
        lower.endsWith('.db') ||
        lower.endsWith('.json') ||
        lower.endsWith('.txt') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.yml') ||
        lower.endsWith('.pdf') ||
        lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.webp');
  }

  WorkspaceActivityReport _unknown(String? key, String? date, String reason) =>
      WorkspaceActivityReport(
        state: WorkspaceActivityState.unknown,
        workspaceKey: key ?? '',
        date: date ?? '',
        reason: reason,
      );

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _dateLabel(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

  static String _secondLabel(DateTime d) =>
      '${_dateLabel(d)}T${_two(d.hour)}:${_two(d.minute)}:${_two(d.second)}';

  static String _minuteLabel(DateTime d) =>
      '${_dateLabel(d)} ${_two(d.hour)}:${_two(d.minute)}';
}
