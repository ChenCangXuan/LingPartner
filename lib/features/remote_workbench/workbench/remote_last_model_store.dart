/// 按电脑记住「上次选用的模型」，供新建会话延续。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../remote/remote_storage_scope.dart';

/// 本机持久化每个身份最近一次选用或确认的模型（供应商 / 模型 / 思考档）。
///
/// 只存模型标识，不存任何会话内容。平台存储不可用时（例如纯逻辑单测没有注册
/// 插件）静默退回内存：不抛异常、不打断界面，同一进程内仍能延续。
///
/// ## 两条纪律
///
/// 1. **写前先读**：每次写盘都先读一遍盘上的整表再合并自己这一条。修前直接拿
///    内存副本整表覆盖，别的身份（另一台电脑、另一个账号）刚写下的记录会被
///    这次写入悄悄抹掉。
/// 2. **临时身份不落盘**：未登录或已断开时作用域是临时值（带
///    `kRemoteTemporaryHostPrefix` 前缀），只留在内存，避免一次临时登录把模型
///    偏好写进持久数据。
class RemoteLastModelStore {
  RemoteLastModelStore({SharedPreferences? prefs}) : _injected = prefs;

  /// 全部身份共用的一个键，值是按身份作用域分账的 JSON 对象。
  static const String kKey = 'remote.workbench.lastModel.v1';

  final SharedPreferences? _injected;

  /// 内存副本：平台存储读不到时同进程内照样延续，也供同步读取。
  final Map<String, ModelSelection> _memory = <String, ModelSelection>{};

  /// 平台存储取过一次就拿不到时置位，之后不再反复尝试。
  bool _unavailable = false;
  SharedPreferences? _prefs;

  /// 串行化写入：并发的两次写盘各自「读-合并-写」会互相覆盖，排队后才稳。
  Future<void> _writeChain = Future<void>.value();

  /// 未落盘的增量；null 表示删除。只有这些键可以盖过磁盘的最新值。
  final Map<String, ModelSelection?> _pending = {};

  Future<SharedPreferences?> _resolvePrefs() async {
    if (_unavailable) return null;
    final SharedPreferences? cached = _prefs;
    if (cached != null) return cached;
    final SharedPreferences? injected = _injected;
    if (injected != null) {
      _prefs = injected;
      return injected;
    }
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      return prefs;
    } on Object {
      _unavailable = true;
      return null;
    }
  }

  /// 同步读内存里的记录；还没读过盘时为空。
  ModelSelection? peek(String hostId) => _memory[hostId.trim()];

  /// 读这个身份上次选用的模型。
  Future<ModelSelection?> read(String hostId) async {
    final String key = hostId.trim();
    if (key.isEmpty) return null;
    final ModelSelection? cached = _memory[key];
    if (cached != null) return cached;
    final Map<String, ModelSelection> all = await readAll();
    return all[key];
  }

  /// 读出全部记录并合入内存；除临时值和未落盘增量外，以盘为准。
  Future<Map<String, ModelSelection>> readAll() async {
    final SharedPreferences? prefs = await _resolvePrefs();
    if (prefs == null) {
      return Map<String, ModelSelection>.unmodifiable(_memory);
    }
    _mergeFromDisk(prefs);
    return Map<String, ModelSelection>.unmodifiable(_memory);
  }

  void _mergeFromDisk(SharedPreferences prefs) {
    final disk = <String, ModelSelection>{};
    try {
      final decoded = jsonDecode(prefs.getString(kKey) ?? '{}');
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final key = entry.key;
        if (key is! String ||
            key.trim().isEmpty ||
            isTemporaryRemoteScope(key)) {
          continue;
        }
        final selection = ModelSelection.fromJson(entry.value);
        if (selection != null) disk[key] = selection;
      }
    } on Object {
      return;
    }
    // 同一身份的本次修改不能被旧值覆盖，其他实例清过的身份也不能复活。
    bool clean(String key) =>
        !_pending.containsKey(key) && !isTemporaryRemoteScope(key);
    _memory.removeWhere((key, _) => clean(key) && !disk.containsKey(key));
    for (final entry in disk.entries) {
      if (clean(entry.key)) _memory[entry.key] = entry.value;
    }
  }

  /// 写入这个身份上次选用的模型；写盘失败也保留内存记录。
  Future<void> write(String hostId, ModelSelection selection) async {
    final String key = hostId.trim();
    if (key.isEmpty) return;
    _memory[key] = selection;
    if (isTemporaryRemoteScope(key)) return;
    _pending[key] = selection;
    await _persist();
  }

  /// 清掉这个身份的记录。
  Future<void> clear(String hostId) async {
    final String key = hostId.trim();
    if (key.isEmpty) return;
    _memory.remove(key);
    if (isTemporaryRemoteScope(key)) return;
    _pending[key] = null;
    await _persist();
  }

  /// 读盘、合并、整表写回；同一实例上的多次调用按调用顺序串行执行。
  Future<void> _persist() {
    final Future<void> next = _writeChain.then((_) => _persistOnce());
    _writeChain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _persistOnce() async {
    final SharedPreferences? prefs = await _resolvePrefs();
    if (prefs == null) return;
    // 先读盘再合并：别的身份刚写下的记录不能被这次整表覆盖抹掉。
    _mergeFromDisk(prefs);
    final writing = Map.of(_pending);
    try {
      final saved = await prefs.setString(
        kKey,
        jsonEncode(<String, Object?>{
          for (final entry in _memory.entries)
            if (!isTemporaryRemoteScope(entry.key))
              entry.key: entry.value.toJson(),
        }),
      );
      if (saved) {
        for (final entry in writing.entries) {
          if (identical(_pending[entry.key], entry.value)) {
            _pending.remove(entry.key);
          }
        }
      }
    } on Object {
      // 不抛出；内存与未保存增量均保留，下一次动作重试。
    }
  }
}
