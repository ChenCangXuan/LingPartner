/// 笔记题画封面的显式本机偏好。
///
/// 只保存「哪个范围里的哪条笔记选了哪张图」；不改正文、扩展字段或数据库。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/storage/note_cover_epoch.dart';
import '../../data/db/databases.dart';

/// 可供阅读封面选用的随包插图。键值沿用原始 SVG 文件名。
enum NoteCoverArt {
  lotusEgret('lotus-egret'),
  riverKite('river-kite'),
  willowPavilion('willow-pavilion'),
  returningBoat('returning-boat');

  const NoteCoverArt(this.wire);
  final String wire;

  static NoteCoverArt? fromWire(String? wire) {
    for (final NoteCoverArt value in values) {
      if (value.wire == wire) return value;
    }
    return null;
  }
}

/// 一条封面偏好的稳定归属范围。
@immutable
final class NoteCoverScope {
  const NoteCoverScope({
    required this.account,
    required this.persona,
    required this.store,
  });

  final String account;
  final String persona;
  final String store;

  bool get isValid =>
      _validPart(account) && _validPart(persona) && _validPart(store);

  static bool _validPart(String value) {
    final String trimmed = value.trim();
    return trimmed.length >= 2 &&
        trimmed.length <= 256 &&
        !trimmed.contains('\n') &&
        !trimmed.contains('\r');
  }

  @override
  bool operator ==(Object other) =>
      other is NoteCoverScope &&
      other.account == account &&
      other.persona == persona &&
      other.store == store;

  @override
  int get hashCode => Object.hash(account, persona, store);
}

/// 版本化图键的读写口。所有失败都按「没有封面」处理。
final class NoteCoverPreferences extends ChangeNotifier {
  NoteCoverPreferences({SharedPreferences? preferences})
    : _injected = preferences;

  static final NoteCoverPreferences shared = NoteCoverPreferences();

  /// 图键前缀；键本身是稳定身份的 SHA-256 摘要，不暴露笔记编号或资料路径。
  static const String keyPrefix = 'notes.cover.v1.';

  final SharedPreferences? _injected;
  Future<void> _writes = Future<void>.value();

  Future<SharedPreferences> _prefs() async =>
      _injected ?? await SharedPreferences.getInstance();

  static bool isEligibleNote(RecordV2Row note) =>
      note.id.trim().isNotEmpty &&
      note.typeKey == 'note' &&
      note.deletedAt == null;

  String _keyFor(NoteCoverScope scope, RecordV2Row note, String epoch) {
    final String digest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object>[
              'notes.cover.v1',
              epoch,
              scope.account.trim(),
              scope.persona.trim(),
              scope.store.trim(),
              note.id.trim(),
              note.typeKey,
              note.createdAt.toUtc().microsecondsSinceEpoch,
            ]),
          ),
        )
        .toString();
    return '$keyPrefix$digest';
  }

  /// 固定一次选择所依据的恢复代次；轮换中或轮换后返回 null。
  Future<String?> currentEpoch({int? expectedRevision}) async {
    final int revision = expectedRevision ?? noteCoverEpochRevision.value;
    if (!noteCoverEpochGuardCurrent(revision)) return null;
    try {
      final SharedPreferences prefs = await _prefs();
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String epoch = await readNoteCoverEpoch(preferences: prefs);
      return noteCoverEpochGuardCurrent(revision) ? epoch : null;
    } on Object {
      return null;
    }
  }

  /// 计算一条笔记当前恢复代次下的版本化图键；不可用时返回 null。
  @visibleForTesting
  Future<String?> bindingKey({
    required NoteCoverScope scope,
    required RecordV2Row note,
  }) async {
    if (!scope.isValid || !isEligibleNote(note)) return null;
    try {
      final int revision = noteCoverEpochRevision.value;
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final SharedPreferences prefs = await _prefs();
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String epoch = await readNoteCoverEpoch(preferences: prefs);
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      return _keyFor(scope, note, epoch);
    } on Object {
      return null;
    }
  }

  Future<void> _restoreCache(
    SharedPreferences prefs,
    String key,
    String? previous,
  ) async {
    try {
      if (previous == null) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, previous);
      }
    } on Object {
      // 平台写调用已先改内存缓存；这里尽力恢复当前进程的读值。
    }
  }

  Future<void> _removeIfOwned(
    SharedPreferences prefs,
    String key,
    String expected,
  ) async {
    try {
      if ((prefs.getString(key) ?? '').trim() == expected) {
        await prefs.remove(key);
      }
    } on Object {
      // 过期写回只清理自己仍持有的值，清不掉也不会进入新代次。
    }
  }

  /// 读取当前范围与笔记的封面；未知键、未知图名或读失败都给普通正文。
  Future<NoteCoverArt?> read({
    required NoteCoverScope? scope,
    required RecordV2Row note,
  }) async {
    final NoteCoverScope? resolved = scope;
    if (resolved == null || !resolved.isValid || !isEligibleNote(note)) {
      return null;
    }
    try {
      final int revision = noteCoverEpochRevision.value;
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final SharedPreferences prefs = await _prefs();
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String epoch = await readNoteCoverEpoch(preferences: prefs);
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String key = _keyFor(resolved, note, epoch);
      final NoteCoverArt? art = NoteCoverArt.fromWire(prefs.getString(key));
      return noteCoverEpochGuardCurrent(revision) ? art : null;
    } on Object {
      return null;
    }
  }

  /// 选定或移除封面。`art == null` 表示移除。
  Future<bool> write({
    required NoteCoverScope? scope,
    required RecordV2Row note,
    required NoteCoverArt? art,
    String? expectedEpoch,
    int? expectedRevision,
    bool Function()? stillValid,
  }) {
    final Future<bool> result = _writes.then(
      (_) => _writeOnce(
        scope: scope,
        note: note,
        art: art,
        expectedEpoch: expectedEpoch,
        expectedRevision: expectedRevision,
        stillValid: stillValid,
      ),
    );
    _writes = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<bool> _writeOnce({
    required NoteCoverScope? scope,
    required RecordV2Row note,
    required NoteCoverArt? art,
    String? expectedEpoch,
    int? expectedRevision,
    bool Function()? stillValid,
  }) async {
    final NoteCoverScope? resolved = scope;
    if (resolved == null || !resolved.isValid || !isEligibleNote(note)) {
      return false;
    }
    final int revision = expectedRevision ?? noteCoverEpochRevision.value;
    bool valid() =>
        noteCoverEpochGuardCurrent(revision) && (stillValid?.call() ?? true);
    if (!valid()) return false;
    try {
      final SharedPreferences prefs = await _prefs();
      if (!valid()) return false;
      final String epoch;
      if (expectedEpoch != null) {
        final String current = await readNoteCoverEpoch(preferences: prefs);
        if (current != expectedEpoch) return false;
        epoch = expectedEpoch;
      } else {
        epoch = await readNoteCoverEpoch(preferences: prefs);
      }
      if (!valid()) return false;
      final String key = _keyFor(resolved, note, epoch);
      if (art == null) {
        final String? previous = prefs.getString(key);
        final bool removed;
        try {
          removed = await prefs.remove(key);
        } on Object {
          await _restoreCache(prefs, key, previous);
          return false;
        }
        if (!removed || prefs.containsKey(key)) {
          await _restoreCache(prefs, key, previous);
          return false;
        }
        if (!valid()) return false;
        notifyListeners();
        return true;
      }
      final String? previous = prefs.getString(key);
      final bool wrote;
      try {
        wrote = await prefs.setString(key, art.wire);
      } on Object {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      if (!wrote) {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      final bool confirmed = (prefs.getString(key) ?? '').trim() == art.wire;
      if (!valid()) {
        await _removeIfOwned(prefs, key, art.wire);
        return false;
      }
      if (!confirmed) return false;
      notifyListeners();
      return true;
    } on Object {
      return false;
    }
  }
}
