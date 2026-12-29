import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../storage_root.dart' show DesktopChannel;

/// 只描述个人版电脑上的候选。可见、匹配均不代表有权对话。
final class DesktopMagpie {
  const DesktopMagpie._(
    this.baseUrl,
    this.visibleModelIds,
    this.preferredModelId,
  );

  final Uri baseUrl;
  final List<String> visibleModelIds;

  /// Codex 当前选择，尚未换成服务路由。无明确选择时由用户选。
  final String? preferredModelId;

  /// 可直接传入同一 Codex 实例 listModels() 返回的 model 列。
  /// 空列表也有权威性。仅在未提供列表时尝试本机的可见目录。
  static Future<DesktopMagpie?> discover({
    required DesktopChannel channel,
    Directory? codexHome,
    Iterable<String>? visibleModelIds,
  }) async {
    if (channel != DesktopChannel.personal) return null;
    try {
      final home = codexHome ?? _defaultHome();
      if (home == null || !_localPath(home.path)) return null;
      final config = await _readConfig(await _file(home, 'config.toml'));
      final provider = config['model_provider'];
      // Codex Desktop 也会用 openai 入口和单独指定的本机 Magpie 可见清单。
      // 只认显式配置的同名来源和清单，绝不取当前入口的认证信息。
      final desktopCatalog =
          provider == 'openai' &&
          config['model_catalog_json'] == 'magpie-desktop-models.json';
      if (provider != 'magpie' && !desktopCatalog) return null;
      final url = _localUrl(config['model_providers.magpie.base_url']);
      if (url == null) return null;

      final ids = visibleModelIds == null
          ? await _visibleCatalog(home, config['model_catalog_json'])
          : visibleModelIds.where(_validId).toSet();
      if (ids.isEmpty) return null;
      final selected = config['model'];
      return DesktopMagpie._(
        url,
        List.unmodifiable(ids),
        ids.contains(selected) ? selected : null,
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// 只传给此 baseUrl 拉到的完整服务标识。两个方向都必须唯一。
  DesktopMagpieMatch match(Iterable<String> serviceIds) {
    final available = serviceIds.where(_validId).toSet();
    final routes = <String, String>{};
    final claimed = <String>{};
    final collisions = <String>{};
    for (final id in visibleModelIds) {
      final candidates = [
        if (available.contains(id)) id,
        if (!id.startsWith('codex/') && available.contains('codex/$id'))
          'codex/$id',
      ];
      for (final route in candidates) {
        if (!claimed.add(route)) collisions.add(route);
      }
      if (candidates.length == 1) routes[id] = candidates.single;
    }
    routes.removeWhere((_, route) => collisions.contains(route));
    return DesktopMagpieMatch._(
      Map.unmodifiable(routes),
      routes[preferredModelId],
    );
  }
}

final class DesktopMagpieMatch {
  const DesktopMagpieMatch._(this.routes, this.preferredServiceId);

  /// Codex 可见标识 → Magpie 完整服务标识。空表不能登记。
  final Map<String, String> routes;
  final String? preferredServiceId;
}

final _idPattern = RegExp(
  r'^[a-zA-Z0-9][a-zA-Z0-9._:+-]*(/[a-zA-Z0-9][a-zA-Z0-9._:+-]*)*$',
);
bool _validId(String id) => id.length <= 256 && _idPattern.hasMatch(id);

Uri? _localUrl(String? value) {
  // 校验原文，防止 URI 规范化抹掉用户信息、转义或路径跳转。
  if (value == null ||
      !RegExp(
        r'^https?://(localhost|127\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|\[::1\])(:[0-9]{1,5})?(/v1)?/?$',
        caseSensitive: false,
      ).hasMatch(value)) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.port < 1 || uri.port > 65535) return null;
  if (uri.host != 'localhost' &&
      InternetAddress.tryParse(uri.host)?.isLoopback != true) {
    return null;
  }
  return uri.replace(path: uri.path.replaceFirst(RegExp(r'/$'), ''));
}

Directory? _defaultHome() {
  final env = Platform.environment;
  for (final key in ['LINGPARTNER_CODEX_HOME', 'CODEX_HOME']) {
    final path = env[key];
    if (path != null && path.trim().isNotEmpty) return Directory(path);
  }
  final profile = env[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  if (profile == null || profile.isEmpty) return null;
  return Directory(p.join(profile, '.codex'));
}

bool _localPath(String path) =>
    p.isAbsolute(path) &&
    (!Platform.isWindows || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path)) &&
    !path.contains('\x00');

Future<File> _file(Directory home, String name) async {
  final file = File(p.join(home.path, name));
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file ||
      !p.equals(await file.resolveSymbolicLinks(), file.path)) {
    throw const FormatException();
  }
  return file;
}

Future<Set<String>> _visibleCatalog(Directory home, String? configured) async {
  // 配置不得引导读取任意 JSON。仅认同一目录中的模型清单，拒绝重定向。
  final path = configured == null
      ? p.join(home.path, 'models_cache.json')
      : p.join(home.path, configured);
  final name = p.basename(path);
  if (!p.equals(p.dirname(path), home.path) ||
      !RegExp(
        r'^(?:(?:codex|magpie|magpie-desktop)[_-])?(?:models(?:_cache)?|model_catalog)\.json$',
      ).hasMatch(name)) {
    throw const FormatException();
  }
  final file = await _file(home, name);
  const limit = 4 * 1024 * 1024;
  final handle = await file.open();
  final Object? catalog;
  try {
    final size = await handle.length();
    if (size > limit) throw const FormatException();
    final bytes = await handle.read(size);
    if (bytes.length != size) throw const FormatException();
    catalog = jsonDecode(utf8.decode(bytes));
  } finally {
    await handle.close();
  }
  if (catalog is! Map || catalog['models'] is! List) {
    throw const FormatException();
  }
  final visible = <String>{};
  final excluded = <String>{};
  for (final row in catalog['models'] as List) {
    if (row is! Map) continue;
    final id = row['slug'];
    if (id is! String || !_validId(id)) continue;
    if (row['visibility'] != 'list' ||
        (row.containsKey('hidden') && row['hidden'] != false)) {
      excluded.add(id);
    } else {
      visible.add(id);
    }
  }
  return visible..removeAll(excluded);
}

// 只识别决定来源、地址、目录和当前选择的单行 TOML 字符串。
// 跳过其他赋值的值，不解析请求头或认证设置。遇到多行字符串不猜边界。
Future<Map<String, String>> _readConfig(File file) async {
  final result = <String, String>{};
  var section = '';
  const root = {'model', 'model_provider', 'model_catalog_json', 'profile'};
  const provider = 'model_providers.magpie';
  final valuePattern = RegExp(
    r'''^(?:"((?:[^"\\]|\\\\)*)"|'([^']*)')\s*(?:#.*)?$''',
  );
  const openBracket = 0x5b, comment = 0x23, equals = 0x3d;
  final line = <int>[];
  String? key;
  var skip = false;
  var repeated = 0;
  var last = -1;
  var total = 0;
  void finish() {
    if (key != null) {
      final match = valuePattern.firstMatch(utf8.decode(line).trim());
      if (match == null || result.containsKey(key) || key == 'profile') {
        throw const FormatException();
      }
      result[key!] = match[1]?.replaceAll(r'\\', '\\') ?? match[2]!;
    } else if (line.isNotEmpty && line.first == openBracket) {
      final header = utf8.decode(line).trim();
      if (!header.endsWith(']')) throw const FormatException();
      section = header.substring(1, header.length - 1).trim();
      if (section.isEmpty) throw const FormatException();
    }
    line.clear();
    key = null;
    skip = false;
  }

  await for (final bytes in file.openRead()) {
    total += bytes.length;
    if (total > 512 * 1024) throw const FormatException();
    for (final byte in bytes) {
      repeated = byte == last ? repeated + 1 : 1;
      last = byte;
      if ((byte == 0x22 || byte == 0x27) && repeated == 3) {
        throw const FormatException();
      }
      if (byte == 0x0a) {
        finish();
      } else if (!skip) {
        if (key == null && line.isEmpty && (byte == 0x20 || byte == 0x09)) {
          continue;
        }
        if (key == null && byte == comment) {
          skip = true;
        } else if (key == null && byte == equals) {
          final field = utf8.decode(line).trim();
          line.clear();
          if (section.isEmpty && root.contains(field)) {
            key = field;
          } else if (section.toLowerCase() == provider && field == 'base_url') {
            key = '$section.base_url';
          } else {
            skip = true;
          }
        } else {
          line.add(byte);
        }
      }
    }
  }
  finish();
  return result;
}
