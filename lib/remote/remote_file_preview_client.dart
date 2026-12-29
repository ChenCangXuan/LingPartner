/// 远控文件预览统一数据客户端（Wave W2，总方案 §2.1）。
///
/// 优先经 `partnerCapabilities.fileStreamChunk` 走 `partner.file.streamChunk`
/// 纯二进制分块流（`DSHBIN`，免去 33% Base64 膨胀）；旧版宿主缺失能力时无缝回退
/// `workspaceFiles/readBytes` 分窗读取；同步提供 `stat`、`partner.archive.readEntry`
/// 与 `officeToPdf/render`（含宿主缓存 PDF 分块回拉与转换器不可用降级）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteTunnelCarrier;

import 'partner_capabilities.dart';
import 'remote_session_port.dart';

/// 远控文件预览异常（稳定错误码，供预览层区分降级策略）。
class RemoteFilePreviewException implements Exception {
  const RemoteFilePreviewException(
    this.code,
    this.message, {
    this.fallbackExternal = false,
  });

  final String code;
  final String message;

  /// 为 true 表示应用内预览不可用，但支持下载后交外部应用打开。
  final bool fallbackExternal;

  @override
  String toString() => 'RemoteFilePreviewException($code): $message';
}

/// 远控文件元数据快照。
class RemoteFileStat {
  const RemoteFileStat({
    required this.absolutePath,
    required this.version,
    this.bytes,
    this.mtimeMs,
  });

  final String absolutePath;
  final String version;
  final int? bytes;
  final int? mtimeMs;
}

/// 宿主 Office -> PDF 转换结果。
class RemoteOfficePdfResult {
  const RemoteOfficePdfResult({
    required this.sourcePath,
    this.pdfPath,
    this.totalBytes,
    this.mtimeMs,
    this.cacheHit = false,
    this.inlineBytes,
    this.missingFonts = const <String>[],
  });

  final String sourcePath;
  final String? pdfPath;
  final int? totalBytes;
  final int? mtimeMs;
  final bool cacheHit;
  final Uint8List? inlineBytes;
  final List<String> missingFonts;
}

typedef PreviewStatDelegate =
    Future<RemoteFileStat> Function(String sessionId, String path);
typedef PreviewRangeDelegate =
    Future<Uint8List> Function(
      String sessionId,
      String path, {
      required int offset,
      required int length,
    });
typedef PreviewArchiveEntryDelegate =
    Future<Uint8List> Function(
      String sessionId, {
      required String archivePath,
      required String entryPath,
      required int maxBytes,
    });
typedef PreviewOfficeRenderDelegate =
    Future<RemoteOfficePdfResult> Function(String sessionId, String path);
typedef PreviewWatchDelegate =
    Stream<DshWorkspaceWatchFrame> Function(String sessionId, String path);

/// 全格式应用内文件直览的数据通道客户端。
class RemoteFilePreviewClient {
  RemoteFilePreviewClient({
    this._clientProvider,
    PartnerCapabilities Function()? capabilitiesProvider,
    this.hostId = '',
    this._statDelegate,
    this._rangeDelegate,
    this._archiveEntryDelegate,
    this._officeRenderDelegate,
    this._watchDelegate,
  }) : _capabilitiesProvider =
           capabilitiesProvider ?? (() => PartnerCapabilities.legacy);

  /// 从共享 [RemoteSessionPort] 构造（生产主路径）。
  factory RemoteFilePreviewClient.fromPort(RemoteSessionPort port) {
    return RemoteFilePreviewClient(
      clientProvider: () => port.client,
      capabilitiesProvider: () => port.partnerCapabilities,
      hostId: port.activeHostId ?? '',
    );
  }

  /// 从单个 [DshClient] 与能力快照构造。
  factory RemoteFilePreviewClient.fromClient(
    DshClient client, {
    PartnerCapabilities capabilities = PartnerCapabilities.legacy,
    String hostId = '',
  }) {
    return RemoteFilePreviewClient(
      clientProvider: () => client,
      capabilitiesProvider: () => capabilities,
      hostId: hostId,
    );
  }

  static const String kFileStreamChunkMethod = 'partner.file.streamChunk';
  static const String kArchiveReadEntryMethod = 'partner.archive.readEntry';
  static const String kColdPurgedCode = 'ATTACHMENT_COLD_PURGED';
  static const String kColdPurgedMessage = '这份附件已超过保留期并清理，无法再打开';
  static const int kBinaryChunkBytes = 256 * 1024;
  static const int kLegacyWindowBytes = 1024 * 1024;
  static const int kDefaultArchiveEntryMaxBytes = 16 * 1024 * 1024;

  final DshClient? Function()? _clientProvider;
  final PartnerCapabilities Function() _capabilitiesProvider;
  final String hostId;
  final PreviewStatDelegate? _statDelegate;
  final PreviewRangeDelegate? _rangeDelegate;
  final PreviewArchiveEntryDelegate? _archiveEntryDelegate;
  final PreviewOfficeRenderDelegate? _officeRenderDelegate;
  final PreviewWatchDelegate? _watchDelegate;

  /// 订阅远端工作区文件保存/变更事件（`workspaceFiles/changes`），供 HTML/SVG 等直览自动刷新。
  Stream<DshWorkspaceWatchFrame> watchFileChanges(
    String sessionId,
    String path,
  ) {
    if (_watchDelegate != null) {
      return _watchDelegate(sessionId, path);
    }
    final DshClient? live = _clientProvider?.call();
    if (live == null) {
      return const Stream<DshWorkspaceWatchFrame>.empty();
    }
    return live.watchWorkspace(sessionId, path);
  }

  PartnerCapabilities get capabilities => _capabilitiesProvider();

  bool get supportsBinaryStreamChunk =>
      _rangeDelegate != null ||
      (capabilities.fileStreamChunk && _remoteCarrier != null);

  bool get supportsArchiveReadEntry =>
      _archiveEntryDelegate != null ||
      (capabilities.archiveReadEntry && _remoteCarrier != null);

  DshClient _requireClient() {
    final DshClient? client = _clientProvider?.call();
    if (client == null) {
      throw const RemoteFilePreviewException(
        'HOST_DISCONNECTED',
        '电脑当前未连接，暂时无法读取文件。',
      );
    }
    return client;
  }

  RemoteTunnelCarrier? get _remoteCarrier {
    final DshClient? client = _clientProvider?.call();
    final Object? carrier = client?.carrier;
    return carrier is RemoteTunnelCarrier ? carrier : null;
  }

  /// 读取远控文件元数据（大小、绝对路径、版本戳）。
  Future<RemoteFileStat> stat(String sessionId, String path) async {
    final PreviewStatDelegate? custom = _statDelegate;
    if (custom != null) return custom(sessionId, path);
    final DshClient client = _requireClient();
    try {
      final DshFileStat info = await client.statFile(sessionId, path);
      return RemoteFileStat(
        absolutePath: info.absolutePath.isEmpty ? path : info.absolutePath,
        version: info.version,
        bytes: info.bytes,
      );
    } on DshRemoteException catch (error) {
      if (error.code == kColdPurgedCode) {
        throw const RemoteFilePreviewException(
          kColdPurgedCode,
          kColdPurgedMessage,
        );
      }
      // 跨工作区白名单文件在老版 workspaceFiles/stat 被拒但 HostKit 3.0 streamChunk 放行时，
      // 走 1 字节探测读取 totalBytes 与 mtimeMs。
      if (capabilities.fileStreamChunk && _remoteCarrier != null) {
        final ({Uint8List bytes, int? totalBytes, int? mtimeMs, bool eof})
        probe = await _callBinaryStreamChunk(
          sessionId,
          path,
          offset: 0,
          length: 1,
        );
        return RemoteFileStat(
          absolutePath: path,
          version: '${probe.mtimeMs ?? 0}:${probe.totalBytes ?? 0}',
          bytes: probe.totalBytes,
          mtimeMs: probe.mtimeMs,
        );
      }
      throw RemoteFilePreviewException(error.code, error.message);
    }
  }

  /// 读取文件指定字节窗口 `[offset, offset + length)`。
  ///
  /// 优先经 `partner.file.streamChunk` 走纯二进制 DSHBIN 帧；缺失能力自动回退
  /// `workspaceFiles/readBytes`。
  Future<Uint8List> readRange(
    String sessionId,
    String path, {
    required int offset,
    required int length,
  }) async {
    if (length <= 0) return Uint8List(0);
    final PreviewRangeDelegate? custom = _rangeDelegate;
    if (custom != null) {
      return custom(sessionId, path, offset: offset, length: length);
    }
    if (capabilities.fileStreamChunk && _remoteCarrier != null) {
      final BytesBuilder out = BytesBuilder(copy: false);
      int cursor = offset;
      final int stop = offset + length;
      while (cursor < stop) {
        final int step = (stop - cursor) > kBinaryChunkBytes
            ? kBinaryChunkBytes
            : (stop - cursor);
        final ({Uint8List bytes, int? totalBytes, int? mtimeMs, bool eof})
        chunk = await _callBinaryStreamChunk(
          sessionId,
          path,
          offset: cursor,
          length: step,
        );
        if (chunk.bytes.isNotEmpty) {
          out.add(chunk.bytes);
          cursor += chunk.bytes.length;
        }
        if (chunk.eof || chunk.bytes.isEmpty) break;
      }
      return out.takeBytes();
    }
    return _readLegacyRange(sessionId, path, offset: offset, length: length);
  }

  /// 完整流式拉取文件字节到内存（带上限保护与进度回调）。
  Future<Uint8List> readWholeBytes(
    String sessionId,
    String path, {
    int? maxBytes,
    void Function(int received, int? total)? onProgress,
  }) async {
    final RemoteFileStat info = await stat(sessionId, path);
    final int? total = info.bytes;
    if (maxBytes != null && total != null && total > maxBytes) {
      throw RemoteFilePreviewException(
        'workspace-file/too-large',
        '文件超过应用内预览大小上限。',
        fallbackExternal: true,
      );
    }
    final BytesBuilder out = BytesBuilder(copy: false);
    final int step = supportsBinaryStreamChunk
        ? kBinaryChunkBytes
        : kLegacyWindowBytes;
    int offset = 0;
    onProgress?.call(0, total);
    while (true) {
      final int remaining = total != null ? (total - offset) : step;
      if (total != null && remaining <= 0) break;
      final int reqLen = remaining < step ? remaining : step;
      final Uint8List chunk = await readRange(
        sessionId,
        path,
        offset: offset,
        length: reqLen,
      );
      if (chunk.isEmpty) break;
      offset += chunk.length;
      if (maxBytes != null && offset > maxBytes) {
        throw const RemoteFilePreviewException(
          'workspace-file/too-large',
          '文件超过应用内预览大小上限。',
          fallbackExternal: true,
        );
      }
      out.add(chunk);
      onProgress?.call(offset, total);
      if (total != null && offset >= total) break;
      if (chunk.length < reqLen) break;
    }
    return out.takeBytes();
  }

  /// 将远控文件物化到本机版本化缓存文件（同名版本命中直接复读，零重复传输）。
  Future<File> materializeToFile(
    String sessionId,
    String path, {
    required Directory cacheDir,
    int? maxBytes,
    void Function(int received, int? total)? onProgress,
  }) async {
    await cacheDir.create(recursive: true);
    final RemoteFileStat info = await stat(sessionId, path);
    final int? total = info.bytes;
    if (maxBytes != null && total != null && total > maxBytes) {
      throw const RemoteFilePreviewException(
        'workspace-file/too-large',
        '文件超过应用内预览大小上限。',
        fallbackExternal: true,
      );
    }
    final String ext = _extensionOf(path);
    final String cacheKey = sha256
        .convert(
          utf8.encode(
            '$hostId|$sessionId|${info.absolutePath}|${info.version}|${info.bytes ?? -1}',
          ),
        )
        .toString()
        .substring(0, 32);
    final File target = File('${cacheDir.path}/$cacheKey$ext');
    if (await target.exists() &&
        (total == null || await target.length() == total)) {
      onProgress?.call(total ?? await target.length(), total);
      return target;
    }
    final File staging = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    final IOSink sink = staging.openWrite();
    final int step = supportsBinaryStreamChunk
        ? kBinaryChunkBytes
        : kLegacyWindowBytes;
    int offset = 0;
    bool completed = false;
    try {
      onProgress?.call(0, total);
      while (true) {
        final int remaining = total != null ? (total - offset) : step;
        if (total != null && remaining <= 0) break;
        final int reqLen = remaining < step ? remaining : step;
        final Uint8List chunk = await readRange(
          sessionId,
          path,
          offset: offset,
          length: reqLen,
        );
        if (chunk.isEmpty) break;
        offset += chunk.length;
        if (maxBytes != null && offset > maxBytes) {
          throw const RemoteFilePreviewException(
            'workspace-file/too-large',
            '文件超过应用内预览大小上限。',
            fallbackExternal: true,
          );
        }
        sink.add(chunk);
        onProgress?.call(offset, total);
        if (total != null && offset >= total) break;
        if (chunk.length < reqLen) break;
      }
      await sink.flush();
      await sink.close();
      if (await target.exists()) await target.delete();
      await staging.rename(target.path);
      completed = true;
      return target;
    } finally {
      if (!completed) {
        try {
          await sink.close();
        } on Object {
          // 清理阶段忽略关闭异常。
        }
        if (await staging.exists()) {
          await staging.delete();
        }
      }
    }
  }

  /// 通过 `partner.archive.readEntry` 按需单抽 ZIP 压缩包内单个子文件。
  Future<Uint8List> readArchiveEntry(
    String sessionId, {
    required String archivePath,
    required String entryPath,
    int maxBytes = kDefaultArchiveEntryMaxBytes,
    void Function(int received, int? total)? onProgress,
  }) async {
    final PreviewArchiveEntryDelegate? custom = _archiveEntryDelegate;
    if (custom != null) {
      final Uint8List data = await custom(
        sessionId,
        archivePath: archivePath,
        entryPath: entryPath,
        maxBytes: maxBytes,
      );
      onProgress?.call(data.length, data.length);
      return data;
    }
    final RemoteTunnelCarrier? carrier = _remoteCarrier;
    if (!capabilities.archiveReadEntry || carrier == null) {
      throw const RemoteFilePreviewException(
        'ARCHIVE_READ_ENTRY_UNSUPPORTED',
        '当前电脑端版本不支持压缩包内单文件直览。',
        fallbackExternal: true,
      );
    }
    final BytesBuilder out = BytesBuilder(copy: false);
    int offset = 0;
    int? total;
    onProgress?.call(0, null);
    while (true) {
      final Object? raw;
      try {
        raw = await carrier.callPartnerRpc(
          kArchiveReadEntryMethod,
          <String, Object?>{
            'sessionId': sessionId,
            'archivePath': archivePath,
            'entryPath': entryPath,
            'offset': offset,
            'length': kBinaryChunkBytes,
            'maxBytes': maxBytes,
            'encoding': 'binary',
          },
        );
      } on DshRemoteException catch (error) {
        throw _translateRemoteException(error);
      }
      final Map<String, Object?> map = _asMap(raw);
      final Uint8List chunk = _decodeBinaryData(map['data']);
      total ??= (map['totalBytes'] as num?)?.toInt();
      if (chunk.isNotEmpty) {
        offset += chunk.length;
        if (offset > maxBytes) {
          throw const RemoteFilePreviewException(
            'WORKSPACE_TOO_LARGE',
            '压缩包内目标文件过大，超过应用内直览上限。',
            fallbackExternal: true,
          );
        }
        out.add(chunk);
      }
      onProgress?.call(offset, total);
      if (map['eof'] == true || chunk.isEmpty) break;
    }
    return out.takeBytes();
  }

  /// 调用宿主 `officeToPdf/render` 将 Office 文档转为 PDF 并落本机版本化缓存。
  Future<({File pdfFile, List<String> missingFonts})> renderOfficeToPdfFile(
    String sessionId,
    String path, {
    required Directory cacheDir,
    int maxBytes = 64 * 1024 * 1024,
    void Function(int received, int? total)? onProgress,
  }) async {
    await cacheDir.create(recursive: true);
    final RemoteOfficePdfResult result = await _renderOfficePdf(
      sessionId,
      path,
    );
    final Uint8List? inline = result.inlineBytes;
    if (inline != null && inline.isNotEmpty) {
      final String key = sha256
          .convert(
            utf8.encode('$hostId|$sessionId|$path|${result.mtimeMs ?? 0}'),
          )
          .toString()
          .substring(0, 32);
      final File target = File('${cacheDir.path}/office_$key.pdf');
      await target.writeAsBytes(inline, flush: true);
      onProgress?.call(inline.length, inline.length);
      return (pdfFile: target, missingFonts: result.missingFonts);
    }
    final String? pdfPath = result.pdfPath;
    if (pdfPath != null && pdfPath.isNotEmpty) {
      final File pdfFile = await materializeToFile(
        sessionId,
        pdfPath,
        cacheDir: cacheDir,
        maxBytes: maxBytes,
        onProgress: onProgress,
      );
      return (pdfFile: pdfFile, missingFonts: result.missingFonts);
    }
    throw const RemoteFilePreviewException(
      'OFFICE_CONVERT_FAILED',
      '电脑端未能返回可用的转换结果。',
      fallbackExternal: true,
    );
  }

  Future<RemoteOfficePdfResult> _renderOfficePdf(
    String sessionId,
    String path,
  ) async {
    final PreviewOfficeRenderDelegate? custom = _officeRenderDelegate;
    if (custom != null) return custom(sessionId, path);
    final DshClient client = _requireClient();
    if (!client.supportsEndpoint('officeToPdf/render')) {
      throw const RemoteFilePreviewException(
        'OFFICE_CONVERTER_UNAVAILABLE',
        '当前电脑端不支持文档转 PDF，可下载后用其他应用打开。',
        fallbackExternal: true,
      );
    }
    try {
      final Object? raw = await client.rpc.call(
        'officeToPdf/render',
        <String, Object?>{
          'workspaceFileScopeId': sessionId,
          'sessionId': sessionId,
          'path': path,
          'priority': 'foreground',
        },
        const Duration(minutes: 3),
      );
      final Map<String, Object?> map = _asMap(raw);
      final Object? rawData = map['data'];
      final Uint8List? inline = rawData == null
          ? null
          : _decodeBinaryData(rawData);
      final List<String> missingFonts = <String>[
        if (map['missingFonts'] is List)
          for (final Object? f in map['missingFonts']! as List<Object?>)
            if (f is String && f.isNotEmpty) f,
      ];
      return RemoteOfficePdfResult(
        sourcePath: (map['sourcePath'] as String?) ?? path,
        pdfPath: map['pdfPath'] as String?,
        totalBytes: (map['totalBytes'] as num?)?.toInt(),
        mtimeMs: (map['mtimeMs'] as num?)?.toInt(),
        cacheHit: map['cacheHit'] == true,
        inlineBytes: (inline == null || inline.isEmpty) ? null : inline,
        missingFonts: missingFonts,
      );
    } on DshRemoteException catch (error) {
      if (error.code == kColdPurgedCode) {
        throw const RemoteFilePreviewException(
          kColdPurgedCode,
          kColdPurgedMessage,
        );
      }
      final bool fallback =
          error.code == 'OFFICE_CONVERTER_UNAVAILABLE' ||
          error.code == 'OFFICE_CONVERT_FAILED' ||
          error.code == 'METHOD_NOT_ALLOWED' ||
          error.code == 'workspace-file/unsupported';
      throw RemoteFilePreviewException(
        error.code,
        error.message,
        fallbackExternal: fallback,
      );
    }
  }

  Future<({Uint8List bytes, int? totalBytes, int? mtimeMs, bool eof})>
  _callBinaryStreamChunk(
    String sessionId,
    String path, {
    required int offset,
    required int length,
  }) async {
    final RemoteTunnelCarrier carrier = _remoteCarrier!;
    final Object? raw;
    try {
      raw = await carrier.callPartnerRpc(
        kFileStreamChunkMethod,
        <String, Object?>{
          'sessionId': sessionId,
          'path': path,
          'offset': offset,
          'length': length,
          'encoding': 'binary',
        },
      );
    } on DshRemoteException catch (error) {
      throw _translateRemoteException(error);
    }
    final Map<String, Object?> map = _asMap(raw);
    return (
      bytes: _decodeBinaryData(map['data']),
      totalBytes: (map['totalBytes'] as num?)?.toInt(),
      mtimeMs: (map['mtimeMs'] as num?)?.toInt(),
      eof: map['eof'] == true,
    );
  }

  Future<Uint8List> _readLegacyRange(
    String sessionId,
    String path, {
    required int offset,
    required int length,
  }) async {
    final DshClient client = _requireClient();
    final BytesBuilder out = BytesBuilder(copy: false);
    int cursor = offset;
    final int stop = offset + length;
    while (cursor < stop) {
      final int step = (stop - cursor) > kLegacyWindowBytes
          ? kLegacyWindowBytes
          : (stop - cursor);
      final Object? raw;
      try {
        raw = await client.rpc.call(
          'workspaceFiles/readBytes',
          <String, Object?>{
            'workspaceFileScopeId': sessionId,
            'path': path,
            'options': <String, Object?>{
              'range': <String, Object?>{'offset': cursor, 'length': step},
            },
          },
        );
      } on DshRemoteException catch (error) {
        throw _translateRemoteException(error);
      }
      final Map<String, Object?> map = _asMap(raw);
      final Uint8List chunk = _decodeBinaryData(map['data']);
      if (chunk.isNotEmpty) {
        out.add(chunk);
        cursor += chunk.length;
      }
      if (map['eof'] == true || chunk.isEmpty) break;
    }
    return out.takeBytes();
  }

  static RemoteFilePreviewException _translateRemoteException(
    DshRemoteException error,
  ) {
    if (error.code == kColdPurgedCode) {
      return const RemoteFilePreviewException(
        kColdPurgedCode,
        kColdPurgedMessage,
      );
    }
    return RemoteFilePreviewException(error.code, error.message);
  }

  static Map<String, Object?> _asMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> e in value.entries)
          if (e.key is String) e.key! as String: e.value,
      };
    }
    return const <String, Object?>{};
  }

  static Uint8List _decodeBinaryData(Object? data) {
    if (data is Uint8List) return data;
    if (data is String && data.isNotEmpty) return base64Decode(data);
    if (data is List) {
      return Uint8List.fromList(<int>[
        for (final Object? item in data)
          if (item is num) item.toInt() & 0xff,
      ]);
    }
    return Uint8List(0);
  }

  static String _extensionOf(String path) {
    final String clean = path.replaceAll('\\', '/');
    final int slash = clean.lastIndexOf('/');
    final String name = slash >= 0 ? clean.substring(slash + 1) : clean;
    final int dot = name.lastIndexOf('.');
    if (dot <= 0 || dot >= name.length - 1) return '';
    final String ext = name.substring(dot);
    return ext.length <= 12 ? ext : '';
  }
}
