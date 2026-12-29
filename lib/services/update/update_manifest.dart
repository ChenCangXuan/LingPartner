/// 更新清单（自持静态源）与包体模型。
///
/// ## 为什么是静态清单而不是第三方 API
///
/// 2026-12-11 实测：Gitee 开放接口对匿名调用已整体关闭——本仓、别家公共仓、
/// 连 `/emojis` 这种无关端点一律 403 `Rate Limit Exceeded`。而检查更新原先
/// 只走这条 API，等于把「旧版自救的唯一出口」挂在一个会随时关门、还需要凭据
/// 的第三方服务上。清单改由自持对象存储承载后：不需要任何凭据、不受第三方
/// 配额影响、出问题也能自己修。
///
/// ## 包体为什么不跟着搬
///
/// 实测 Gitee 直链匿名可下且快得多（约 977 KiB/s 对自持源的 212 KiB/s）。
/// 但「Gitee 直链随时可能也被关」按必然会发生设计：清单里同时给主地址与备份
/// 地址，主地址任何失败都立刻切备份，不是报错收场。
library;

import '../../core/config/app_edition.dart';

const int kUpdateMaxApkBytes = 300 * 1024 * 1024;

/// 地址是否属于允许的更新来源（必须是 https，且域名在白名单内）。
bool isAllowedUpdateUrl(String url, {String assetOrigin = AppEdition.assets}) {
  if (assetOrigin.isEmpty) return false;
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    return false;
  }
  return uri.origin == assetOrigin || uri.origin == 'https://gitee.com';
}

/// 已通过清单解析的安装包描述。
class UpdateInfo {
  final String version;
  final int buildNumber;

  /// 主下载地址（Gitee 直链）。
  final String downloadUrl;

  /// 备份下载地址（自持源）；没有时为空串。
  final String mirrorUrl;

  /// 包体字节数；0 表示清单未给出，不做上限校验。
  final int sizeBytes;

  final String sha256;
  final String changelog;

  /// 发布方声明的签名证书摘要（仅用于发布侧核对，客户端不据此拒装——
  /// Android 覆盖安装本身就会强制校验签名，那才是真正的信任根）。
  final String certSha256;

  const UpdateInfo({
    required this.version,
    required this.buildNumber,
    required this.downloadUrl,
    this.mirrorUrl = '',
    this.sizeBytes = 0,
    required this.sha256,
    required this.changelog,
    this.certSha256 = '',
  });

  /// 按优先级列出可尝试的下载地址：主地址在前，备份在后。
  List<String> get downloadCandidates => <String>[
    if (downloadUrl.isNotEmpty) downloadUrl,
    if (mirrorUrl.isNotEmpty) mirrorUrl,
  ];

  /// 解析自持静态清单。
  ///
  /// 只认 `schema: 1`。字段缺失或形状不对一律返回 null——宁可报「清单解析失败」，
  /// 也不要拿半份数据去猜一个下载地址。
  static UpdateInfo? parseFromManifest(Map<String, dynamic> json) {
    if (json['schema'] != 1) return null;

    final version = (json['version'] as Object?)?.toString() ?? '';
    final buildRaw = json['buildNumber'];
    final int? buildNumber = buildRaw is int
        ? buildRaw
        : int.tryParse((buildRaw as Object?)?.toString() ?? '');
    if (version.isEmpty || buildNumber == null) return null;

    final apkRaw = json['apk'];
    if (apkRaw is! Map) return null;
    final apk = <String, dynamic>{
      for (final entry in apkRaw.entries) '${entry.key}': entry.value,
    };

    final url = (apk['url'] as Object?)?.toString().trim() ?? '';
    final mirror = (apk['mirrorUrl'] as Object?)?.toString().trim() ?? '';
    if (url.isEmpty && mirror.isEmpty) return null;

    final sizeRaw = apk['size'];
    final int sizeBytes = sizeRaw is int
        ? sizeRaw
        : int.tryParse((sizeRaw as Object?)?.toString() ?? '') ?? 0;

    final sha =
        (apk['sha256'] as Object?)?.toString().trim().toLowerCase() ?? '';
    final cert =
        (apk['certSha256'] as Object?)?.toString().trim().toLowerCase() ?? '';

    return UpdateInfo(
      version: version,
      buildNumber: buildNumber,
      downloadUrl: url,
      mirrorUrl: mirror,
      sizeBytes: sizeBytes,
      sha256: sha,
      changelog: (json['changelog'] as Object?)?.toString() ?? '',
      certSha256: cert,
    );
  }

  /// 发布侧的清单写回（`scripts/release_apk.py` 用同一套字段）。
  Map<String, dynamic> toManifestJson({
    required String packageName,
    required String publishedAt,
    int minSupportedBuild = 0,
  }) {
    return <String, dynamic>{
      'schema': 1,
      'version': version,
      'buildNumber': buildNumber,
      'packageName': packageName,
      'minSupportedBuild': minSupportedBuild,
      'apk': <String, dynamic>{
        'url': downloadUrl,
        'mirrorUrl': mirrorUrl,
        'size': sizeBytes,
        'sha256': sha256,
        'certSha256': certSha256,
      },
      'changelog': changelog,
      'publishedAt': publishedAt,
    };
  }
}
