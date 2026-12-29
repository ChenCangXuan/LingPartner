import 'dart:async';

import '../core/config/app_edition.dart';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/logging/app_logger.dart';
import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'update/update_manifest.dart';

export 'update/update_manifest.dart';

/// 一次更新检查的结论。
///
/// **失败必须分得清是哪一种失败**：清单拿不到（真断网）、清单返回 4xx、
/// 清单内容不符合预期、清单过期，各占一档，界面按档给不同文案。禁止把多种
/// 失败合并成一句「网络不可达」——用户据此无法判断是自己的网还是软件的问题。
enum UpdateCheckResult {
  upToDate,
  updateAvailable,

  /// 清单端点返回了 4xx（404 说明清单还没发上去，403 说明被挡）。
  ///
  /// 这一档**绝不能被说成「已是最新版本」**：拿不到清单时我们对远端一无所知，
  /// 说「已是最新」就是伪造结果。
  manifestUnavailable,

  /// 真网络故障：连接失败、超时、TLS 握手失败、DNS 失败一类。
  networkError,

  /// 拿到了响应，但内容不是预期形状（不是 JSON、字段缺失、地址不在白名单）。
  parseError,
}

/// 一次检查的结果载体。
class UpdateCheckResponse {
  final UpdateCheckResult result;
  final UpdateInfo? updateInfo;

  /// 面向排查的简短原因（状态码、阶段一类）。**不含凭据与完整地址**。
  final String? message;

  const UpdateCheckResponse({
    required this.result,
    this.updateInfo,
    this.message,
  });

  @override
  String toString() {
    final String msg = message == null ? '' : ', message=$message';
    return 'UpdateCheckResponse(${result.name}$msg)';
  }
}

/// 自持静态清单地址（Cloudflare R2 + 自有域名）。
///
/// 这一行是检查更新的**唯一入口**：不需要凭据、不受第三方配额影响。
/// 发布侧 `scripts/release_apk.py` 负责在发版收尾把它原子替换成新版本。
String get kUpdateManifestUrl => AppEdition.assets.isEmpty
    ? ''
    : '${AppEdition.assets}/apk/latest.json';

bool matchesInstalledEdition(Map<String, dynamic> data) {
  final owner = EditionPorts.personal;
  // The legacy owner feed has no edition metadata. Never accept it in community.
  if (owner && !data.containsKey('edition') && !data.containsKey('applicationId')) {
    return true;
  }
  return data['edition'] == (owner ? 'owner' : 'community') &&
      data['applicationId'] == (owner
          ? 'com.dshpartner.dshpartner'
          : 'com.dshpartner.dshpartner.community');
}

class AppUpdateService {
  final Dio _dio;
  /// 原生通道名**必须**与 `ApkInstallPlugin.CHANNEL` 一致。
  ///
  /// 修前这里写的是 `com.dshpartner.dshpartner/apk_install`（多了一段包名），
  /// 而原生只注册 `dshpartner/apk_install`（见
  /// `android/app/src/main/kotlin/com/dshpartner/dshpartner/install/ApkInstallPlugin.kt`
  /// 的 `CHANNEL` 常量，由 `PartnerEngineHolder.registerShellChannels` 注册）。
  /// 名字对不上时 `invokeMethod` 抛的是 `MissingPluginException`——它不是
  /// `PlatformException` 的子类，下面三处 `on PlatformException` 全捕不到，
  /// 异常直接外抛，用户看到的就是「安装失败」而日志里没有任何原因。
  static const _channel = MethodChannel('dshpartner/apk_install');
  static const _hasUpdateKey = 'update_has_new_version';
  static const _updateVersionKey = 'update_new_version';

  /// 清单「最后更新时间」超过这个天数，就在结果里如实提示清单可能停更。
  static const Duration manifestStaleAfter = Duration(days: 30);

  Completer<UpdateCheckResponse>? _pendingCheck;

  final String assetOrigin;
  AppUpdateService({Dio? dio, this.assetOrigin = AppEdition.assets})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 15),
            ));

  Future<UpdateCheckResponse> checkForUpdate({bool silent = false}) async {
    if (assetOrigin.isEmpty) {
      return const UpdateCheckResponse(result: UpdateCheckResult.manifestUnavailable,
        message:'此版本未配置在线更新，请从原安装渠道获取新版。');
    }
    final mode = silent ? '静默' : '用户触发';
    if (_pendingCheck != null) {
      AppLogger.instance.i('更新检查[$mode]: 已有检查进行中，等待结果', tag: LogTag.update);
      return _pendingCheck!.future;
    }
    _pendingCheck = Completer<UpdateCheckResponse>();
    UpdateCheckResponse result = const UpdateCheckResponse(
      result: UpdateCheckResult.networkError,
      message: '未知失败',
    );
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      final currentVersion = packageInfo.version;

      AppLogger.instance.i(
        '更新检查[$mode]: 请求更新清单 (当前 v$currentVersion/$currentBuild)',
        tag: LogTag.update,
      );

      final response = await _dio.get<dynamic>(
        '$assetOrigin/apk/latest.json',
        queryParameters: <String, String>{
          '_t': DateTime.now().millisecondsSinceEpoch.toString(),
        },
        options: Options(
          responseType: ResponseType.plain,
          validateStatus: (status) => status != null && status < 500,
        ),
      );

      AppLogger.instance.i(
        '更新检查[$mode]: 清单响应 status=${response.statusCode}',
        tag: LogTag.update,
      );

      final int? status = response.statusCode;
      if (status != 200) {
        AppLogger.instance.w(
          '更新检查[$mode]: 清单不可用 status=$status',
          tag: LogTag.update,
        );
        result = UpdateCheckResponse(
          result: UpdateCheckResult.manifestUnavailable,
          message: '清单返回 $status',
        );
        return result;
      }

      final Object? data = response.data;
      if (data is! String || data.trim().isEmpty) {
        AppLogger.instance.w('更新检查[$mode]: 清单为空', tag: LogTag.update);
        result = const UpdateCheckResponse(
          result: UpdateCheckResult.parseError,
          message: '清单为空',
        );
        return result;
      }

      Map<String, dynamic> json;
      try {
        final Object? decoded = jsonDecode(data);
        if (decoded is! Map) throw const FormatException('not a map');
        json = <String, dynamic>{
          for (final entry in decoded.entries) '${entry.key}': entry.value,
        };
      } catch (e) {
        AppLogger.instance.w(
          '更新检查[$mode]: 清单不是合法 JSON type=${e.runtimeType}',
          tag: LogTag.update,
        );
        result = const UpdateCheckResponse(
          result: UpdateCheckResult.parseError,
          message: '清单不是合法 JSON',
        );
        return result;
      }

      if (json['packageName'] != packageInfo.packageName) {
        result = const UpdateCheckResponse(
          result: UpdateCheckResult.parseError,
          message: '更新清单与当前应用不匹配',
        );
        return result;
      }
      final UpdateInfo? info = matchesInstalledEdition(json)
          ? UpdateInfo.parseFromManifest(json) : null;
      if (info == null) {
        AppLogger.instance.w('更新检查[$mode]: 清单字段不符合预期', tag: LogTag.update);
        result = const UpdateCheckResponse(
          result: UpdateCheckResult.parseError,
          message: '清单字段不符合预期',
        );
        return result;
      }

      // 地址必须落在白名单里：清单被篡改时，这一层挡住「指到攻击者服务器」
      // 与「指到超大文件」两类危害，安装签名那一层只挡假包。
      for (final String candidate in info.downloadCandidates) {
        if (!isAllowedUpdateUrl(candidate,assetOrigin:assetOrigin)) {
          AppLogger.instance.w(
            '更新检查[$mode]: 下载地址不在允许来源内 host=${Uri.tryParse(candidate)?.host ?? "?"}',
            tag: LogTag.update,
          );
          result = const UpdateCheckResponse(
            result: UpdateCheckResult.parseError,
            message: '下载地址不在允许来源内',
          );
          return result;
        }
      }

      final String? staleHint = _staleHint(json);
      if (staleHint != null) {
        AppLogger.instance.w('更新检查[$mode]: $staleHint', tag: LogTag.update);
      }

      AppLogger.instance.i(
        '更新检查[$mode]: 当前 v$currentVersion($currentBuild) -> 清单 v${info.version}(${info.buildNumber})',
        tag: LogTag.update,
      );

      if (info.buildNumber > currentBuild) {
        AppLogger.instance.i('更新检查[$mode]: 发现新版本(buildNumber)', tag: LogTag.update);
        result = UpdateCheckResponse(
          result: UpdateCheckResult.updateAvailable,
          updateInfo: info,
          message: staleHint,
        );
        return result;
      }

      // Android 只按构建号判断可否升级。旧渠道可能使用更高的版本名。
      AppLogger.instance.i('更新检查[$mode]: 已是最新版本', tag: LogTag.update);
      result = UpdateCheckResponse(
        result: UpdateCheckResult.upToDate,
        message: staleHint,
      );
      return result;
    } on DioException catch (e) {
      // 4xx 因 validateStatus < 500 不会走到这里；能到这里的是连接类失败。
      AppLogger.instance.w(
        '更新检查[$mode]: 网络失败 type=${e.type.name}',
        tag: LogTag.update,
      );
      result = UpdateCheckResponse(
        result: UpdateCheckResult.networkError,
        message: '连不上更新源（${e.type.name}）',
      );
      return result;
    } catch (e) {
      AppLogger.instance.w(
        '更新检查[$mode]: 失败 type=${e.runtimeType}',
        tag: LogTag.update,
      );
      result = const UpdateCheckResponse(
        result: UpdateCheckResult.networkError,
        message: '检查更新时出错',
      );
      return result;
    } finally {
      _pendingCheck!.complete(result);
      _pendingCheck = null;
    }
  }

  /// 清单里的 `publishedAt` 太旧时给一句提示；不参与「有没有新版」的判断。
  static String? _staleHint(Map<String, dynamic> json) {
    final String raw = (json['publishedAt'] as Object?)?.toString() ?? '';
    final DateTime? at = DateTime.tryParse(raw);
    if (at == null) return null;
    final Duration age = DateTime.now().difference(at);
    if (age <= manifestStaleAfter) return null;
    return '清单已 ${age.inDays} 天未更新';
  }

  /// 依次尝试主地址与备份地址下载；任一成功即返回本地路径。
  ///
  /// 「Gitee 直链随时可能被关」按必然发生来设计：主地址任何失败（连接、超时、
  /// 4xx/5xx、写盘失败）都立刻切备份，不是报错收场。两条都失败才返回 null。
  Future<String?> downloadApk(
    UpdateInfo info, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (assetOrigin.isEmpty) return null;
    final candidates = info.downloadCandidates;
    if (candidates.isEmpty) {
      AppLogger.instance.w('下载APK: 清单没有给出任何下载地址', tag: LogTag.update);
      return null;
    }

    final dir = await getTemporaryDirectory();
    final savePath = '${dir.path}/app_update_${info.buildNumber}.apk';
    final file = File(savePath);

    if (file.existsSync()) {
      final valid = await verifySha256(savePath, info.sha256);
      if (valid) {
        AppLogger.instance.i('下载APK: 已有文件校验通过，跳过下载', tag: LogTag.update);
        onProgress?.call(1, 1);
        return savePath;
      }
      AppLogger.instance.i('下载APK: 已有文件校验失败，删除重下', tag: LogTag.update);
      try {
        await file.delete();
      } catch (_) {}
    }

    await _cleanOldApks(dir.path, excludeBuildNumber: info.buildNumber.toString());

    for (var i = 0; i < candidates.length; i++) {
      final String url = candidates[i];
      final bool isMirror = i > 0;
      if (!isAllowedUpdateUrl(url,assetOrigin:assetOrigin)) {
        AppLogger.instance.w(
          '下载APK: 第${i + 1}个地址不在允许来源内，跳过 host=${Uri.tryParse(url)?.host ?? "?"}',
          tag: LogTag.update,
        );
        continue;
      }
      AppLogger.instance.i(
        '下载APK: 尝试${isMirror ? "备份" : "主"}地址（${i + 1}/${candidates.length}）v${info.version} host=${Uri.tryParse(url)?.host}',
        tag: LogTag.update,
      );
      try {
        await _dio.download(
          url,
          savePath,
          onReceiveProgress: onProgress,
          cancelToken: cancelToken,
        );
        if (!await _isSizeAcceptable(savePath, info.sizeBytes)) {
          AppLogger.instance.w(
            '下载APK: 包体大小超出清单声明，丢弃并尝试下一个地址',
            tag: LogTag.update,
          );
          try {
            await file.delete();
          } catch (_) {}
          continue;
        }
        AppLogger.instance.i('下载APK: 下载完成（${i + 1}/${candidates.length}）', tag: LogTag.update);
        return savePath;
      } catch (e) {
        if (e is DioException && e.type == DioExceptionType.cancel) {
          AppLogger.instance.i('下载APK: 用户取消下载', tag: LogTag.update);
          return null;
        }
        AppLogger.instance.w(
          '下载APK: 第${i + 1}个地址失败 type=${e.runtimeType}',
          tag: LogTag.update,
        );
        try {
          if (file.existsSync()) await file.delete();
        } catch (_) {}
      }
    }

    AppLogger.instance.w('下载APK: 所有地址均失败', tag: LogTag.update);
    return null;
  }

  /// 清单声明了大小就必须对得上（允许 0 字节声明的老清单跳过）。
  static Future<bool> _isSizeAcceptable(String path, int declared) async {
    if (declared <= 0) return true;
    try {
      final int actual = await File(path).length();
      return actual == declared;
    } catch (_) {
      return false;
    }
  }

  /// 流式计算 SHA-256，不再把整个包读进内存。
  Future<bool> verifySha256(String filePath, String expectedHash) async {
    if (expectedHash.isEmpty) return true;
    try {
      final file = File(filePath);
      if (!file.existsSync()) return false;
      final digest = await sha256.bind(file.openRead()).first;
      final match = digest.toString() == expectedHash.toLowerCase();
      AppLogger.instance.i(
        'SHA-256校验: ${match ? "通过" : "失败"}',
        tag: LogTag.update,
      );
      return match;
    } catch (e) {
      AppLogger.instance.w('SHA-256校验异常 type=${e.runtimeType}', tag: LogTag.update);
      return false;
    }
  }

  Future<bool> canRequestInstall() async {
    try {
      final result = await _channel.invokeMethod<bool>('canRequestInstall');
      AppLogger.instance.i('安装权限检查: canInstall=$result', tag: LogTag.update);
      return result ?? false;
    } on MissingPluginException catch (e) {
      // 通道没注册（原生侧漏注册 / 通道名写错）与「权限没开」是两件事，
      // 必须分开记，否则只会看到一句没有原因的「安装失败」。
      AppLogger.instance.e(
        '安装权限检查: 原生通道未注册 ${e.message}',
        tag: LogTag.update,
      );
      return false;
    } on PlatformException catch (e) {
      AppLogger.instance.w('安装权限检查异常: ${e.message}', tag: LogTag.update);
      return false;
    }
  }

  Future<bool> requestInstallPermission() async {
    try {
      AppLogger.instance.i('请求安装权限: 跳转系统设置', tag: LogTag.update);
      // 原生 `requestInstallPermission` 只 `result.success(null)`：没有返回值。
      // 修前这里写 `invokeMethod<bool>`，null 解 bool 会抛 `TypeError`——
      // 就算通道名对了也走不到系统设置页。
      await _channel.invokeMethod<void>('requestInstallPermission');
      return false;
    } on MissingPluginException catch (e) {
      AppLogger.instance.e(
        '请求安装权限: 原生通道未注册 ${e.message}',
        tag: LogTag.update,
      );
      return false;
    } on PlatformException catch (e) {
      AppLogger.instance.w('请求安装权限异常: ${e.message}', tag: LogTag.update);
      return false;
    }
  }

  Future<bool> installApk(String filePath) async {
    try {
      AppLogger.instance.i('安装APK: 交给原生安装通道', tag: LogTag.update);
      final result = await _channel.invokeMethod<bool>('installApk', {
        'filePath': filePath,
      });
      AppLogger.instance.i('安装APK: invokeMethod返回 $result', tag: LogTag.update);
      return result ?? false;
    } on MissingPluginException catch (e) {
      AppLogger.instance.e(
        '安装APK: 原生通道未注册 ${e.message}',
        tag: LogTag.update,
      );
      return false;
    } on PlatformException catch (e) {
      AppLogger.instance.e('安装APK失败: ${e.message}', tag: LogTag.update);
      return false;
    }
  }

  Future<void> checkOnStartup() async {
    AppLogger.instance.i('启动时更新检查: 开始', tag: LogTag.update);
    final response = await checkForUpdate(silent: true);
    final prefs = await SharedPreferences.getInstance();
    if (response.result == UpdateCheckResult.updateAvailable && response.updateInfo != null) {
      await prefs.setBool(_hasUpdateKey, true);
      await prefs.setString(_updateVersionKey, response.updateInfo!.version);
      AppLogger.instance.i('启动时更新检查: 发现新版本 v${response.updateInfo!.version}', tag: LogTag.update);
    } else {
      // 只有「确实查到且没有新版」才清掉缓存标记；清单拿不到 / 断网 / 解析失败
      // 一律保留，否则失败一次就把「有新版本」的事实抹掉了。
      final bool confirmedNoUpdate = response.result == UpdateCheckResult.upToDate;
      if (confirmedNoUpdate) {
        await prefs.setBool(_hasUpdateKey, false);
        await prefs.remove(_updateVersionKey);
      }
      AppLogger.instance.i(
        '启动时更新检查: ${confirmedNoUpdate ? "无新版本" : "检查未完成（${response.result.name}）"}',
        tag: LogTag.update,
      );
    }
  }

  static const _autoUpdateInProgressKey = 'auto_update_in_progress';
  static const _autoUpdateEnabledKey = 'auto_update_enabled';

  static Future<bool> isAutoUpdateEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoUpdateEnabledKey) ?? false;
  }

  static Future<void> setAutoUpdateEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoUpdateEnabledKey, enabled);
    AppLogger.instance.i('自动更新开关: ${enabled ? "开启" : "关闭"}', tag: LogTag.update);
  }

  /// @deprecated 改用 UpdateStateManager 统一调度；保留以兼容潜在外部调用
  @Deprecated('改用 UpdateStateManager 统一调度；保留以兼容潜在外部调用')
  Future<void> autoUpdateIfNeeded() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_autoUpdateInProgressKey) ?? false) {
      AppLogger.instance.i('自动更新: 已在进行中，跳过', tag: LogTag.update);
      return;
    }

    AppLogger.instance.i('自动更新: 开始检查', tag: LogTag.update);
    final response = await checkForUpdate(silent: true);

    if (response.result != UpdateCheckResult.updateAvailable || response.updateInfo == null) {
      AppLogger.instance.i('自动更新: 无可用更新(${response.result.name})', tag: LogTag.update);
      return;
    }

    final info = response.updateInfo!;
    AppLogger.instance.i('自动更新: 发现新版本 v${info.version}(${info.buildNumber})', tag: LogTag.update);

    await prefs.setBool(_autoUpdateInProgressKey, true);
    try {
      final canInstall = await canRequestInstall();
      if (!canInstall) {
        AppLogger.instance.i('自动更新: 请求安装权限', tag: LogTag.update);
        await requestInstallPermission();
        AppLogger.instance.i('自动更新: 安装权限已请求，等待用户授权后下次触发', tag: LogTag.update);
        return;
      }

      AppLogger.instance.i('自动更新: 开始下载 v${info.version}', tag: LogTag.update);
      final apkPath = await downloadApk(info);
      if (apkPath == null) {
        AppLogger.instance.w('自动更新: 下载失败', tag: LogTag.update);
        return;
      }

      final valid = await verifySha256(apkPath, info.sha256);
      if (!valid) {
        AppLogger.instance.w('自动更新: SHA256校验失败', tag: LogTag.update);
        return;
      }

      AppLogger.instance.i('自动更新: 开始安装', tag: LogTag.update);
      await installApk(apkPath);
    } finally {
      await prefs.setBool(_autoUpdateInProgressKey, false);
    }
  }

  static Future<bool> hasCachedUpdate() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_hasUpdateKey) ?? false;
  }

  static Future<String?> cachedUpdateVersion() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_updateVersionKey);
  }

  Future<void> _cleanOldApks(String dirPath, {String? excludeBuildNumber}) async {
    try {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) return;
      await for (final entity in dir.list()) {
        if (entity is File &&
            (entity.path.contains('dshpartner_') || entity.path.contains('app_update_')) &&
            entity.path.endsWith('.apk')) {
          if (excludeBuildNumber != null) {
            final newNameMatch = entity.path.contains('app_update_$excludeBuildNumber.apk');
            final oldNameMatch = entity.path.contains('dshpartner_$excludeBuildNumber.apk');
            if (newNameMatch || oldNameMatch) {
              AppLogger.instance.i('清理旧APK: 跳过当前版本', tag: LogTag.update);
              continue;
            }
          }
          AppLogger.instance.i('清理旧APK: 删除旧包', tag: LogTag.update);
          await entity.delete();
        }
      }
    } catch (e) {
      AppLogger.instance.w('清理旧APK异常 type=${e.runtimeType}', tag: LogTag.update);
    }
  }
}
