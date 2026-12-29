/// 笔记题画封面的本机恢复代次。
///
/// 备份恢复会替换四套 SQLite 库，但不会覆盖应用偏好。每次成功恢复后轮换
/// 这个代次，并独立更新资料目录里的恢复标记，使恢复前保存的封面偏好保留在
/// 盘上却不再命中当前笔记数据。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// 恢复代次所在的私有偏好键。
const String kNoteCoverEpochPrefKey = 'notes.cover.epoch.v1';

/// 恢复成功时和偏好独立落盘的小标记，供资料范围隔离旧封面键。
const String kNoteCoverRecoveryMarkerFileName = '.note-cover-restore.v1';

/// 恢复后通知当前打开的阅读页与列表重新核对封面。
final ValueNotifier<int> noteCoverEpochRevision = ValueNotifier<int>(0);

String? _memoryEpoch;
bool _rotationInProgress = false;
bool _rotationBlocked = false;

bool _validEpoch(String value) =>
    value.isNotEmpty &&
    value.length <= 96 &&
    RegExp(r'^[a-z0-9-]+$').hasMatch(value);

/// 供资料范围摘要读取的恢复标记；不存在时保持旧键兼容，损坏或读失败时关闭。
String noteCoverRecoveryMarker(String filesDir) {
  final String root = filesDir.trim();
  if (root.isEmpty) return '';
  final File marker = File(p.join(root, kNoteCoverRecoveryMarkerFileName));
  try {
    if (!marker.existsSync()) return '';
    final String value = marker.readAsStringSync().trim();
    return _validEpoch(value) ? 'v1:$value' : 'v1:invalid';
  } on Object {
    return 'v1:unavailable';
  }
}

Future<bool> _writeNoteCoverRecoveryMarker(
  String? filesDir,
  String value,
) async {
  final String root = (filesDir ?? '').trim();
  if (root.isEmpty) return false;
  try {
    final Directory directory = Directory(root);
    if (!directory.existsSync()) directory.createSync(recursive: true);
    await File(
      p.join(root, kNoteCoverRecoveryMarkerFileName),
    ).writeAsString(value, flush: true);
    return true;
  } on Object {
    return false;
  }
}

Future<void> _restoreCachedString(
  SharedPreferences preferences,
  String key,
  String? previous,
) async {
  try {
    if (previous == null) {
      await preferences.remove(key);
    } else {
      await preferences.setString(key, previous);
    }
  } on Object {
    // 平台缓存已由上一次写调用改动；这里只尽力恢复当前进程的读值。
  }
}

/// 当前代次仍可用于读写，且没有恢复轮换正在进行或持久化失败。
bool noteCoverEpochGuardCurrent(int revision) =>
    !_rotationBlocked &&
    !_rotationInProgress &&
    revision == noteCoverEpochRevision.value;

/// 读取当前恢复代次；首次使用时创建并回读确认。
Future<String> readNoteCoverEpoch({SharedPreferences? preferences}) async {
  if (_rotationInProgress || _rotationBlocked) {
    throw StateError('note cover epoch unavailable');
  }
  final SharedPreferences prefs =
      preferences ?? await SharedPreferences.getInstance();
  final String saved = (prefs.getString(kNoteCoverEpochPrefKey) ?? '').trim();
  if (_validEpoch(saved)) {
    _memoryEpoch = saved;
    return saved;
  }
  final String next = _memoryEpoch ?? const Uuid().v4();
  final bool wrote;
  try {
    wrote = await prefs.setString(kNoteCoverEpochPrefKey, next);
  } on Object {
    await _restoreCachedString(
      prefs,
      kNoteCoverEpochPrefKey,
      saved.isEmpty ? null : saved,
    );
    throw StateError('note cover epoch unavailable');
  }
  if (!wrote ||
      (prefs.getString(kNoteCoverEpochPrefKey) ?? '').trim() != next) {
    if (!wrote) {
      await _restoreCachedString(
        prefs,
        kNoteCoverEpochPrefKey,
        saved.isEmpty ? null : saved,
      );
    }
    throw StateError('note cover epoch unavailable');
  }
  _memoryEpoch = next;
  return next;
}

/// 备份恢复完成后轮换代次；不把偏好写入失败伪装成数据恢复失败。
Future<bool> rotateNoteCoverEpochAfterRestore({
  SharedPreferences? preferences,
  String? filesDir,
}) async {
  final String next = const Uuid().v4();
  final String recovery = const Uuid().v4();
  _rotationInProgress = true;
  _rotationBlocked = false;
  noteCoverEpochRevision.value += 1;
  bool preferenceSaved = false;
  bool markerSaved = false;
  String? previous;
  try {
    SharedPreferences? prefs;
    try {
      prefs = preferences ?? await SharedPreferences.getInstance();
      previous = prefs.getString(kNoteCoverEpochPrefKey);
      final bool wrote = await prefs.setString(kNoteCoverEpochPrefKey, next);
      preferenceSaved =
          wrote &&
          (prefs.getString(kNoteCoverEpochPrefKey) ?? '').trim() == next;
      if (!wrote) {
        await _restoreCachedString(prefs, kNoteCoverEpochPrefKey, previous);
      }
    } on Object {
      preferenceSaved = false;
      if (prefs != null) {
        await _restoreCachedString(prefs, kNoteCoverEpochPrefKey, previous);
      }
    }
    markerSaved = await _writeNoteCoverRecoveryMarker(filesDir, recovery);
    if (!preferenceSaved && !markerSaved) {
      _rotationBlocked = true;
      _memoryEpoch = null;
    } else if (!preferenceSaved) {
      _memoryEpoch = previous != null && _validEpoch(previous)
          ? previous
          : null;
    } else {
      _memoryEpoch = next;
    }
    return preferenceSaved;
  } on Object {
    _rotationBlocked = true;
    _memoryEpoch = null;
    return false;
  } finally {
    _rotationInProgress = false;
  }
}

/// 仅测试用来模拟进程冷启。
@visibleForTesting
void resetNoteCoverEpochForTesting() {
  _memoryEpoch = null;
  _rotationInProgress = false;
  _rotationBlocked = false;
}
