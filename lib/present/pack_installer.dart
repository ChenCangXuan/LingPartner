/// 角色包支持本地导入，有目录地址时也可按需下载。
/// 首次启动先显示占位包，安装完成后由 PresenceCoordinator.reloadPack 切换。
/// 版本和内容相同时复用本机文件。下载、解压与内容校验完成后才替换正式目录。
library;

import 'dart:async';
import '../core/config/app_edition.dart';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import 'pack_loader.dart';
import 'pack_paths.dart';

/// 一次「确保包就位」的结论（闭集，不设 other）。
enum PackInstallOutcome {
  /// 本地已是最新，没发下载请求。
  upToDate,

  /// 本次真的换了一次目录。
  installed,

  /// 远端描述文件拉不到 / 下载中断（下次启动重试）。
  networkError,

  /// 下到了字节但校验不符（zip 的 sha256 或解包后的 contentHash）。
  integrityError,

  /// 已有一轮在跑，或测试/诊断用的显式关闭。
  disabled,
}

/// 结果（[outcome] 之外带诊断用的细节，不给 UI 直接显示）。
@immutable
class PackInstallResult {
  const PackInstallResult({
    required this.outcome,
    this.packId,
    this.packRoot,
    this.packVersion,
    this.bytes = 0,
    this.detail,
  });

  final PackInstallOutcome outcome;

  /// 安装或导入的角色 packId（如 `gemini`、`dsh`、`dafeiyu-core`）。
  final String? packId;

  /// 包落地后的根（带结尾 /）。null = 没装成。
  final String? packRoot;
  final String? packVersion;

  /// 本次下载的字节数（复用/跳过时为 0）。
  final int bytes;

  /// 诊断细节（错误原因原文，只进日志）。
  final String? detail;

  bool get ok =>
      outcome == PackInstallOutcome.upToDate ||
      outcome == PackInstallOutcome.installed;
}

/// 远端在线目录中的角色包条目（`pets/catalog.json` 单项）。
@immutable
class PackCatalogEntry {
  const PackCatalogEntry({
    required this.packId,
    required this.displayName,
    required this.description,
    required this.packVersion,
    required this.contractVersion,
    required this.actionCount,
    required this.contentHash,
    required this.zipUrl,
    required this.zipBytes,
    required this.zipSha256,
    this.previewUrl,
    this.attribution = const <String, String>{},
  });

  final String packId;
  final String displayName;
  final String description;
  final String packVersion;
  final int contractVersion;
  final int actionCount;
  final String contentHash;
  final String zipUrl;
  final int zipBytes;
  final String zipSha256;
  final String? previewUrl;

  /// 素材来源与许可（source / sourcePetId / license / modifications，
  /// 上游带 NOTICE 时另有 notice）。缺省为空，页面整段不渲染。
  final Map<String, String> attribution;

  PackDescriptor toDescriptor() => PackDescriptor(
    packId: packId,
    packVersion: packVersion,
    contentHash: contentHash,
    zipUrl: zipUrl,
    zipBytes: zipBytes,
    zipSha256: zipSha256,
  );

  static PackCatalogEntry? tryParseMap(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['packId'];
    final Object? ver = raw['packVersion'];
    final Object? hash = raw['contentHash'];
    final Object? url = raw['zipUrl'];
    final Object? sha = raw['zipSha256'];
    if (id is! String ||
        id.isEmpty ||
        ver is! String ||
        hash is! String ||
        url is! String ||
        sha is! String) {
      return null;
    }
    return PackCatalogEntry(
      packId: id,
      displayName: (raw['displayName'] as String?)?.trim().isNotEmpty == true
          ? (raw['displayName'] as String).trim()
          : id,
      description: (raw['description'] as String?) ?? '',
      packVersion: ver,
      contractVersion: raw['contractVersion'] is int
          ? raw['contractVersion'] as int
          : 1,
      actionCount: raw['actionCount'] is int ? raw['actionCount'] as int : 0,
      contentHash: hash,
      zipUrl: url,
      zipBytes: raw['zipBytes'] is int ? raw['zipBytes'] as int : 0,
      zipSha256: sha,
      previewUrl: raw['previewUrl'] as String?,
      attribution: parseAttribution(raw['attribution']),
    );
  }

  /// 只收非空字符串值的许可键；结构损坏时退化为空（页面整段不渲染）。
  static Map<String, String> parseAttribution(Object? raw) {
    if (raw is! Map) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    raw.forEach((Object? key, Object? value) {
      if (key is! String || value is! String) return;
      final String text = value.trim();
      if (text.isEmpty) return;
      out[key] = text;
    });
    return out.isEmpty
        ? const <String, String>{}
        : Map<String, String>.unmodifiable(out);
  }
}

/// 读已安装包 manifest 的 attribution（目录由 pack_paths 提供，模型不搬家）。
Future<Map<String, String>> readInstalledPackAttribution(String rootDir) async {
  final String normalized = rootDir.endsWith('/') || rootDir.endsWith('\\')
      ? rootDir
      : '$rootDir/';
  try {
    final Object? decoded = jsonDecode(
      await File('${normalized}manifest.json').readAsString(),
    );
    if (decoded is! Map) return const <String, String>{};
    return PackCatalogEntry.parseAttribution(decoded['attribution']);
  } catch (_) {
    return const <String, String>{};
  }
}

/// 远端 R2 宠物包目录清单（`pets/catalog.json`）。
@immutable
class PackCatalog {
  const PackCatalog({
    required this.schemaVersion,
    required this.defaultPackId,
    required this.packs,
    this.updatedAt,
  });

  final int schemaVersion;
  final String defaultPackId;
  final List<PackCatalogEntry> packs;
  final String? updatedAt;

  PackCatalogEntry? findPack(String packId) {
    for (final PackCatalogEntry e in packs) {
      if (e.packId == packId) return e;
    }
    return null;
  }

  static PackCatalog? tryParse(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final Object? rawPacks = decoded['packs'];
      if (rawPacks is! List) return null;
      final List<PackCatalogEntry> entries = <PackCatalogEntry>[
        for (final Object? item in rawPacks)
          if (PackCatalogEntry.tryParseMap(item) case final PackCatalogEntry e)
            if (e.packId != PartnerPersonaKeys.retiredPackId) e,
      ];
      final String fallbackDefault = entries.isEmpty ||
              entries.any((e) => e.packId == kPreferredExternalPackId)
          ? kPreferredExternalPackId
          : entries.first.packId;
      final Object? defId = decoded['defaultPackId'];
      return PackCatalog(
        schemaVersion: decoded['schemaVersion'] is int
            ? decoded['schemaVersion'] as int
            : 1,
        defaultPackId: defId is String && defId.trim().isNotEmpty &&
                defId.trim() != PartnerPersonaKeys.retiredPackId
            ? defId.trim()
            : fallbackDefault,
        packs: List<PackCatalogEntry>.unmodifiable(entries),
        updatedAt: decoded['updatedAt'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 远端包描述（pets/latest.json 的形状）。
@immutable
class PackDescriptor {
  const PackDescriptor({
    required this.packId,
    required this.packVersion,
    required this.contentHash,
    required this.zipUrl,
    required this.zipBytes,
    required this.zipSha256,
  });

  final String packId;
  final String packVersion;
  final String contentHash;
  final String zipUrl;
  final int zipBytes;
  final String zipSha256;

  /// 解析描述文件；形状不符返回 null（不抛）。
  static PackDescriptor? tryParse(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return null;
      final Object? id = decoded['packId'];
      final Object? version = decoded['packVersion'];
      final Object? hash = decoded['contentHash'];
      final Object? url = decoded['zipUrl'];
      final Object? sha = decoded['zipSha256'];
      if (id is! String ||
          version is! String ||
          hash is! String ||
          url is! String ||
          sha is! String) {
        return null;
      }
      final Object? bytes = decoded['zipBytes'];
      return PackDescriptor(
        packId: id,
        packVersion: version,
        contentHash: hash,
        zipUrl: url,
        zipBytes: bytes is int ? bytes : 0,
        zipSha256: sha,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 包下载与安装（幂等、可重入保护）。
class PackInstaller {
  PackInstaller({
    http.Client? client,
    Future<String> Function()? supportDir,
    this.catalogUrl = defaultCatalogUrl,
    String? descriptorUrl,
    String packId = kPartnerPackId,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _supportDir = supportDir ?? _defaultSupportDir,
       _descriptorUrl = descriptorUrl ?? defaultDescriptorUrl,
       _packId = packId;

  /// 远端在线目录清单地址（Cloudflare R2）。
  static const String defaultCatalogUrl = AppEdition.assets == '' ? '' : '${AppEdition.assets}/pets/catalog.json';
  static const String defaultDescriptorUrl = AppEdition.assets == '' ? '' : '${AppEdition.assets}/pets/latest.json';
  final String catalogUrl;
  bool get hasCatalog => catalogUrl.isNotEmpty;

  static const Duration ioTimeout = Duration(seconds: 20);

  final http.Client _client;
  final bool _ownsClient;
  final Future<String> Function() _supportDir;
  final String _descriptorUrl;
  final String _packId;

  bool _running = false;

  /// 是否正在跑（UI 可据此显示「正在准备伙伴素材」）。
  bool get running => _running;

  static Future<String> _defaultSupportDir() async =>
      (await getApplicationSupportDirectory()).path;

  /// 拉取 R2 在线多角色目录清单。失败或解析错返回 null。
  Future<PackCatalog?> fetchCatalog({
    String? catalogUrl,
  }) async {
    final url = catalogUrl ?? this.catalogUrl;
    if (url.isEmpty) return null;
    try {
      final http.Response resp = await _client
          .get(
            Uri.parse(url),
            headers: const <String, String>{
              'User-Agent': 'dshpartner-pack/1.0',
              'Cache-Control': 'no-store',
            },
          )
          .timeout(ioTimeout);
      if (resp.statusCode != 200) {
        AppLogger.instance.w('角色目录 HTTP ${resp.statusCode}', tag: LogTag.ui);
        return null;
      }
      return PackCatalog.tryParse(utf8.decode(resp.bodyBytes));
    } catch (error) {
      AppLogger.instance.w(
        '角色目录请求失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return null;
    }
  }

  /// 确保当前 [_packId] 就位（优先从目录清单解析，不存在时兼容回落 `latest.json`）。
  Future<PackInstallResult> ensureInstalled({
    void Function(double progress)? onProgress,
  }) async {
    if (_running) {
      return const PackInstallResult(
        outcome: PackInstallOutcome.disabled,
        detail: 'already-running',
      );
    }
    _running = true;
    try {
      PackDescriptor? remote;
      if (_descriptorUrl == defaultDescriptorUrl) {
        final PackCatalog? catalog = await fetchCatalog();
        final PackCatalogEntry? entry = catalog?.findPack(_packId);
        if (entry != null) {
          remote = entry.toDescriptor();
        }
      }
      if (remote == null && _descriptorUrl.isEmpty) {
        return const PackInstallResult(outcome: PackInstallOutcome.disabled, detail:'no-source');
      }
      remote ??= await _fetchDescriptor();
      return await _installFromRemote(remote: remote, onProgress: onProgress);
    } finally {
      _running = false;
    }
  }

  /// 按指定描述符下载安装角色包（供角色商城按选定角色触发）。
  Future<PackInstallResult> installDescriptor(
    PackDescriptor remote, {
    void Function(double progress)? onProgress,
  }) async {
    if (_running) {
      return const PackInstallResult(
        outcome: PackInstallOutcome.disabled,
        detail: 'already-running',
      );
    }
    _running = true;
    try {
      return await _installFromRemote(remote: remote, onProgress: onProgress);
    } finally {
      _running = false;
    }
  }

  /// 从用户本地选定的 `.zip` 文件流式解压、校验并安装角色包。
  Future<PackInstallResult> importLocalZip(String zipPath) async {
    if (_running) {
      return const PackInstallResult(
        outcome: PackInstallOutcome.disabled,
        detail: 'already-running',
      );
    }
    _running = true;
    try {
      final File zipFile = File(zipPath);
      if (!await zipFile.exists()) {
        return const PackInstallResult(
          outcome: PackInstallOutcome.integrityError,
          detail: 'local-zip-missing',
        );
      }
      final String support = await _supportDir();
      final String stamp = DateTime.now().millisecondsSinceEpoch.toString();
      final Directory staging = Directory(
        '$support/pets/.staging/import-$stamp',
      );
      await _deleteQuietly(staging);
      await staging.create(recursive: true);
      try {
        await _streamExtractZip(zipFile, staging);
      } catch (error) {
        await _deleteQuietly(staging);
        AppLogger.instance.w(
          '本地包解压失败 ${AppLogger.summarizeError(error)}',
          tag: LogTag.ui,
        );
        return const PackInstallResult(
          outcome: PackInstallOutcome.integrityError,
          detail: 'unzip-failed',
        );
      }
      final Directory? packDir = await _locatePackDir(staging, _packId);
      if (packDir == null) {
        await _deleteQuietly(staging);
        return const PackInstallResult(
          outcome: PackInstallOutcome.integrityError,
          detail: 'manifest-not-in-archive',
        );
      }
      final PackLoadResult loaded = await PackLoader.loadDirectory(
        packDir.path,
      );
      if (!loaded.ok || loaded.pack!.validation.blocksPackInstall) {
        await _deleteQuietly(staging);
        return const PackInstallResult(
          outcome: PackInstallOutcome.integrityError,
          detail: 'pack-validation-failed',
        );
      }
      final String resolvedId = loaded.pack!.manifest.packId.trim();
      if (resolvedId.isEmpty ||
          resolvedId.contains('/') ||
          resolvedId.contains('\\') ||
          resolvedId.startsWith('.')) {
        await _deleteQuietly(staging);
        return const PackInstallResult(
          outcome: PackInstallOutcome.integrityError,
          detail: 'invalid-pack-id',
        );
      }
      final String expectedHash = loaded.pack!.manifest.contentHash;
      if (expectedHash.isNotEmpty) {
        final String? actualHash = await _contentHashOfDir(packDir);
        if (actualHash != expectedHash) {
          await _deleteQuietly(staging);
          return const PackInstallResult(
            outcome: PackInstallOutcome.integrityError,
            detail: 'content-hash-mismatch',
          );
        }
      }
      final String root = externalPackRoot(support, resolvedId);
      final PackInstallResult swapped = await _swapStagingIntoTarget(
        support: support,
        packId: resolvedId,
        packVersion: loaded.pack!.manifest.packVersion,
        staging: staging,
        packDir: packDir,
        targetRoot: root,
        zipBytes: await zipFile.length(),
      );
      return swapped;
    } finally {
      _running = false;
    }
  }

  Future<PackInstallResult> _installFromRemote({
    required PackDescriptor? remote,
    void Function(double progress)? onProgress,
  }) async {
    final String support = await _supportDir();
    final String targetId = remote?.packId ?? _packId;
    final String root = externalPackRoot(support, targetId);
    final _LocalState local = _readLocal(root);

    if (remote == null) {
      if (local.present) {
        AppLogger.instance.w(
          '包描述拉取失败，沿用本地版本 version=${local.packVersion ?? '?'}',
          tag: LogTag.ui,
        );
        return PackInstallResult(
          outcome: PackInstallOutcome.networkError,
          packId: targetId,
          packRoot: root,
          packVersion: local.packVersion,
          detail: 'descriptor-unreachable',
        );
      }
      return const PackInstallResult(
        outcome: PackInstallOutcome.networkError,
        detail: 'descriptor-unreachable',
      );
    }

    if (local.present &&
        local.packVersion == remote.packVersion &&
        local.contentHash == remote.contentHash) {
      AppLogger.instance.i(
        '包已是最新，跳过下载 packId=$targetId version=${remote.packVersion}',
        tag: LogTag.ui,
      );
      onProgress?.call(1.0);
      return PackInstallResult(
        outcome: PackInstallOutcome.upToDate,
        packId: targetId,
        packRoot: root,
        packVersion: remote.packVersion,
      );
    }

    // ---- 下载 zip（命中本地已缓存完整 zip 时直接复用，否则 Range 续传）----
    final Directory cacheDir = Directory('$support/pets/.cache');
    final File zipFile = File(
      '${cacheDir.path}/$targetId-${remote.packVersion}.zip',
    );
    final File partFile = File('${zipFile.path}.part');
    await cacheDir.create(recursive: true);

    final bool cachedZipValid =
        await zipFile.exists() &&
        (remote.zipSha256.isEmpty ||
            await _sha256OfFile(zipFile) == remote.zipSha256);
    if (cachedZipValid) {
      AppLogger.instance.i(
        '复用本地缓存 zip 免重复下载 packId=$targetId version=${remote.packVersion}',
        tag: LogTag.ui,
      );
      onProgress?.call(0.85);
    } else {
      final int downloaded = await _downloadZip(
        remote: remote,
        partFile: partFile,
        onProgress: onProgress,
      );
      if (downloaded < 0) {
        return const PackInstallResult(
          outcome: PackInstallOutcome.networkError,
          detail: 'zip-download-failed',
        );
      }

      if (await partFile.exists()) {
        final String digest = await _sha256OfFile(partFile);
        if (digest != remote.zipSha256) {
          await _deleteQuietly(partFile);
          AppLogger.instance.w(
            '包 zip 校验不符，已删除待重下 expected=${_short(remote.zipSha256)}'
            ' actual=${_short(digest)}',
            tag: LogTag.ui,
          );
          return const PackInstallResult(
            outcome: PackInstallOutcome.integrityError,
            detail: 'zip-sha256-mismatch',
          );
        }
        await _deleteQuietly(zipFile);
        await partFile.rename(zipFile.path);
      }
    }

    // ---- 流式解压到 staging（防 OOM）----
    final String stamp = DateTime.now().millisecondsSinceEpoch.toString();
    final Directory staging = Directory(
      '$support/pets/.staging/$targetId-$stamp',
    );
    await _deleteQuietly(staging);
    await staging.create(recursive: true);
    try {
      await _streamExtractZip(zipFile, staging);
    } catch (error) {
      await _deleteQuietly(staging);
      AppLogger.instance.w(
        '包解压失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return const PackInstallResult(
        outcome: PackInstallOutcome.integrityError,
        detail: 'unzip-failed',
      );
    }

    final Directory? packDir = await _locatePackDir(staging, targetId);
    if (packDir == null) {
      await _deleteQuietly(staging);
      return const PackInstallResult(
        outcome: PackInstallOutcome.integrityError,
        detail: 'manifest-not-in-archive',
      );
    }

    final String? actualHash = await _contentHashOfDir(packDir);
    if (actualHash != remote.contentHash) {
      await _deleteQuietly(staging);
      AppLogger.instance.w(
        '包 contentHash 不符 expected=${_short(remote.contentHash)}'
        ' actual=${_short(actualHash ?? '')}',
        tag: LogTag.ui,
      );
      return const PackInstallResult(
        outcome: PackInstallOutcome.integrityError,
        detail: 'content-hash-mismatch',
      );
    }

    final PackInstallResult swapped = await _swapStagingIntoTarget(
      support: support,
      packId: targetId,
      packVersion: remote.packVersion,
      staging: staging,
      packDir: packDir,
      targetRoot: root,
      zipBytes: remote.zipBytes,
    );
    if (swapped.ok) {
      await _deleteQuietly(zipFile);
      onProgress?.call(1.0);
    }
    return swapped;
  }

  /// 原子交换目录（旧版备份回滚保障）。
  Future<PackInstallResult> _swapStagingIntoTarget({
    required String support,
    required String packId,
    required String packVersion,
    required Directory staging,
    required Directory packDir,
    required String targetRoot,
    required int zipBytes,
  }) async {
    final String stamp = DateTime.now().millisecondsSinceEpoch.toString();
    final Directory target = Directory(targetRoot);
    final Directory old = Directory('$support/pets/.old-$packId-$stamp');
    if (await target.exists()) {
      try {
        await target.rename(old.path);
      } catch (_) {
        await _deleteQuietly(target);
      }
    }
    await Directory('$support/pets').create(recursive: true);
    try {
      await packDir.rename(target.path);
    } catch (error) {
      if (await old.exists()) {
        try {
          await old.rename(target.path);
        } catch (_) {}
      }
      await _deleteQuietly(staging);
      AppLogger.instance.w(
        '包换目录失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return const PackInstallResult(
        outcome: PackInstallOutcome.integrityError,
        detail: 'swap-failed',
      );
    }
    await _deleteQuietly(staging);
    await _deleteQuietly(old);

    AppLogger.instance.i(
      '伙伴素材已安装 packId=$packId version=$packVersion root=$targetRoot',
      tag: LogTag.ui,
    );
    return PackInstallResult(
      outcome: PackInstallOutcome.installed,
      packId: packId,
      packRoot: targetRoot,
      packVersion: packVersion,
      bytes: zipBytes,
    );
  }

  /// 磁盘流式解压，避免百兆 zip 读入内存触发 OOM。
  static Future<void> _streamExtractZip(File zipFile, Directory staging) async {
    final InputFileStream input = InputFileStream(zipFile.path);
    try {
      final Archive archive = ZipDecoder().decodeStream(input);
      extractArchiveToDiskSync(archive, staging.path);
      archive.clearSync();
    } finally {
      await input.close();
    }
  }

  /// 拉描述文件。失败返回 null（调用方决定是「沿用本地」还是「报网络错」）。
  Future<PackDescriptor?> _fetchDescriptor() async {
    try {
      final http.Response resp = await _client
          .get(
            Uri.parse(_descriptorUrl),
            headers: const <String, String>{
              // Cloudflare 对无 UA 的请求会 403。
              'User-Agent': 'dshpartner-pack/1.0',
              'Cache-Control': 'no-store',
            },
          )
          .timeout(ioTimeout);
      if (resp.statusCode != 200) {
        AppLogger.instance.w('包描述 HTTP ${resp.statusCode}', tag: LogTag.ui);
        return null;
      }
      final PackDescriptor? parsed = PackDescriptor.tryParse(
        utf8.decode(resp.bodyBytes),
      );
      if (parsed == null) {
        AppLogger.instance.w('包描述解析失败', tag: LogTag.ui);
      }
      return parsed;
    } catch (error) {
      AppLogger.instance.w(
        '包描述请求失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return null;
    }
  }

  /// 流式下载 zip 到 .part，返回本次写入的字节数；失败返回 -1。
  Future<int> _downloadZip({
    required PackDescriptor remote,
    required File partFile,
    void Function(double progress)? onProgress,
  }) async {
    int existing = 0;
    if (await partFile.exists()) {
      existing = await partFile.length();
      // 已经下完但没改名：直接交给调用方校验。
      if (remote.zipBytes > 0 && existing == remote.zipBytes) return 0;
      // 比目标还大 = 脏文件，作废重下。
      if (remote.zipBytes > 0 && existing > remote.zipBytes) {
        await _deleteQuietly(partFile);
        existing = 0;
      }
    }

    final http.Request request = http.Request('GET', Uri.parse(remote.zipUrl))
      ..headers['User-Agent'] = 'dshpartner-pack/1.0'
      ..headers['Cache-Control'] = 'no-store';
    if (existing > 0) request.headers['Range'] = 'bytes=$existing-';

    IOSink? sink;
    try {
      final http.StreamedResponse resp = await _client
          .send(request)
          .timeout(ioTimeout);
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        AppLogger.instance.w('包下载 HTTP ${resp.statusCode}', tag: LogTag.ui);
        return -1;
      }
      // 服务端不认 Range 就从 0 重写，别在旧字节后面接一段新的。
      final bool append = existing > 0 && resp.statusCode == 206;
      if (!append && existing > 0) {
        await _deleteQuietly(partFile);
        existing = 0;
      }
      sink = partFile.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      int written = existing;
      final int total = remote.zipBytes > 0 ? remote.zipBytes : 0;
      await for (final List<int> chunk in resp.stream) {
        sink.add(chunk);
        written += chunk.length;
        if (total > 0) onProgress?.call(written / total);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (total > 0 && written != total) {
        AppLogger.instance.w('包下载不完整 $written/$total', tag: LogTag.ui);
        return -1;
      }
      return written - existing;
    } catch (error) {
      AppLogger.instance.w(
        '包下载中断 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return -1;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
    }
  }

  /// 在解包目录里找真正含 manifest.json 的那一层（最多下探两层）。
  Future<Directory?> _locatePackDir(Directory staging, String packId) async {
    if (await File('${staging.path}/manifest.json').exists()) return staging;
    final Directory direct = Directory('${staging.path}/$packId');
    if (await File('${direct.path}/manifest.json').exists()) return direct;
    try {
      await for (final FileSystemEntity entity in staging.list()) {
        if (entity is! Directory) continue;
        if (await File('${entity.path}/manifest.json').exists()) {
          return entity;
        }
      }
    } catch (_) {}
    return null;
  }

  /// 读本地包版本（只读 manifest 的两个字段，不跑完整校验）。
  _LocalState _readLocal(String root) {
    try {
      final File manifest = File('${root}manifest.json');
      if (!manifest.existsSync()) return const _LocalState();
      final Object? decoded = jsonDecode(manifest.readAsStringSync());
      if (decoded is! Map<String, Object?>) return const _LocalState();
      return _LocalState(
        present: true,
        packVersion: decoded['packVersion']?.toString(),
        contentHash: decoded['contentHash']?.toString(),
      );
    } catch (_) {
      return const _LocalState();
    }
  }

  /// 按契约算法算目录的 contentHash（与 computePackContentHash
  /// 和 tools/build_pet_pack.py::content_hash_of 逐字节同构）。
  ///
  /// **不用那个函数**（`lib/core/partner/pack_manifest.dart::computePackContentHash`）：
  /// 它要 `Map<String, List<int>>` 把 65 MB 全读进内存，
  /// 这里逐文件增量喂 digest，峰值只占一个文件。
  static Future<String?> _contentHashOfDir(Directory dir) async {
    try {
      final List<String> relatives = <String>[];
      final int baseLen = dir.path.endsWith('/')
          ? dir.path.length
          : dir.path.length + 1;
      await for (final FileSystemEntity entity in dir.list(recursive: true)) {
        if (entity is! File) continue;
        final String rel = entity.path.substring(baseLen).replaceAll('\\', '/');
        if (rel == 'manifest.json') continue;
        relatives.add(rel);
      }
      relatives.sort();
      final _DigestSink digestSink = _DigestSink();
      final ByteConversionSink hashInput = sha256.startChunkedConversion(
        digestSink,
      );
      for (final String rel in relatives) {
        hashInput.add(utf8.encode(rel));
        hashInput.add(const <int>[0]);
        await for (final List<int> chunk in File(
          '${dir.path}/$rel',
        ).openRead()) {
          hashInput.add(chunk);
        }
        hashInput.add(const <int>[0]);
      }
      hashInput.close();
      return digestSink.value.toString();
    } catch (_) {
      return null;
    }
  }

  static Future<String> _sha256OfFile(File file) async {
    final _DigestSink sink = _DigestSink();
    final ByteConversionSink input = sha256.startChunkedConversion(sink);
    await for (final List<int> chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return sink.value.toString();
  }

  static Future<void> _deleteQuietly(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } catch (_) {}
  }

  static String _short(String hex) =>
      hex.length <= 8 ? hex : hex.substring(0, 8);

  /// 关掉自建 client（注入的不关，谁建谁关）。
  void dispose() {
    if (_ownsClient) _client.close();
  }
}

/// sha256.startChunkedConversion 的接收端（不引 package:convert，它是 crypto
/// 的传递依赖，直接 import 会犯 depend_on_referenced_packages）。
class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// 本地包状态的只读快照。
@immutable
class _LocalState {
  const _LocalState({this.present = false, this.packVersion, this.contentHash});

  final bool present;
  final String? packVersion;
  final String? contentHash;
}
