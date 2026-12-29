import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider_windows/path_provider_windows.dart';

/// 桌面选择器只在用户打开后列出一级目录。读取原件和授予工作区权限
/// 由各自的调用方处理，选择位置不会把资料库条目解释为本机路径。
class DesktopLocation {
  const DesktopLocation(
    this.path,
    this.label, {
    this.folder = true,
    this.drive = false,
  });
  final String path;
  final String label;
  final bool folder;
  final bool drive;
}

class DesktopFolders {
  const DesktopFolders();

  Future<List<DesktopLocation>> places() async {
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final result = <DesktopLocation>[];
    if (home != null) {
      result.add(DesktopLocation(home, '个人文件夹'));
    }
    if (Platform.isWindows) {
      final windows = PathProviderWindows();
      // Windows Known Folder IDs. The non-FFI analyzer stub exposes no
      // WindowsKnownFolder constants; store system identities, never paths.
      Future<String?> resolve(String id) => windows.getPath(id);
      for (final (id, label) in const [
        ('{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}', '桌面'),
        ('{FDD39AD0-238F-46AF-ADB4-6C85480369C7}', '文档'),
        ('{374DE290-123F-4565-9164-39C4925E467B}', '下载'),
        ('{33E28130-4E1E-4676-835A-98395C3BC3BB}', '图片'),
      ]) {
        try {
          final location = await resolve(id);
          if (location != null && location.isNotEmpty) {
            result.add(DesktopLocation(location, label));
          }
        } on Exception {
          // 被系统禁用的快捷位置略过，仍可从磁盘或路径进入。
          continue;
        }
      }
      final drives = DynamicLibrary.open(
        'kernel32.dll',
      ).lookupFunction<Uint32 Function(), int Function()>('GetLogicalDrives')();
      for (var i = 0; i < 26; i++) {
        if ((drives & (1 << i)) == 0) continue;
        final letter = String.fromCharCode(65 + i);
        result.add(DesktopLocation('$letter:\\', '$letter 盘', drive: true));
      }
    } else {
      result.add(const DesktopLocation('/', '根目录', drive: true));
    }
    return result;
  }

  Stream<void> changes(String path) => Directory(path)
      .watch(
        events:
            FileSystemEvent.create |
            FileSystemEvent.delete |
            FileSystemEvent.move,
      )
      .map<void>((_) {});

  Future<List<DesktopLocation>> contents(
    String path, {
    required bool foldersOnly,
  }) async {
    final result = <DesktopLocation>[];
    await for (final file in Directory(path).list()) {
      final folder = file is Directory;
      if (!folder && (foldersOnly || file is! File)) continue;
      result.add(
        DesktopLocation(file.path, p.basename(file.path), folder: folder),
      );
    }
    result.sort(
      (a, b) => a.folder == b.folder
          ? a.label.toLowerCase().compareTo(b.label.toLowerCase())
          : a.folder
          ? -1
          : 1,
    );
    return result;
  }
}
