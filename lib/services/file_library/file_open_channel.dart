/// 「用其它应用打开」的原生通道（契约 `12` §12.6.3）。
///
/// ## 为什么这件事不能只靠 Dart
///
/// 详情页那个按钮写着「用其它应用打开」。在补这条通道之前，它的实现只是
/// 一句 `SnackBar('原件：<path>')`——**按钮名承诺了一个动作，点了什么都没发生**。
/// 那正是用户明令禁止的形态（「不允许砍我的功能」）。
///
/// Dart 侧起不了这条 intent：targetSdk ≥ 24 上 `file://` URI 会抛
/// `FileUriExposedException`，必须经 `FileProvider` 换成 `content://`。
///
/// ## 错误码是闭集，且不含路径
///
/// 原生侧返回的 `code` 只有下面 [FileOpenCode] 里的几个值。**路径不进日志、
/// 不进提示文案**（`11` §11.5 证据纪律）：用户看到「原件打不开」比看到一串
/// `/data/user/0/...` 更有用，而日志里带路径等于把设备目录结构带出设备。
library;

import 'package:flutter/services.dart';

/// 打开原件的稳定结果码（与 Kotlin 侧逐字一致，改一处必须改两处）。
abstract final class FileOpenCode {
  static const String ok = 'ok';

  /// 没有可用的 Android Context（通道未接线或 Activity 已销毁）。
  static const String noContext = 'E_NO_CONTEXT';

  /// 调用方没给路径。
  static const String argMissing = 'E_ARG_MISSING';

  /// 路径不是绝对路径 / 不是文件 / 长度为 0——原件真的不在了。
  static const String fileInvalid = 'E_FILE_INVALID';

  /// 扩展名不在已知表里，起 VIEW intent 只会得到「没有可打开的应用」。
  static const String noMime = 'E_NO_MIME';

  /// 复制到共享缓存失败（磁盘满 / 权限）。
  static const String copyFailed = 'E_COPY_FAILED';

  /// FileProvider 拿不到 URI（文件不在共享面内）。
  static const String provider = 'E_PROVIDER';

  /// 系统里没有能处理这个类型的应用。
  static const String noHandler = 'E_NO_HANDLER';

  static const String security = 'E_SECURITY';
  static const String unexpected = 'E_UNEXPECTED';

  /// 目标不是**存在且非空**的目录（导出包目录被删了 / 传错了路径）。
  static const String notDirectory = 'E_NOT_DIRECTORY';

  /// 打包 zip 失败（磁盘满 / 文件读不出来）。
  static const String zipFailed = 'E_ZIP_FAILED';

  /// 分享 intent 起不来（没有能收 zip 的应用）。
  static const String shareFailed = 'E_SHARE_FAILED';
}

/// 打开结果。
class FileOpenResult {
  const FileOpenResult({required this.ok, required this.code, this.mime});

  final bool ok;
  final String code;

  /// 判定出的 MIME（成功与部分失败都带），供界面说清「当成什么类型打开」。
  final String? mime;

  /// 给用户看的一句话。**不含路径、不含异常字符串。**
  String get message => switch (code) {
    FileOpenCode.ok => '已交给其它应用打开',
    FileOpenCode.fileInvalid => '原件不在原位置了。',
    FileOpenCode.noMime => '这个类型的文件系统里没有能打开的。',
    FileOpenCode.noHandler => '没有能打开这种文件的应用。',
    FileOpenCode.copyFailed => '准备打开时失败了，可能是存储空间不足。',
    FileOpenCode.provider => '这个文件不在可共享的位置。',
    FileOpenCode.security => '系统拒绝了这次打开。',
    FileOpenCode.argMissing => '原件路径缺失。',
    FileOpenCode.noContext => '这会儿无法调用系统应用，稍后再试。',
    FileOpenCode.notDirectory => '这个导出目录不在了。',
    FileOpenCode.zipFailed => '打包时失败了，可能是存储空间不足。',
    FileOpenCode.shareFailed => '没有能接收这个包的应用。',
    _ => '打不开这个文件。',
  };
}

/// 「用其它应用打开」通道。
class FileOpenChannel {
  FileOpenChannel({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  /// 通道名与 Kotlin 侧 `FileOpenPlugin.CHANNEL` 一致。
  static const String channelName = 'dshpartner/file_open';

  final MethodChannel _channel;

  /// 打开一个 App 私有目录下的文件。
  ///
  /// **永不抛**：任何失败都折成 [FileOpenResult]（`code` 为稳定码）。
  /// 理由与对话入口同：调用方是「用户按了按钮」，抛出去只会变成一个没人
  /// 处理的异步异常，界面上表现为点了没反应——那正是本通道要消灭的形态。
  Future<FileOpenResult> openFile(String path, {String? title}) async {
    if (path.isEmpty) {
      return const FileOpenResult(ok: false, code: FileOpenCode.argMissing);
    }
    try {
      final Map<String, Object?>? raw = await _channel
          .invokeMapMethod<String, Object?>('openFile', <String, Object?>{
            'filePath': path,
            'title': title,
          });
      if (raw == null) {
        return const FileOpenResult(ok: false, code: FileOpenCode.unexpected);
      }
      return FileOpenResult(
        ok: raw['ok'] == true,
        code: (raw['code'] as String?) ?? FileOpenCode.unexpected,
        mime: raw['mime'] as String?,
      );
    } on MissingPluginException {
      // 通道没接线时不要假装成功：如实说「这会儿调不动系统应用」。
      return const FileOpenResult(ok: false, code: FileOpenCode.noContext);
    } on PlatformException catch (error) {
      // **只取 code**：`error.message` 可能带路径。
      return FileOpenResult(
        ok: false,
        code: error.code.isEmpty ? FileOpenCode.unexpected : error.code,
      );
    } catch (_) {
      return const FileOpenResult(ok: false, code: FileOpenCode.unexpected);
    }
  }

  /// 用系统文件管理器**打开一个目录**（`ACTION_VIEW` + `content://`）。
  ///
  /// ## 为什么需要它（2026-11-06 视觉验收 A4-②）
  ///
  /// 导出包落在 `files/exports/<bundleId>`，而 `/sdcard/Android/data/...` 在
  /// 这些 ROM 上不存在——用户既看不到、也拿不走。成功卡只写一句「在导出
  /// 目录下」，等于把包藏起来。这里把 FileProvider 的 `content://` URI 交给
  /// 系统文件管理器，用户至少能看见目录里有什么、能点进去。
  ///
  /// **共享面不扩**：`file_paths.xml` 已开 `files-path`，`exports/` 在它下面，
  /// 不需要新增一条 root-path。
  Future<FileOpenResult> openDirectory(String path, {String? title}) async {
    if (path.isEmpty) {
      return const FileOpenResult(ok: false, code: FileOpenCode.argMissing);
    }
    return _invoke('openDirectory', <String, Object?>{
      'path': path,
      'title': title,
    });
  }

  /// 把一个**目录**打成 zip 后交给系统分享（`ACTION_SEND` + `content://`）。
  ///
  /// 单个目录不能直接 `ACTION_SEND`（多数接收方不认文件夹），所以原生侧先
  /// 在 `cacheDir/share_bundles/` 打一份 zip，再把 zip 的 `content://` 递出去。
  /// **不产生第二份导出**：包里字节与原目录逐字节一致，只是换了个容器。
  Future<FileOpenResult> shareDirectory(String path, {String? title}) async {
    if (path.isEmpty) {
      return const FileOpenResult(ok: false, code: FileOpenCode.argMissing);
    }
    return _invoke('shareDirectory', <String, Object?>{
      'path': path,
      'title': title,
    });
  }

  /// 分享**单个文件**（W2 任务板分享清单）。
  ///
  /// 与 [shareDirectory] 的区别：不打 zip，直接把那个文件交给 `ACTION_SEND`。
  /// 清单导出的是 `.md` 文本，打成 zip 会让接收方多一步解压。
  ///
  /// [mime] 必须给对：猜错会让 chooser 退化成「分享文本」而不是「分享文件」
  /// （R2c 观察到的正是这个现象）。给不出时原生侧用通配兜底。
  Future<FileOpenResult> shareFile(
    String path, {
    String? title,
    String? mime,
  }) async {
    if (path.isEmpty) {
      return const FileOpenResult(ok: false, code: FileOpenCode.argMissing);
    }
    return _invoke('shareFile', <String, Object?>{
      'path': path,
      'title': title,
      'mime': mime,
    });
  }

  Future<FileOpenResult> _invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    try {
      final Map<String, Object?>? raw = await _channel
          .invokeMapMethod<String, Object?>(method, args);
      if (raw == null) {
        return const FileOpenResult(ok: false, code: FileOpenCode.unexpected);
      }
      return FileOpenResult(
        ok: raw['ok'] == true,
        code: (raw['code'] as String?) ?? FileOpenCode.unexpected,
        mime: raw['mime'] as String?,
      );
    } on MissingPluginException {
      return const FileOpenResult(ok: false, code: FileOpenCode.noContext);
    } on PlatformException catch (error) {
      return FileOpenResult(
        ok: false,
        code: error.code.isEmpty ? FileOpenCode.unexpected : error.code,
      );
    } catch (_) {
      return const FileOpenResult(ok: false, code: FileOpenCode.unexpected);
    }
  }
}

/// 选一个**导入包（zip）**的稳定结果码（与 Kotlin 侧逐字一致）。
abstract final class BundlePickCode {
  static const String ok = 'ok';
  static const String cancelled = 'cancelled';
  static const String noActivity = 'no_activity';
  static const String busy = 'busy';
  static const String copyFailed = 'copy_failed';
  static const String tooLarge = 'too_large';
  static const String empty = 'empty';
  static const String unavailable = 'unavailable';
}

/// 一次「选导入包」的结果。
///
/// **回传的是落盘路径而不是字节**：bundle 是几十个文件的目录，打成 zip 后也可能
/// 几十 MB；把字节塞进 MethodChannel 会让主 isolate 卡一下，且 Dart 侧本来就要
/// 解压到 `inbox/` 才能 import。原生侧直接把选中的 zip 复制进 `inbox/`，
/// Dart 只拿路径。
class PickedBundleArchive {
  const PickedBundleArchive({
    required this.ok,
    required this.code,
    this.name = '',
    this.path = '',
  });

  final bool ok;
  final String code;
  final String name;

  /// 原生侧复制到 `files/inbox/` 后的绝对路径（`ok=true` 时非空）。
  final String path;

  bool get isCancelled => code == BundlePickCode.cancelled;

  /// 面向用户的一句话（**不含路径**，`AGENTS` §9）。
  String get message => switch (code) {
    BundlePickCode.ok => '',
    BundlePickCode.cancelled => '',
    BundlePickCode.tooLarge => '这个包太大，先分拆再导入',
    BundlePickCode.empty => '这个文件是空的',
    BundlePickCode.copyFailed => '读不到这个包，换一个试试',
    BundlePickCode.busy => '上一次选择还没结束',
    BundlePickCode.noActivity => '当前没有可用的文件选择器',
    _ => '这会儿没能选包',
  };
}

/// 导入包的**系统文件选择器**（`ACTION_OPEN_DOCUMENT`，复用
/// `dshpartner/documentPicker` 通道的 `pickBundleZip` 方法）。
///
/// ## 为什么复用 `dshpartner/documentPicker`
///
/// 那条通道已经在 `MainActivity` 里接线、已经处理了 `ActivityResult` 回调与
/// 「用户取消不是错误」的语义。另起一条通道等于把同一套 ActivityResult 逻辑
/// 抄第二份——两份实现必然漂移（AGENTS §7「唯一实现」）。
class BundleArchivePicker {
  const BundleArchivePicker({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  /// 与 `DocumentPickerPlugin.CHANNEL` 一致（同一通道，新增一个方法名）。
  static const String channelName = 'dshpartner/documentPicker';

  static const String method = 'pickBundleZip';

  final MethodChannel _channel;

  Future<PickedBundleArchive> pickZip() async {
    try {
      final Map<Object?, Object?>? raw = await _channel
          .invokeMethod<Map<Object?, Object?>>(method);
      if (raw == null) {
        return const PickedBundleArchive(
          ok: false,
          code: BundlePickCode.unavailable,
        );
      }
      final bool ok = raw['ok'] == true;
      final String code =
          (raw['code'] as String?) ?? (ok ? 'ok' : BundlePickCode.unavailable);
      if (!ok) return PickedBundleArchive(ok: false, code: code);
      return PickedBundleArchive(
        ok: true,
        code: BundlePickCode.ok,
        name: (raw['name'] as String?) ?? 'bundle.zip',
        path: (raw['path'] as String?) ?? '',
      );
    } on MissingPluginException {
      return const PickedBundleArchive(
        ok: false,
        code: BundlePickCode.unavailable,
      );
    } on PlatformException {
      return const PickedBundleArchive(
        ok: false,
        code: BundlePickCode.unavailable,
      );
    } catch (_) {
      return const PickedBundleArchive(
        ok: false,
        code: BundlePickCode.unavailable,
      );
    }
  }
}
