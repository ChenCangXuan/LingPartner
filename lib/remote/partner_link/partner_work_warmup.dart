/// 当前伙伴工作台与最近工作会话的后台预热。
///
/// 页面先用 [PartnerWorkCache] 展示上次内容，本服务在后台静默更新。相同配对
/// 与网络档位的并发请求合并为一份；撤销、换账号或重新配对后，旧请求的结果
/// 一律丢弃。WiFi 预取工作摘要、工作区目录和多场最近会话，蜂窝只取摘要与
/// 最近一场会话的最近一页。
library;

import 'dart:async';

import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_link_connection.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';
import 'partner_link_transport.dart';
import 'partner_office_reads.dart';
import 'partner_work_cache.dart';
import 'partner_work_preview.dart';

/// 测试或嵌入时可替换的当前配对来源。生产留空，按本机账号与配对读取。
typedef PartnerWorkWarmupPairing = Future<PartnerWorkPreview?> Function();

/// 一次目录预取的结果：首屏工作区，加上若干场会话的最近一页。
typedef PartnerWorkWarmupOffice = ({
  List<Map<String, Object?>> roots,
  List<Map<String, Object?>> sessions,
});

typedef PartnerWorkWarmupBoardReader = Future<WorkPreview> Function(
  PartnerWorkPreview work,
);
typedef PartnerWorkWarmupOfficeReader =
    Future<PartnerWorkWarmupOffice> Function(
      PartnerWorkPreview work, {
      required bool unmetered,
    });

/// 启动、配对成功、换网与授权撤销时由主控调用。
final class PartnerWorkWarmup {
  PartnerWorkWarmup({
    required this.service,
    required this.accountProvider,
    this._connector = const PartnerLinkTcpTransportConnector(),
    this._cache = PartnerWorkCache.instance,
    this._pairing,
    this._boardReader,
    this._officeReader,
  });

  final PartnerLinkService service;
  final PartnerLinkAccountProvider accountProvider;
  final PartnerLinkTransportConnector _connector;
  final PartnerWorkCache _cache;
  final PartnerWorkWarmupPairing? _pairing;
  final PartnerWorkWarmupBoardReader? _boardReader;
  final PartnerWorkWarmupOfficeReader? _officeReader;

  final Map<String, Future<void>> _inflight = <String, Future<void>>{};
  final Set<String> _revoked = <String>{};
  PartnerLinkCredential? _last;
  int _generation = 0;
  int _order = 0;
  // 未收到换网通知前按计费网络处理，避免冷启动直接走蜂窝大流量。
  bool _unmetered = false;

  // 蜂窝只预取最近一场；WiFi 预取多场，并在有空余工作区时用 threads 续页。
  static const int _cellSessions = 1;
  static const int _wifiSessions = 32;

  /// 冷启动：按上次已知网络档位先拉一次，失败保留已有缓存。
  Future<void> onStartup() => _run(unmetered: _unmetered);

  /// 首次配对确认后立即预热，不再等在页面上点开。
  Future<void> onPaired() => _run(unmetered: _unmetered);

  Future<void> onNetworkChanged({required bool unmetered}) {
    _unmetered = unmetered;
    return _run(unmetered: unmetered);
  }

  /// 撤销、换账号或配对变化：停止旧请求、丢弃迟到结果并清除本范围缓存。
  /// 主控已持有被撤销的凭据时可直接传入，不必依赖本次进程内是否预热过。
  Future<void> onAuthorizationRevoked({
    PartnerLinkCredential? credential,
  }) async {
    _generation++;
    _inflight.clear();
    final target = credential ?? _last;
    _last = null;
    if (target == null) return;
    _revoked.add(target.sessionId);
    while (_revoked.length > 8) {
      _revoked.remove(_revoked.first);
    }
    try {
      await _cache.clearScope(service.secretStore, _cache.scopeFor(target));
    } on Object {
      // 存储暂不可用时旧请求已停，不会再展示新结果。
    }
  }

  Future<void> _run({required bool unmetered}) async {
    final PartnerWorkPreview? preview;
    try {
      preview = await _currentPreview();
    } on Object {
      return;
    }
    if (preview == null) return;
    final credential = preview.credential;
    if (_revoked.contains(credential.sessionId)) return;
    _last = credential;
    final key = '${credential.sessionId}:${unmetered ? 'wifi' : 'cell'}';
    if (_inflight[key] case final running?) return running;
    final generation = _generation;
    final job = _prefetch(
      preview,
      unmetered: unmetered,
      generation: generation,
    );
    _inflight[key] = job;
    try {
      await job;
    } finally {
      if (identical(_inflight[key], job)) _inflight.remove(key);
    }
  }

  Future<PartnerWorkPreview?> _currentPreview() async {
    final custom = _pairing;
    if (custom != null) return custom();
    final account = await accountProvider();
    if (account == null) return null;
    final credential = await service.current(
      account: account.account,
      origin: account.origin,
      accountProvider: accountProvider,
    );
    if (credential == null ||
        credential.channel != service.appChannel ||
        !credential.scopes.contains(PartnerLinkScope.work)) {
      return null;
    }
    return PartnerWorkPreview(
      service,
      credential,
      accountProvider: accountProvider,
    );
  }

  Future<void> _prefetch(
    PartnerWorkPreview preview, {
    required bool unmetered,
    required int generation,
  }) async {
    final credential = preview.credential;
    final order = _nextOrder();
    bool stale() =>
        generation != _generation || _revoked.contains(credential.sessionId);
    try {
      final board = await (_boardReader?.call(preview) ?? _readBoard(preview));
      if (!stale()) {
        await _cache.writeBoard(preview, board, order: order);
      }
    } on Object {
      // 读失败保留上次内容，等前台刷新或下次换网再试。
    }
    if (stale()) return;
    try {
      final office =
          await (_officeReader?.call(preview, unmetered: unmetered) ??
              _readOffice(
                preview,
                unmetered: unmetered,
                order: order,
                stale: stale,
              ));
      if (stale()) return;
      if (_officeReader != null && office.roots.isNotEmpty) {
        await _cache.writeOfficeRoots(preview, office.roots, order: order);
      }
      for (final session in office.sessions) {
        if (stale()) return;
        await _cache.writeSession(preview, session, order: order);
      }
    } on Object {
      // 目录或会话失败不影响已经写入的工作摘要。
    }
  }

  int _nextOrder() {
    final now = DateTime.now().microsecondsSinceEpoch;
    return _order = now > _order ? now : _order + 1;
  }

  Future<WorkPreview> _readBoard(PartnerWorkPreview preview) =>
      PartnerOfficeReads.board(preview, _connector);

  /// 服务端 `list` 返回工作区，每个工作区带最近十场会话摘要；`read` 按会话
  /// 编号取最近一页。只按服务端给出的编号取数，不猜编号也不按标题匹配。
  Future<PartnerWorkWarmupOffice> _readOffice(
    PartnerWorkPreview preview, {
    required bool unmetered,
    required int order,
    required bool Function() stale,
  }) async {
    if (!preview.credential.scopes.containsAll(PartnerLinkScopes.all)) {
      return (
        roots: const <Map<String, Object?>>[],
        sessions: const <Map<String, Object?>>[],
      );
    }
    final exchange = PartnerDeviceExchange(preview);
    final data = await PartnerOfficeReads.request(preview, _connector, {
      'action': 'list',
    });
    final rawRoots = data['roots'];
    if (rawRoots is! List) {
      return (
        roots: const <Map<String, Object?>>[],
        sessions: const <Map<String, Object?>>[],
      );
    }
    final roots = <Map<String, Object?>>[];
    for (final item in rawRoots) {
      if (item is! Map) continue;
      roots.add(item.map((key, value) => MapEntry(key.toString(), value)));
    }
    if (stale()) return (roots: roots, sessions: <Map<String, Object?>>[]);
    await _cache.writeOfficeRoots(preview, roots, order: order);
    final candidates = <({String id, String root, int updated})>[];
    for (final root in roots) {
      final rootId = root['rootId'];
      final rows = root['sessions'];
      if (rootId is! String || rows is! List) continue;
      for (final row in rows) {
        if (row is! Map) continue;
        final id = row['id'];
        if (id is! String || id.isEmpty) continue;
        final updated = row['updated'];
        candidates.add((
          id: id,
          root: rootId,
          updated: updated is int ? updated : 0,
        ));
      }
      // WiFi 下继续取该工作区的更多会话，不让首屏只停在十场摘要。
      if (!stale() &&
          unmetered &&
          root['more'] == true &&
          rows.isNotEmpty &&
          candidates.length < _wifiSessions) {
        final page = await exchange.call(
          _connector,
          PartnerDeviceExchange.officeMethod,
          {'action': 'threads', 'root': rootId, 'cursor': rows.length},
        );
        final extra = page['sessions'];
        if (extra is List) {
          for (final row in extra) {
            if (row is! Map) continue;
            final id = row['id'];
            if (id is! String || id.isEmpty) continue;
            final updated = row['updated'];
            candidates.add((
              id: id,
              root: rootId,
              updated: updated is int ? updated : 0,
            ));
          }
        }
      }
    }
    candidates.sort((left, right) => right.updated.compareTo(left.updated));
    final limit = unmetered ? _wifiSessions : _cellSessions;
    final sessions = <Map<String, Object?>>[];
    final seen = <String>{};
    for (final candidate in candidates) {
      if (sessions.length >= limit) break;
      if (!seen.add(candidate.id)) continue;
      if (stale()) break;
      final Map<String, Object?> reply;
      try {
        reply = await PartnerOfficeReads.request(preview, _connector, {
          'action': 'read',
          'id': candidate.id,
        });
      } on Object {
        continue;
      }
      if (reply['id'] != candidate.id || reply['root'] != candidate.root) {
        continue;
      }
      if (stale()) break;
      await _cache.writeSession(preview, reply, order: order);
      sessions.add(reply);
    }
    // 每场读完即写入，后续调用者可以直接使用，不再二次写入。
    return (roots: roots, sessions: const <Map<String, Object?>>[]);
  }
}

/// 主控挂接入口。启动、配对成功、换网与授权撤销时各调用一次。
final class PartnerWorkWarmupRuntime {
  PartnerWorkWarmupRuntime._();

  static PartnerWorkWarmup? _instance;

  static PartnerWorkWarmup get instance => _instance ??= PartnerWorkWarmup(
    service: PartnerPhoneConnection.service,
    accountProvider: PartnerPhoneConnection.presenceProvider,
  );

  static Future<void> onStartup() => instance.onStartup();

  static Future<void> onPaired() => instance.onPaired();

  static Future<void> onNetworkChanged({required bool unmetered}) =>
      instance.onNetworkChanged(unmetered: unmetered);

  static Future<void> onAuthorizationRevoked({
    PartnerLinkCredential? credential,
  }) => instance.onAuthorizationRevoked(credential: credential);

  /// 测试替换实例；传空恢复生产装配。
  static void useForTest([PartnerWorkWarmup? warmup]) => _instance = warmup;
}
