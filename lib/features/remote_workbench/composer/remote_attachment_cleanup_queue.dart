/// 远控未发出附件的待清理队列（跨断网、跨重启）。
///
/// ## 为什么要有它
///
/// 从草稿里点掉一项，本意是「这一份不要了」。但真正删文件发生在电脑上，
/// 而那一刻电脑可能正忙、正断线，或者手机正好被系统杀掉。以前这种请求
/// 只发一次，发不出去就悄悄没了，电脑上留着一份用户以为已经删掉的材料。
///
/// 这里把「要删哪一项」先记在手机上，删成功才销账；下次连上同一台电脑时
/// 接着删。记录里带归属凭证（这次上传的标识与内容摘要），所以只会删掉
/// 确实属于这次草稿的那一份，不会碰到已发出的、原本就有的或同名的其它文件。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 一条待清理记录。
class RemoteAttachmentCleanupTask {
  const RemoteAttachmentCleanupTask({
    required this.hostId,
    required this.sessionId,
    required this.path,
    required this.ownerId,
    required this.sha256,
    required this.name,
    required this.createdAtMs,
    this.attempts = 0,
  });

  /// 哪台电脑上的东西：换一台电脑不能拿旧账去删。
  final String hostId;
  final String sessionId;

  /// 相对工作区的路径，形如 `.dsh-uploads/<会话桶>/<文件名>`。
  final String path;
  final String ownerId;
  final String sha256;

  /// 文件名，只用于给用户看的说明，不参与删除判断。
  final String name;
  final int createdAtMs;

  /// 已经试过几次。次数多到没必要再试时，队列会把它挪出待办并如实告知。
  final int attempts;

  RemoteAttachmentCleanupTask copyWith({int? attempts}) =>
      RemoteAttachmentCleanupTask(
        hostId: hostId,
        sessionId: sessionId,
        path: path,
        ownerId: ownerId,
        sha256: sha256,
        name: name,
        createdAtMs: createdAtMs,
        attempts: attempts ?? this.attempts,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'host': hostId,
    'session': sessionId,
    'path': path,
    'owner': ownerId,
    'sha': sha256,
    'name': name,
    'at': createdAtMs,
    'tries': attempts,
  };

  static RemoteAttachmentCleanupTask? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Map<String, Object?> map = raw.map(
      (Object? k, Object? v) => MapEntry(k.toString(), v),
    );
    String text(String key) {
      final Object? value = map[key];
      return value is String ? value : '';
    }

    final String hostId = text('host');
    final String sessionId = text('session');
    final String path = text('path');
    final String ownerId = text('owner');
    final String sha256 = text('sha');
    if (hostId.isEmpty ||
        sessionId.isEmpty ||
        path.isEmpty ||
        ownerId.isEmpty ||
        sha256.isEmpty) {
      return null;
    }
    final Object? at = map['at'];
    final Object? tries = map['tries'];
    return RemoteAttachmentCleanupTask(
      hostId: hostId,
      sessionId: sessionId,
      path: path,
      ownerId: ownerId,
      sha256: sha256,
      name: text('name'),
      createdAtMs: at is int ? at : 0,
      attempts: tries is int ? tries : 0,
    );
  }
}

/// 待清理队列的唯一真源：内存里是当前视图，盘上是它的最近快照。
///
/// 所有写操作都先改内存再落盘，落盘失败只影响「下次重启还记不记得」，
/// 不影响本次会话继续重试，因此不向上抛异常。
class RemoteAttachmentCleanupQueue {
  RemoteAttachmentCleanupQueue({this.prefs, this.prefsOverride});

  static const String storageKey = 'remote.attachmentCleanup.v1';

  /// 一条记录最多重试的次数：超过就认为电脑那边不会再给机会，
  /// 从待办里挪走并让用户知道，避免无限重试。
  static const int maxAttempts = 6;

  /// 直接注入的偏好存储（测试用），优先于 [prefsOverride]。
  final SharedPreferences? prefs;
  final SharedPreferences? prefsOverride;
  SharedPreferences? _prefs;
  final List<RemoteAttachmentCleanupTask> _tasks =
      <RemoteAttachmentCleanupTask>[];
  bool _loaded = false;

  /// 当前所有待清理项（只读视图）。
  List<RemoteAttachmentCleanupTask> get tasks =>
      List<RemoteAttachmentCleanupTask>.unmodifiable(_tasks);

  bool get isEmpty => _tasks.isEmpty;

  int get length => _tasks.length;

  Future<SharedPreferences> _resolvePrefs() async {
    final SharedPreferences? injected = prefs ?? prefsOverride ?? _prefs;
    if (injected != null) return injected;
    final SharedPreferences created = await SharedPreferences.getInstance();
    _prefs = created;
    return created;
  }

  /// 从盘上读回队列。可重复调用，只在第一次真正读盘。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final SharedPreferences prefs = await _resolvePrefs();
    final String? raw = prefs.getString(storageKey);
    if (raw == null || raw.isEmpty) return;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on Object {
      return;
    }
    if (decoded is! List) return;
    for (final Object? one in decoded) {
      final RemoteAttachmentCleanupTask? task =
          RemoteAttachmentCleanupTask.fromJson(one);
      if (task != null) _tasks.add(task);
    }
  }

  Future<void> _persist() async {
    final SharedPreferences prefs = await _resolvePrefs();
    final String raw = jsonEncode(
      _tasks.map((RemoteAttachmentCleanupTask t) => t.toJson()).toList(),
    );
    try {
      if (_tasks.isEmpty) {
        await prefs.remove(storageKey);
      } else {
        await prefs.setString(storageKey, raw);
      }
    } on Object {
      // 落盘失败不该挡住清理本身：这次仍然会试，最坏情况是重启后忘了这一条。
    }
  }

  /// 记下一条要清理的材料。同一个人同一路径只保留一条，避免重复删。
  Future<void> enqueue(RemoteAttachmentCleanupTask task) async {
    _tasks.removeWhere(
      (RemoteAttachmentCleanupTask t) =>
          t.hostId == task.hostId &&
          t.sessionId == task.sessionId &&
          t.path == task.path,
    );
    _tasks.add(task);
    await _persist();
  }

  /// 一项已经处理完（删掉了，或电脑明确说不用再试），从队列里销账。
  Future<void> settle({
    required String hostId,
    required String sessionId,
    required String path,
  }) async {
    final int before = _tasks.length;
    _tasks.removeWhere(
      (RemoteAttachmentCleanupTask t) =>
          t.hostId == hostId && t.sessionId == sessionId && t.path == path,
    );
    if (_tasks.length != before) await _persist();
  }

  /// 一次没删成但值得再试：把尝试次数加一。
  Future<void> noteAttempt({
    required String hostId,
    required String sessionId,
    required String path,
  }) async {
    bool changed = false;
    for (int i = 0; i < _tasks.length; i += 1) {
      final RemoteAttachmentCleanupTask t = _tasks[i];
      if (t.hostId == hostId && t.sessionId == sessionId && t.path == path) {
        _tasks[i] = t.copyWith(attempts: t.attempts + 1);
        changed = true;
        break;
      }
    }
    if (changed) await _persist();
  }

  /// 这台电脑上、这个会话里还欠着的清理项。
  List<RemoteAttachmentCleanupTask> pendingFor(
    String hostId, {
    String? sessionId,
  }) => _tasks
      .where(
        (RemoteAttachmentCleanupTask t) =>
            t.hostId == hostId &&
            (sessionId == null || t.sessionId == sessionId) &&
            t.attempts < maxAttempts,
      )
      .toList(growable: false);

  /// 已经放弃重试、需要如实告诉用户的项。
  List<RemoteAttachmentCleanupTask> exhaustedFor(String hostId) => _tasks
      .where(
        (RemoteAttachmentCleanupTask t) =>
            t.hostId == hostId && t.attempts >= maxAttempts,
      )
      .toList(growable: false);

  /// 某台电脑彻底解绑或换了身份时，把它名下的账一并清掉。
  Future<void> dropHost(String hostId) async {
    final int before = _tasks.length;
    _tasks.removeWhere(
      (RemoteAttachmentCleanupTask t) => t.hostId == hostId,
    );
    if (_tasks.length != before) await _persist();
  }
}
