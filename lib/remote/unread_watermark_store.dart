/// 电脑端未读水位存储（v1.7-W2，契约依据任务书 §3 / §4.5.2）。
///
/// 只存每个电脑最后一次已见序号与写入时刻，不存消息正文，也不在这里计算未读条数。
/// 未读判定仍由会话摘要与水位比较得出，本文件负责的只是持久化那一层。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class UnreadWatermarkStore {
  UnreadWatermarkStore({SharedPreferences? prefs}) : _injected = prefs;

  static const String kKey = 'remote.unread.watermark.v1';
  static const String _seenAtKey = 'remote.unread.watermark.seenAt.v1';

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  Future<Map<String, int>> _readMap(String key) async {
    final SharedPreferences prefs = await _prefs;
    final String? raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return <String, int>{};
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return <String, int>{};
      return <String, int>{
        for (final MapEntry<String, dynamic> entry in decoded.entries)
          if (entry.value is int) entry.key: entry.value as int,
      };
    } catch (_) {
      return <String, int>{};
    }
  }

  /// 读取指定电脑的已见序号；从未写过则返回 null。
  Future<int?> read(String hostId) async {
    if (hostId.isEmpty) return null;
    final Map<String, int> values = await _readMap(kKey);
    return values[hostId];
  }

  /// 写入已见序号，同时记录写入时刻。非法输入直接忽略。
  Future<void> write(String hostId, int lastSeenSeq) async {
    if (hostId.isEmpty || lastSeenSeq < 0) return;
    final SharedPreferences prefs = await _prefs;
    final Map<String, int> values = await _readMap(kKey);
    values[hostId] = lastSeenSeq;
    final Map<String, int> seenAt = await _readMap(_seenAtKey);
    seenAt[hostId] = DateTime.now().millisecondsSinceEpoch;
    await prefs.setString(kKey, jsonEncode(values));
    await prefs.setString(_seenAtKey, jsonEncode(seenAt));
  }

  /// 清除指定电脑的水位与写入时刻。
  Future<void> clear(String hostId) async {
    if (hostId.isEmpty) return;
    final SharedPreferences prefs = await _prefs;
    final Map<String, int> values = await _readMap(kKey);
    values.remove(hostId);
    final Map<String, int> seenAt = await _readMap(_seenAtKey);
    seenAt.remove(hostId);
    await prefs.setString(kKey, jsonEncode(values));
    await prefs.setString(_seenAtKey, jsonEncode(seenAt));
  }

  /// 读取写入该电脑水位的时刻。
  Future<DateTime?> readSeenAt(String hostId) async {
    if (hostId.isEmpty) return null;
    final Map<String, int> seenAt = await _readMap(_seenAtKey);
    final int? milliseconds = seenAt[hostId];
    if (milliseconds == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(milliseconds);
  }

  /// 读取全部电脑的水位快照。
  Future<Map<String, int>> readAll() => _readMap(kKey);
}
