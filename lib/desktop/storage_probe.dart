part of 'storage_root.dart';

/// 普通 Win32 路径名无法寻址超过该长度的文件，而 SQLite 的附属文件名由库名
/// 派生（回滚日志要多出 8 个字符）。实测系统 SQLite 与宿主原生调用都按普通
/// 路径名寻址，位置过深时它们会在目录或库文件已经建出来之后才失败，留下空目录
/// 或 0 字节空库。该常量只用于解释一次**已经失败**的探测，从不单独用来判定
/// 可用性——可用性只由实跑结果决定。
const _plainPathLimit = 259;

/// 一次探测的结论。`occupied` 表示探测位置事先已被占用，此时不碰它。
final class _ProbeResult {
  const _ProbeResult(
    this.failure, {
    this.occupied = false,
    this.cleanupFailed = false,
  });
  final String? failure;
  final bool occupied;
  final bool cleanupFailed;
}

/// 分配或搬迁之前，在候选位置用**与生产完全相同的读写与只读形态**实际跑一遍
/// 派生路径。能证明才分配；不能证明就拒绝，绝不先留下已发布目录或空库。
extension _StorageProbe on DesktopStorage {
  /// 预检 [parent] 能否真正承载本应用的数据根。
  ///
  /// 长名探测与真实叶子等长，因此每条派生路径都与正式分配时一样长；它通过即
  /// 放行。只有它失败时才追加一次短名对照，用来区分两种原因：
  /// 短名能过说明位置本身可用、只是本应用的固定长名放不下，报 `path-too-deep`；
  /// 短名也不过说明位置本身不可用，报原始失败码。
  void _proveDerivedPaths(Directory parent) {
    final longest = _probe(parent, _probeLeaf(_leaf.length));
    if (longest.failure == null) return;
    // 事先被占用的位置一律不碰，也不允许被归因成「太深」。
    if (longest.occupied || longest.cleanupFailed) {
      throw const StorageFailure('path-unusable');
    }
    final shortest = _probe(parent, _probeLeaf(_shortProbeLeaf));
    if (shortest.occupied || shortest.cleanupFailed) {
      throw const StorageFailure('path-unusable');
    }
    if (shortest.failure == null) throw const StorageFailure('path-too-deep');
    // 两级探测都失败时，按含附属文件后缀的最长派生路径给出归因。
    var derived = 0;
    for (final db in PartnerDb.values) {
      for (final suffix in const ['', '-wal', '-shm', '-journal']) {
        final length = p
            .join(parent.path, _leaf, 'db', '${db.fileName}$suffix')
            .length;
        if (length > derived) derived = length;
      }
    }
    throw StorageFailure(
      derived > _plainPathLimit ? 'path-too-deep' : longest.failure!,
    );
  }

  /// 生成总长度恰为 [length] 的探测叶子名；与真实叶子等长时派生路径等长。
  String _probeLeaf(int length) {
    final prefix = '${channel.name}-';
    final body = _hash(['probe', _scope, const Uuid().v4()]);
    final size = length - prefix.length;
    if (size >= body.length) return '$prefix$body';
    return prefix + body.substring(0, size);
  }

  /// 短名对照只用于归因，从不参与正式分配。
  int get _shortProbeLeaf => '${channel.name}-'.length + 1;

  /// 探测目录从不登记。创建前失败时只在路径确实不存在时继续归因；创建后只在
  /// 身份与内容均可核实时回收，否则保留现场并拒绝。
  _ProbeResult _probe(Directory parent, String leaf) {
    final probe = Directory(p.join(parent.path, leaf));
    if (FileSystemEntity.typeSync(probe.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return const _ProbeResult('path-unusable', occupied: true);
    }
    String? identity;
    String? failure;
    var created = false;
    final folders = <String, String>{};
    try {
      _host.createPrivate(probe);
      created = true;
      identity = _host.directoryId(probe);
      _runProbe(probe, folders);
    } on StorageFailure catch (error) {
      failure = error.code;
    } on Object {
      failure = 'path-unusable';
    }
    if (!created) {
      try {
        if (FileSystemEntity.typeSync(probe.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          return _ProbeResult(failure!, cleanupFailed: true);
        }
      } on Object {
        return _ProbeResult(failure!, cleanupFailed: true);
      }
      return _ProbeResult(failure!);
    }
    if (identity == null || !_removeProbe(probe, identity, folders)) {
      return _ProbeResult(failure ?? 'path-unusable', cleanupFailed: true);
    }
    return _ProbeResult(failure);
  }

  /// 逐条覆盖正式分配必然产生的路径：全部固定子目录，以及四个库文件连同它们的
  /// WAL / 共享内存 / 回滚日志。`run`、`office` 这类按需创建的两级哈希目录当前
  /// 没有生产调用方，不纳入预检，避免为尚未接线的路径提前拒绝可用位置。
  void _runProbe(Directory probe, Map<String, String> folders) {
    _safeDirectory(probe);
    _host.checkPrivate(probe);
    for (final name in DesktopPaths._folders) {
      final folder = Directory(p.join(probe.path, name))..createSync();
      folders[folder.path] = _host.directoryId(folder);
      _privateDirectory(folder);
    }
    for (final db in PartnerDb.values) {
      _proveDatabase(File(p.join(probe.path, 'db', db.fileName)));
    }
  }

  /// 逐个跑生产实际使用的形态：普通读写打开及其 WAL 与回滚日志、带附属文件的
  /// 只读打开、干净关闭后的 immutable 只读打开。三者必须同一处都成立。
  void _proveDatabase(File file) {
    ensureSqliteLibraryBinding();
    // 宿主同样按普通路径名寻址，库文件本身也要先通过它的检查，
    // 否则预检会比正式校验宽松。
    file.createSync(exclusive: true);
    _regular(file);
    final journal = File('${file.path}-journal');
    final wal = File('${file.path}-wal');
    final shm = File('${file.path}-shm');
    for (final sidecar in [journal, wal, shm]) {
      if (sidecar.existsSync()) _regular(sidecar);
    }
    final writer = sqlite3.open(file.path);
    try {
      writer.execute('PRAGMA journal_mode = WAL');
      writer.execute('CREATE TABLE probe (id INTEGER PRIMARY KEY, body TEXT)');
      writer.execute("INSERT INTO probe (body) VALUES ('ok')");
      if (!wal.existsSync()) throw const StorageFailure('path-unusable');
      _regular(wal);
      if (shm.existsSync()) _regular(shm);
      final sidecarReader = sqlite3.open(file.path, mode: OpenMode.readOnly);
      try {
        _probeHealthy(sidecarReader);
      } finally {
        sidecarReader.dispose();
      }
      writer.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      writer.execute('PRAGMA journal_mode = DELETE');
      writer.execute('BEGIN');
      writer.execute("INSERT INTO probe (body) VALUES ('rollback')");
      if (!journal.existsSync()) throw const StorageFailure('path-unusable');
      _regular(journal);
      writer.execute('ROLLBACK');
      if (writer.select('SELECT count(*) AS c FROM probe').single['c'] != 1) {
        throw const StorageFailure('path-unusable');
      }
    } finally {
      writer.dispose();
    }
    if (wal.existsSync() || journal.existsSync() || shm.existsSync()) {
      throw const StorageFailure('path-unusable');
    }
    final cleanReader = sqlite3.open(
      file.uri.replace(query: 'immutable=1').toString(),
      uri: true,
      mode: OpenMode.readOnly,
    );
    try {
      _probeHealthy(cleanReader);
    } finally {
      cleanReader.dispose();
    }
  }

  void _probeHealthy(Database db) {
    final check = db.select('PRAGMA quick_check');
    if (check.length != 1 || check.single.values.single != 'ok') {
      throw const StorageFailure('path-unusable');
    }
  }

  /// 只回收本轮建出且身份未变的普通目录和已知产物，不递归删除。
  bool _removeProbe(
    Directory probe,
    String identity,
    Map<String, String> folders,
  ) {
    try {
      final rootType = FileSystemEntity.typeSync(
        probe.path,
        followLinks: false,
      );
      if (rootType == FileSystemEntityType.notFound) return true;
      if (rootType != FileSystemEntityType.directory ||
          _host.redirected(probe.path) ||
          _host.directoryId(probe) != identity) {
        return false;
      }
      final knownFolders = DesktopPaths._folders.toSet();
      final knownFiles = {
        for (final db in PartnerDb.values)
          for (final suffix in const ['', '-wal', '-shm', '-journal'])
            '${db.fileName}$suffix',
      };
      final files = <File>[];
      final directories = <Directory>[];
      for (final item in probe.listSync(followLinks: false)) {
        final name = p.basename(item.path);
        final path = p.join(probe.path, name);
        final expected = folders[path];
        if (!knownFolders.contains(name) ||
            expected == null ||
            FileSystemEntity.typeSync(path, followLinks: false) !=
                FileSystemEntityType.directory ||
            _host.redirected(path)) {
          return false;
        }
        final folder = Directory(path);
        if (_host.directoryId(folder) != expected) return false;
        final children = folder.listSync(followLinks: false);
        if (name == 'db') {
          for (final child in children) {
            final fileName = p.basename(child.path);
            final filePath = p.join(path, fileName);
            if (!knownFiles.contains(fileName) ||
                FileSystemEntity.typeSync(filePath, followLinks: false) !=
                    FileSystemEntityType.file ||
                _host.redirected(filePath)) {
              return false;
            }
            files.add(File(filePath));
          }
        } else if (children.isNotEmpty) {
          return false;
        }
        directories.add(folder);
      }
      for (final file in files) {
        _regular(file);
        file.deleteSync();
      }
      for (final folder in directories) {
        final path = folder.path;
        final expected = folders[path];
        if (expected == null ||
            FileSystemEntity.typeSync(path, followLinks: false) !=
                FileSystemEntityType.directory ||
            folder.listSync(followLinks: false).isNotEmpty ||
            _host.redirected(path) ||
            _host.directoryId(folder) != expected) {
          return false;
        }
        folder.deleteSync();
      }
      if (FileSystemEntity.typeSync(probe.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          probe.listSync(followLinks: false).isNotEmpty ||
          _host.redirected(probe.path) ||
          _host.directoryId(probe) != identity) {
        return false;
      }
      probe.deleteSync();
      return FileSystemEntity.typeSync(probe.path, followLinks: false) ==
          FileSystemEntityType.notFound;
    } on Object {
      return false;
    }
  }
}
