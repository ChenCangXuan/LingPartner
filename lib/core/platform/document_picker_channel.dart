/// 选文件进资料库（契约 `12` §12.6.3；原生通道 `dshpartner/documentPicker`）。
///
/// ## 这条通道解决什么
///
/// 资料库的「添加资料」在它之前只是一句 SnackBar 提示——菜单项在、点了没动作。
/// Dart 起不了系统文件选择器（`ACTION_OPEN_DOCUMENT` 必须由 Activity 发起），
/// 所以落了一条原生通道；本文件是那条通道的 Dart 侧唯一入口。
///
/// ## 为什么回传的是字节而不是 URI
///
/// 热层（`FileStorageService`）要「字节 → sha256 → 存私有目录」。让 Dart 再经
/// `content://` 反读一次要多一跳、还要额外声明读权限；而资料库的典型文件是
/// 几百 KB 到几 MB，直接回传最可靠。上限 32 MB（原生侧判定，超限明确报
/// `too_large`，不静默截断）。
library;

import 'dart:convert';

import 'package:flutter/services.dart';

/// 一次选择的结果。
///
/// **取消不是错误**：`ok=false, code=cancelled` 时调用方什么都不做。
class PickedDocument {
  const PickedDocument({
    required this.ok,
    required this.code,
    this.name = '',
    this.mime = '',
    this.uri = '',
    this.bytes,
    this.path = '',
    this.temporary = false,
  });

  final bool ok;

  /// 稳定码：`ok` / `cancelled` / `no_activity` / `busy` / `read_failed`
  /// / `too_large` / `empty` / `unavailable`。
  final String code;

  final String name;
  final String mime;

  /// 原始 `content://` URI（留作追溯；热层存的是私有副本）。
  final String uri;

  /// 原生选择器返回的可读路径。只在明确请求路径时使用。
  final String path;
  final bool temporary;

  /// 普通资料入库返回字节，大文件补选优先返回路径。
  final Uint8List? bytes;

  /// 是否属于图片资产。
  bool get isImage {
    final String lowerMime = mime.trim().toLowerCase();
    if (lowerMime.startsWith('image/')) return true;
    final int dot = name.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= name.length) return false;
    final String ext = name.substring(dot + 1).toLowerCase();
    return const <String>{
      'png',
      'jpg',
      'jpeg',
      'webp',
      'gif',
      'bmp',
      'heic',
    }.contains(ext);
  }

  /// 用户取消（**不是失败**，调用方不该提示错误）。
  bool get isCancelled => code == 'cancelled';

  /// 面向用户的失败说明（不含路径/异常文本，`AGENTS` §9）。
  String get message => switch (code) {
    'ok' => '',
    'cancelled' => '',
    'too_large' => '这个文件超过 32 MB，暂时存不进资料库',
    'empty' => '这个文件是空的',
    'read_failed' => '读不到这个文件，换一个试试',
    'busy' => '上一次选择还没结束',
    'no_activity' => '当前没有可用的文件选择器',
    _ => '这会儿没能选文件',
  };
}

class DocumentPickerChannel {
  const DocumentPickerChannel({MethodChannel? channel})
    : _channel = channel ?? defaultChannel;

  static const MethodChannel defaultChannel = MethodChannel(
    'dshpartner/documentPicker',
  );

  final MethodChannel _channel;

  /// 打开系统文件选择器并读回字节。
  Future<PickedDocument> pickFile() => _pickWithMethod('pickFile');

  /// 打开系统图片选择器（MIME 限定 `image/*`）并读回字节。
  Future<PickedDocument> pickImage() => _pickWithMethod('pickImage');

  /// 导出补选沿用原生零拷贝模式。只有内容提供者无法直读时，原生侧才做
  /// 限量流式临时复制。兼容只回传字节的旧选择器。
  Future<PickedDocument> pickFilePath() =>
      _pickWithMethod('pickFile', preferPath: true);

  Future<PickedDocument> _pickWithMethod(
    String method, {
    bool preferPath = false,
  }) async {
    try {
      final Map<Object?, Object?>? raw = await _channel
          .invokeMethod<Map<Object?, Object?>>(
            method,
            preferPath
                ? const {'preferPath': true, 'includeBytes': false}
                : null,
          );
      if (raw == null) {
        return const PickedDocument(ok: false, code: 'unavailable');
      }
      final bool ok = raw['ok'] == true;
      final String code =
          (raw['code'] as String?) ?? (ok ? 'ok' : 'unavailable');
      if (!ok) return PickedDocument(ok: false, code: code);
      final path = raw['path'];
      if (preferPath && path is String && path.isNotEmpty) {
        return PickedDocument(
          ok: true,
          code: 'ok',
          path: path,
          temporary: raw['zeroCopy'] == false,
          name: (raw['name'] as String?) ?? 'file',
          mime: (raw['mime'] as String?) ?? '',
        );
      }
      final String base64Data = (raw['dataBase64'] as String?) ?? '';
      if (base64Data.isEmpty) {
        return const PickedDocument(ok: false, code: 'empty');
      }
      return PickedDocument(
        ok: true,
        code: 'ok',
        name: (raw['name'] as String?) ?? 'file',
        mime: (raw['mime'] as String?) ?? '',
        uri: (raw['uri'] as String?) ?? '',
        bytes: base64Decode(base64Data),
      );
    } on PlatformException {
      return const PickedDocument(ok: false, code: 'unavailable');
    } on MissingPluginException {
      // 通道没注册：接线错误，不是用户问题。给明确码而不是假装成功。
      return const PickedDocument(ok: false, code: 'unavailable');
    }
  }
}
