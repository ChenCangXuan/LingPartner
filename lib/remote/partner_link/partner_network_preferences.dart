import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

/// 手机的外出偏好。零表示不主动限速或限制并行请求；不改变网关、传输层安全边界。
class PartnerNetworkPreferences {
  PartnerNetworkPreferences({this.kibPerSecond = 0, this.concurrency = 0});

  static final current = PartnerNetworkPreferences();
  static const _speed = 'partner.travel.kib';
  static const _jobs = 'partner.travel.jobs';
  int kibPerSecond;
  int concurrency;
  int _revision = 0;
  final _clock = Stopwatch()..start();
  int _reservedUntil = 0;

  Future<void> load() async {
    final version = _revision;
    try {
      final store = await SharedPreferences.getInstance();
      if (version != _revision) return;
      kibPerSecond = store.getInt(_speed) ?? 0;
      concurrency = store.getInt(_jobs) ?? 0;
    } on Object {
      // 偏好不可用不应阻断设备握手。
    }
  }

  Future<bool> save({required int speed, required int jobs}) async {
    if (speed < 0 || jobs < 0) return false;
    ++_revision;
    try {
      final store = await SharedPreferences.getInstance();
      if (!await store.setInt(_speed, speed)) return false;
      if (!await store.setInt(_jobs, jobs)) {
        await store.setInt(_speed, kibPerSecond);
        return false;
      }
      kibPerSecond = speed;
      concurrency = jobs;
      _reservedUntil = 0;
      return true;
    } on Object {
      return false;
    }
  }

  // 只给大块内容匀速。心跳、握手和回执不能排在文件后面。
  Future<void>? pace(int size) {
    final rate = kibPerSecond;
    if (rate <= 0 || size < 1024) return null;
    final now = _clock.elapsedMicroseconds;
    final start = _reservedUntil > now ? _reservedUntil : now;
    _reservedUntil =
        start + (size * Duration.microsecondsPerSecond / (rate * 1024)).ceil();
    return Future<void>.delayed(Duration(microseconds: _reservedUntil - now));
  }
}
