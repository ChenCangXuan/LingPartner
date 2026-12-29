/// 灵伙伴首屏缓存。
///
/// 只保存当前配对已经可见的展示内容与工作摘要。存储键按账号、来源、安装
/// 身份和版本渠道隔离，记录另带配对编号。读取前重新核对本机授权，写入按
/// 先后顺序单调，迟到的旧结果不会覆盖较新的内容。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';
import 'partner_work_preview.dart';

/// 一次缓存读取的内容与保存时间。
final class PartnerWorkCached<T> {
  const PartnerWorkCached(this.value, this.savedAt);

  final T value;
  final DateTime savedAt;
}

/// 页面可注入的授权核对。生产留空，按当前配对重新核对。
typedef PartnerWorkCacheAuthorizer = Future<bool> Function(
  PartnerWorkPreview preview,
);

/// 按当前配对读写首屏缓存。页面先读本地，再在后台静默更新。
final class PartnerWorkCache {
  const PartnerWorkCache({this._authorize});

  static const PartnerWorkCache instance = PartnerWorkCache();

  static const int _maxRoots = 64;
  static const int _maxSessionsPerRoot = 200;
  static const int _maxSessionBytes = 48 * 1024;
  static const int _maxSessionLines = 20;
  // 只限制本机保存的历史快照数量。它不限制同时打开的会话。
  static const int _maxSessionKeys = 40;
  static Future<void> _pending = Future<void>.value();

  Future<void> _serialize(Future<void> Function() work) {
    final result = _pending.then((_) => work());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static const Set<String> _sessionKeys = {
    'id',
    'root',
    'title',
    'state',
    'live',
    'external',
    'model',
    'provider',
    'revision',
    'before',
    'canStop',
    'notice',
  };

  final PartnerWorkCacheAuthorizer? _authorize;

  PartnerLinkStorageScope scopeFor(PartnerLinkCredential credential) =>
      PartnerLinkStorageScope(
        account: credential.account,
        origin: credential.origin,
        deviceId: credential.localDeviceId,
        channel: credential.channel,
      );

  String _key(PartnerLinkCredential credential, String kind) =>
      scopeFor(credential).key('work-cache.v1.$kind');

  String _pairDigest(PartnerLinkCredential credential) =>
      sha256.convert(utf8.encode(credential.sessionId)).toString();

  String _sessionKey(PartnerLinkCredential credential, String id) => _key(
    credential,
    'session.${sha256.convert(utf8.encode(id)).toString().substring(0, 24)}',
  );

  /// 缓存只在当前配对仍在本机有效时可用。
  Future<bool> _isAuthorized(PartnerWorkPreview preview) async {
    final custom = _authorize;
    if (custom != null) return custom(preview);
    final credential = preview.credential;
    if (credential.channel != preview.service.appChannel ||
        !credential.scopes.contains(PartnerLinkScope.work)) {
      return false;
    }
    try {
      final current = await preview.service.current(
        account: credential.account,
        origin: credential.origin,
        accountProvider: preview.accountProvider,
      );
      return current != null &&
          current.isSameCredential(credential) &&
          current.scopes.contains(PartnerLinkScope.work);
    } on Object {
      return false;
    }
  }

  Future<({DateTime at, int order, Object? data})?> _readRecord(
    PartnerLinkService service,
    PartnerLinkCredential credential,
    String key,
  ) async {
    final raw = await service.secretStore.read(key);
    if (raw == null) return null;
    try {
      final map = partnerLinkObject(jsonDecode(raw), const {
        'pair',
        'at',
        'order',
        'data',
      });
      final at = partnerLinkMillis(map['at']);
      final order = map['order'];
      if (map.length != 4 ||
          map['pair'] != _pairDigest(credential) ||
          at == null ||
          order is! int ||
          order < 0) {
        return null;
      }
      return (
        at: DateTime.fromMillisecondsSinceEpoch(at),
        order: order,
        data: map['data'],
      );
    } on Object {
      return null;
    }
  }

  Future<void> _writeRecord(
    PartnerLinkService service,
    PartnerLinkCredential credential,
    String key,
    Object? data,
    int order,
  ) async {
    final old = await _readRecord(service, credential, key);
    if (old != null && old.order > order) return;
    await service.secretStore.write(
      key,
      jsonEncode({
        'pair': _pairDigest(credential),
        'at': DateTime.now().millisecondsSinceEpoch,
        'order': order,
        'data': data,
      }),
    );
  }

  /// 上一次成功读取的当前工作。调用方应先展示，再在后台重新读取。
  Future<PartnerWorkCached<WorkPreview>?> readBoard(
    PartnerWorkPreview preview,
  ) async {
    if (!await _isAuthorized(preview)) return null;
    final key = _key(preview.credential, 'board');
    final record = await _readRecord(preview.service, preview.credential, key);
    if (record == null) return null;
    try {
      return PartnerWorkCached(WorkPreview.parse(record.data), record.at);
    } on Object {
      await preview.service.secretStore.delete(key);
      return null;
    }
  }

  Future<void> writeBoard(
    PartnerWorkPreview preview,
    WorkPreview value, {
    int? order,
  }) => _serialize(() async {
    if (!await _isAuthorized(preview)) return;
    await _writeRecord(
      preview.service,
      preview.credential,
      _key(preview.credential, 'board'),
      value.toJson(),
      order ?? DateTime.now().microsecondsSinceEpoch,
    );
  });

  /// 上一次成功读取的工作区与会话目录。
  Future<PartnerWorkCached<List<Map<String, Object?>>>?> readOfficeRoots(
    PartnerWorkPreview preview,
  ) async {
    if (!await _isAuthorized(preview)) return null;
    final key = _key(preview.credential, 'roots');
    final record = await _readRecord(preview.service, preview.credential, key);
    if (record == null) return null;
    final roots = _parseRoots(record.data);
    if (roots == null) {
      await preview.service.secretStore.delete(key);
      return null;
    }
    return PartnerWorkCached(roots, record.at);
  }

  Future<void> writeOfficeRoots(
    PartnerWorkPreview preview,
    List<Map<String, Object?>> roots, {
    int? order,
  }) => _serialize(() async {
    final clean = _parseRoots(roots);
    if (clean == null) return;
    if (!await _isAuthorized(preview)) return;
    await _writeRecord(
      preview.service,
      preview.credential,
      _key(preview.credential, 'roots'),
      clean,
      order ?? DateTime.now().microsecondsSinceEpoch,
    );
  });

  /// 最近一场工作会话的首页。只保留最近几行文字，附件与待答问题另行读取。
  Future<PartnerWorkCached<Map<String, Object?>>?> readSession(
    PartnerWorkPreview preview,
    String sessionId, {
    String? rootId,
  }) async {
    if (!await _isAuthorized(preview)) return null;
    final key = _sessionKey(preview.credential, sessionId);
    final record = await _readRecord(preview.service, preview.credential, key);
    if (record == null) return null;
    final data = _sanitizeSession(record.data);
    if (data == null ||
        data['id'] != sessionId ||
        (rootId != null && data['root'] != rootId)) {
      await preview.service.secretStore.delete(key);
      return null;
    }
    return PartnerWorkCached(data, record.at);
  }

  Future<void> writeSession(
    PartnerWorkPreview preview,
    Map<String, Object?> data, {
    int? order,
  }) => _serialize(() async {
    final session = _sanitizeSession(data);
    if (session == null) return;
    if (utf8.encode(jsonEncode(session)).length > _maxSessionBytes) return;
    if (!await _isAuthorized(preview)) return;
    final stamp = order ?? DateTime.now().microsecondsSinceEpoch;
    await _writeRecord(
      preview.service,
      preview.credential,
      _sessionKey(preview.credential, session['id']! as String),
      session,
      stamp,
    );
    await _touchIndex(preview, session['id']! as String, stamp);
  });

  Future<void> _touchIndex(
    PartnerWorkPreview preview,
    String sessionId,
    int order,
  ) async {
    final key = _key(preview.credential, 'sessions');
    final record = await _readRecord(preview.service, preview.credential, key);
    final ids = <String>[];
    if (record?.data is List) {
      ids.addAll((record!.data as List).whereType<String>());
    }
    ids.remove(sessionId);
    ids.insert(0, sessionId);
    while (ids.length > _maxSessionKeys) {
      final evicted = ids.removeLast();
      await preview.service.secretStore.delete(
        _sessionKey(preview.credential, evicted),
      );
    }
    await _writeRecord(
      preview.service,
      preview.credential,
      key,
      ids,
      record != null && record.order > order ? record.order : order,
    );
  }

  /// 撤销、换账号或配对失效时按范围整组删除。不再核对旧授权。
  Future<void> clearScope(
    PartnerLinkSecretStore store,
    PartnerLinkStorageScope scope,
  ) => _serialize(() async {
    final indexKey = scope.key('work-cache.v1.sessions');
    try {
      final raw = await store.read(indexKey);
      if (raw != null) {
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded['data'] is List) {
          for (final id in (decoded['data'] as List).whereType<String>()) {
            await store.delete(
              scope.key(
                'work-cache.v1.session.${sha256.convert(utf8.encode(id)).toString().substring(0, 24)}',
              ),
            );
          }
        }
      }
    } on Object {
      // 索引损坏时仍继续删除固定键。
    }
    for (final kind in const ['board', 'roots', 'sessions']) {
      await store.delete(scope.key('work-cache.v1.$kind'));
    }
  });

  static List<Map<String, Object?>>? _parseRoots(Object? raw) {
    if (raw is! List || raw.length > _maxRoots) return null;
    final roots = <Map<String, Object?>>[];
    for (final item in raw) {
      if (item is! Map) return null;
      final row = item.map((key, value) => MapEntry(key.toString(), value));
      final rootId = _text(row['rootId'], 240);
      final name = _text(row['name'], 240);
      final rawSessions = row['sessions'];
      final rawLeads = row['leads'];
      if (rootId == null ||
          name == null ||
          rawSessions is! List ||
          rawSessions.length > _maxSessionsPerRoot ||
          rawLeads is! List) {
        return null;
      }
      final sessions = <Map<String, Object?>>[];
      for (final session in rawSessions) {
        if (session is! Map) return null;
        final id = _text(session['id'], 240);
        final title = _text(session['title'], 240);
        if (id == null || title == null) return null;
        sessions.add({
          'id': id,
          'title': title,
          'provider': _text(session['provider'], 64),
          'state': _text(session['state'], 32),
        });
      }
      final leads = <Map<String, Object?>>[];
      for (final lead in rawLeads) {
        if (lead is! Map) return null;
        final id = _text(lead['id'], 240);
        final leadName = _text(lead['name'], 120);
        final paletteKey = _text(lead['avatarKey'], 64);
        if (id == null || leadName == null || paletteKey == null) return null;
        leads.add({
          'id': id,
          'name': leadName,
          'avatarKey': paletteKey,
          'mandate': _text(lead['mandate'], 240),
        });
      }
      roots.add({
        'rootId': rootId,
        'name': name,
        'path': _text(row['path'], 1024),
        'identityDigest': _text(row['identityDigest'], 256),
        'more': row['more'] == true,
        'leads': leads,
        'sessions': sessions,
      });
    }
    return roots;
  }

  static Map<String, Object?>? _sanitizeSession(Object? raw) {
    if (raw is! Map) return null;
    final data = raw.map((key, value) => MapEntry(key.toString(), value));
    final id = _text(data['id'], 240);
    final root = _text(data['root'], 240);
    final rawLines = data['lines'];
    if (id == null || root == null || rawLines is! List) return null;
    final start = rawLines.length > _maxSessionLines
        ? rawLines.length - _maxSessionLines
        : 0;
    final lines = <Map<String, Object?>>[];
    var remaining = _maxSessionBytes - 4096;
    for (final item in rawLines.skip(start).toList().reversed) {
      if (item is! Map) continue;
      final role = _text(item['role'], 16);
      final content = item['text'];
      if (role == null || content is! String || content.isEmpty) continue;
      var text = content;
      if (utf8.encode(jsonEncode(content)).length > remaining) {
        if (remaining < 512) break;
        final tail = String.fromCharCodes(
          content.runes
              .toList()
              .reversed
              .take((remaining - 8) ~/ 6)
              .toList()
              .reversed,
        );
        text = '…$tail';
      }
      final line = {'role': role, 'text': text};
      remaining -= utf8.encode(jsonEncode(line)).length;
      lines.insert(0, line);
      if (remaining < 128) break;
    }
    final clean = <String, Object?>{};
    for (final entry in data.entries) {
      if (!_sessionKeys.contains(entry.key)) continue;
      final value = entry.value;
      if (value == null || value is String || value is int || value is bool) {
        clean[entry.key] = value;
      }
    }
    clean
      ..['id'] = id
      ..['root'] = root
      ..['lines'] = lines;
    return clean;
  }

  static String? _text(Object? raw, int max) {
    if (raw is! String) return null;
    final value = raw.trim();
    if (value.isEmpty || value.length > max) return null;
    if (value.codeUnits.any((unit) => unit < 0x20)) return null;
    return value;
  }
}
