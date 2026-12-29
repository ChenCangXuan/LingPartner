/// 日程题画的显式本机偏好。
///
/// 只保存当前账号、伙伴、资料库与日程稳定身份对应的题画；不读写标题、
/// 正文、时间或任务表，也不改变数据库结构。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/storage/note_cover_epoch.dart';
import '../../data/db/databases.dart';

/// 日程详情可选的四幅随包题画，键值沿用原始 SVG 文件名。
enum ScheduleArt {
  riversideTram('riverside-tram'),
  returningBoat('returning-boat'),
  willowPavilion('willow-pavilion'),
  riverKite('river-kite');

  const ScheduleArt(this.wire);
  final String wire;

  static ScheduleArt? fromWire(String? wire) {
    for (final ScheduleArt value in values) {
      if (value.wire == wire) return value;
    }
    return null;
  }
}

/// 一条题画偏好所属的账号、伙伴与资料库范围。
@immutable
final class ScheduleArtScope {
  const ScheduleArtScope({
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
      other is ScheduleArtScope &&
      other.account == account &&
      other.persona == persona &&
      other.store == store;

  @override
  int get hashCode => Object.hash(account, persona, store);
}

/// 版本化图键的本机读写口；任何失败均按「未选择题画」处理。
final class ScheduleArtPreferences extends ChangeNotifier {
  ScheduleArtPreferences({SharedPreferences? preferences})
    : _injected = preferences;

  static final ScheduleArtPreferences shared = ScheduleArtPreferences();

  /// 键为稳定身份的摘要，不暴露日程编号、标题或资料路径。
  static const String keyPrefix = 'schedule.art.v1.';

  final SharedPreferences? _injected;
  Future<void> _writes = Future<void>.value();

  Future<SharedPreferences> _prefs() async =>
      _injected ?? await SharedPreferences.getInstance();

  static bool isEligibleTask(TaskRow task) =>
      task.id > 0 &&
      task.source != 'seed' &&
      task.deletedAt == null &&
      task.plannedStart != null;

  String _keyFor(ScheduleArtScope scope, TaskRow task, String epoch) {
    final String digest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object>[
              'schedule.art.v1',
              epoch,
              scope.account.trim(),
              scope.persona.trim(),
              scope.store.trim(),
              task.id,
              task.createdAt.toUtc().microsecondsSinceEpoch,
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

  /// 计算当前恢复代次下的版本化图键；用于核对绑定范围。
  @visibleForTesting
  Future<String?> bindingKey({
    required ScheduleArtScope scope,
    required TaskRow task,
  }) async {
    if (!scope.isValid || !isEligibleTask(task)) return null;
    try {
      final int revision = noteCoverEpochRevision.value;
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final SharedPreferences prefs = await _prefs();
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String epoch = await readNoteCoverEpoch(preferences: prefs);
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      return _keyFor(scope, task, epoch);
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
      // 平台写已先改内存缓存；尽力恢复当前进程的读值。
    }
  }

  Future<bool> _asyncValid(FutureOr<bool> Function()? check) async {
    if (check == null) return true;
    try {
      return await check();
    } on Object {
      return false;
    }
  }

  /// 读取当前范围与日程的题画；未知图名或读失败均返回 null。
  Future<ScheduleArt?> read({
    required ScheduleArtScope? scope,
    required TaskRow task,
  }) async {
    final ScheduleArtScope? resolved = scope;
    if (resolved == null || !resolved.isValid || !isEligibleTask(task)) {
      return null;
    }
    try {
      final int revision = noteCoverEpochRevision.value;
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final SharedPreferences prefs = await _prefs();
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String epoch = await readNoteCoverEpoch(preferences: prefs);
      if (!noteCoverEpochGuardCurrent(revision)) return null;
      final String key = _keyFor(resolved, task, epoch);
      final ScheduleArt? art = ScheduleArt.fromWire(prefs.getString(key));
      return noteCoverEpochGuardCurrent(revision) ? art : null;
    } on Object {
      return null;
    }
  }

  /// 选定或移除题画。`art == null` 表示移除。
  Future<bool> write({
    required ScheduleArtScope? scope,
    required TaskRow task,
    required ScheduleArt? art,
    String? expectedEpoch,
    int? expectedRevision,
    bool Function()? stillValid,
    FutureOr<bool> Function()? stillValidAsync,
  }) {
    final Future<bool> result = _writes.then(
      (_) => _writeOnce(
        scope: scope,
        task: task,
        art: art,
        expectedEpoch: expectedEpoch,
        expectedRevision: expectedRevision,
        stillValid: stillValid,
        stillValidAsync: stillValidAsync,
      ),
    );
    _writes = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<bool> _writeOnce({
    required ScheduleArtScope? scope,
    required TaskRow task,
    required ScheduleArt? art,
    String? expectedEpoch,
    int? expectedRevision,
    bool Function()? stillValid,
    FutureOr<bool> Function()? stillValidAsync,
  }) async {
    final ScheduleArtScope? resolved = scope;
    if (resolved == null || !resolved.isValid || !isEligibleTask(task)) {
      return false;
    }
    SharedPreferences? prefs;
    String? key;
    String? previous;
    final int revision = expectedRevision ?? noteCoverEpochRevision.value;
    bool valid() =>
        noteCoverEpochGuardCurrent(revision) && (stillValid?.call() ?? true);
    if (!valid()) return false;
    try {
      prefs = await _prefs();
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
      key = _keyFor(resolved, task, epoch);
      if (art == null) {
        previous = prefs.getString(key);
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
        if (!valid()) {
          await _restoreCache(prefs, key, previous);
          return false;
        }
        final bool asyncValid = await _asyncValid(stillValidAsync);
        if (!valid() || !asyncValid) {
          await _restoreCache(prefs, key, previous);
          return false;
        }
        notifyListeners();
        return true;
      }
      previous = prefs.getString(key);
      bool wrote = false;
      bool confirmed = false;
      try {
        wrote = await prefs.setString(key, art.wire);
        if (wrote) {
          confirmed = (prefs.getString(key) ?? '').trim() == art.wire;
        }
      } on Object {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      if (!wrote) {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      if (!valid()) {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      if (!confirmed) {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      final bool asyncValid = await _asyncValid(stillValidAsync);
      if (!valid()) {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      if (!asyncValid) {
        await _restoreCache(prefs, key, previous);
        return false;
      }
      notifyListeners();
      return true;
    } on Object {
      final SharedPreferences? restorePrefs = prefs;
      final String? restoreKey = key;
      if (stillValidAsync != null &&
          restorePrefs != null &&
          restoreKey != null) {
        await _restoreCache(restorePrefs, restoreKey, previous);
      }
      return false;
    }
  }
}
