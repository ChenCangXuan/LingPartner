/// 在运会话的「已读」轴：按任务维度持久化，与任务状态本身无关。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 单条会话的已读记录。
class PartnerSessionReadEntry {
  const PartnerSessionReadEntry({
    required this.status,
    required this.read,
    this.cleared = false,
  });

  /// 上次看到时的状态（`running` / `awaitingUser` / `failed` / `conclusionReady`）。
  final String status;

  /// 用户是否已看过。
  final bool read;

  /// 用户是否点过「清除已结束」：已读终态条目不再回到面板。
  ///
  /// 这一位只表达「面板里不再列它」，宿主侧数据与任务一条不动；状态一变
  /// （新报告 / 新交付）就由调用方连同已读一起重置。
  final bool cleared;

  PartnerSessionReadEntry copyWith({
    String? status,
    bool? read,
    bool? cleared,
  }) =>
      PartnerSessionReadEntry(
        status: status ?? this.status,
        read: read ?? this.read,
        cleared: cleared ?? this.cleared,
      );

  Map<String, Object?> toJson() =>
      <String, Object?>{'s': status, 'r': read, 'c': cleared};

  static PartnerSessionReadEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? s = raw['s'];
    final Object? r = raw['r'];
    if (s is! String || r is! bool) return null;
    // 老记录没有 `c` 位，按「没清除过」读，不推翻历史已读。
    return PartnerSessionReadEntry(
      status: s,
      read: r,
      cleared: raw['c'] == true,
    );
  }
}

/// 已读标记的存取口。
///
/// 已读只影响注意力：任务还在跑、还在阻塞都不变，变的是它不再占角标、不再
/// 占面板位置。状态发生变化时由调用方把对应会话重新标回未读。
class PartnerSessionReadStore {
  PartnerSessionReadStore({required this.personaKey});

  static const String _prefix = 'partner.session_read.v1.';

  final String personaKey;

  String get _key => '$_prefix$personaKey';

  Future<Map<String, PartnerSessionReadEntry>> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) {
      return <String, PartnerSessionReadEntry>{};
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, PartnerSessionReadEntry>{};
      final Map<String, PartnerSessionReadEntry> out =
          <String, PartnerSessionReadEntry>{};
      for (final MapEntry<Object?, Object?> e in decoded.entries) {
        final Object? key = e.key;
        if (key is! String) continue;
        final PartnerSessionReadEntry? entry =
            PartnerSessionReadEntry.fromJson(e.value);
        if (entry != null) out[key] = entry;
      }
      return out;
    } on FormatException {
      return <String, PartnerSessionReadEntry>{};
    }
  }

  Future<void> save(Map<String, PartnerSessionReadEntry> next) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(<String, Object?>{
        for (final MapEntry<String, PartnerSessionReadEntry> e in next.entries)
          e.key: e.value.toJson(),
      }),
    );
  }
}
