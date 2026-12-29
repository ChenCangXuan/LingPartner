/// 远控输入框的全局草稿库（方案 2134 §2.2）。
///
/// ## 修的是什么
///
/// 修前草稿挂在页面级协作者上（`RemoteWorkbenchComposerCoordinator._drafts`），
/// 页面一 dispose 就整份没了：退出远控页再回来，写了一半的方案、长报告、
/// 已挂好的附件全部清空。用户丢掉的不只是文字，还有重新组织思路的时间。
///
/// ## 四件事
///
/// 1. **按 (hostId, sessionId) 复合键隔离**：hostId 在真实链路上是
///    `RemoteSessionPort.storageScope`，由服务器、账号、设备与主机派生，所以换
///    电脑、换账号、换服务器时同名会话的草稿都不会串台；新建会话草稿态用
///    `kRemoteNewSessionDraftKey` 占一个键，建出真实会话后整份迁过去。
/// 2. **临时身份只进内存**：没登录、或链路已断开时作用域是临时值，键带
///    `kRemoteTemporaryHostPrefix` 前缀。这类草稿留在内存里照常可用，但绝不
///    写盘，避免把一次临时登录的正文留在偏好文件里。
/// 3. **升级不丢旧草稿**：上一版键（`kRemoteComposerDraftLegacyStorageKey`）
///    原样保留，读进「可找回」列表，不自动灌回输入框；超出容量被挤出去的草稿
///    同样进「可找回」，不再静默删除。只有本人确认后才放回输入框，且不发送、
///    不重挂附件。
/// 4. **内存实时、磁盘防抖**：打字期间只动内存（切会话、退页再进零延迟恢复），
///    落盘走 500ms 合批；退页与切后台时把脏草稿立刻写下去。
///
/// ## 什么时候删
///
/// **只有两种情况删键**：消息真正发送成功，或用户把输入框清空（无文字且无附件）。
/// 发送失败一律原样留存——重试的成本远低于让用户重写一遍。
///
/// ## 附件只存路径
///
/// 图片的字节流不进偏好文件（几百 KB 的 base64 会把偏好文件撑爆，也把用户正文
/// 之外的像素留在盘上）。只存工作区文件路径这类元数据；冷启恢复时校验路径还在
/// 不在，失效的温和剔除，正文一个字都不动。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart' show PromptMode;
import 'package:shared_preferences/shared_preferences.dart';

import '../../../remote/remote_storage_scope.dart';
import '../remote_composer_parts.dart';

/// 草稿库在偏好文件里的键（当前格式）。
const String kRemoteComposerDraftStorageKey = 'remote.composerDrafts.v2';

/// 上一版草稿库的键：只读、原样保留，给「找回旧草稿」用。
const String kRemoteComposerDraftLegacyStorageKey = 'remote.composerDrafts.v1';

/// 最多同时保留多少个会话的未发草稿（按最近编辑时间淘汰）。
const int kRemoteComposerDraftMaxSessions = 16;

/// 「可找回」列表最多留多少条，防止长期使用无限膨胀。
const int kRemoteComposerDraftMaxRecoverable = 40;

/// 磁盘写入的防抖窗口。
const Duration kRemoteComposerDraftFlushDebounce = Duration(milliseconds: 500);

/// 一条可找回的草稿：升级前留下的旧记录，或超出容量被挤出去的。
///
/// [parked] 为 true 表示它来自当前格式、被容量挤出去的；false 表示它是升级前
/// 的旧记录。两者都只在这里等着本人确认，绝不自动回到输入框。
class RemoteRecoverableDraft {
  const RemoteRecoverableDraft({
    required this.hostId,
    required this.sessionId,
    required this.draft,
    required this.updatedAt,
    required this.parked,
  });

  /// 它原来属于哪个身份（服务器 + 账号 + 设备 + 主机派生出的作用域）。
  final String hostId;

  /// 它原来属于哪条会话。
  final String sessionId;

  final RemoteComposerDraft draft;
  final DateTime updatedAt;
  final bool parked;

  /// 列表里显示的一行正文预览。
  String get preview {
    final String text = draft.text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (text.isEmpty) return '（只有预设或附件，没有正文）';
    return text.length <= 80 ? text : '${text.substring(0, 80)}…';
  }
}

/// 一条落盘草稿（正文 + 预设 + 档位 + 附件路径元数据）。
class _StoredDraft {
  const _StoredDraft({
    required this.text,
    required this.updatedAt,
    this.agentPreset,
    this.mode = PromptMode.steer,
    this.attachments = const <_StoredAttachment>[],
  });

  final String text;
  final DateTime updatedAt;
  final String? agentPreset;
  final PromptMode mode;
  final List<_StoredAttachment> attachments;

  bool get isBlank =>
      text.trim().isEmpty &&
      attachments.isEmpty &&
      (agentPreset == null || agentPreset!.trim().isEmpty);

  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'updatedAt': updatedAt.toIso8601String(),
    if (agentPreset != null && agentPreset!.isNotEmpty) 'preset': agentPreset,
    'mode': mode.name,
    'attachments': <Object?>[
      for (final _StoredAttachment a in attachments) a.toJson(),
    ],
  };

  static _StoredDraft? fromJson(Map<String, Object?> json) {
    final Object? rawText = json['text'];
    final Object? rawAt = json['updatedAt'];
    if (rawText is! String || rawAt is! String) return null;
    final DateTime? at = DateTime.tryParse(rawAt);
    if (at == null) return null;
    final Object? rawMode = json['mode'];
    final PromptMode mode = rawMode is String && rawMode == PromptMode.queue.name
        ? PromptMode.queue
        : PromptMode.steer;
    final Object? rawPreset = json['preset'];
    final List<_StoredAttachment> attachments = <_StoredAttachment>[];
    final Object? rawAttachments = json['attachments'];
    if (rawAttachments is List) {
      for (final Object? item in rawAttachments) {
        if (item is Map) {
          final _StoredAttachment? parsed = _StoredAttachment.fromJson(
            item.cast<String, Object?>(),
          );
          if (parsed != null) attachments.add(parsed);
        }
      }
    }
    return _StoredDraft(
      text: rawText,
      updatedAt: at,
      agentPreset: rawPreset is String ? rawPreset : null,
      mode: mode,
      attachments: attachments,
    );
  }
}

/// 一条附件草稿的落盘形态：只留路径与名字，不留字节。
class _StoredAttachment {
  const _StoredAttachment({required this.name, required this.path});

  final String name;
  final String path;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'path': path,
  };

  static _StoredAttachment? fromJson(Map<String, Object?> json) {
    final Object? name = json['name'];
    final Object? path = json['path'];
    if (name is! String || path is! String || path.trim().isEmpty) return null;
    return _StoredAttachment(name: name, path: path);
  }
}

/// 内存里的一条草稿：整份 [RemoteComposerDraft] 原样留着。
///
/// 上传中的附件还没有 `workspacePath`、图片只有字节没有路径，落盘形态装不下它们；
/// 但在本次进程内它们是真实存在的草稿内容，切会话、退页再进都必须原样回来。
/// 所以内存存整份，落盘时才按路径裁剪成 [_StoredDraft]。
class _Entry {
  _Entry({required this.draft, required this.updatedAt});

  RemoteComposerDraft draft;
  DateTime updatedAt;
}

/// 进程级草稿库：内存里是唯一真源，盘上是它的最近快照。
class RemoteComposerDraftStore {
  RemoteComposerDraftStore({
    SharedPreferences? prefs,
    DateTime Function()? clock,
    Duration debounce = kRemoteComposerDraftFlushDebounce,
    bool Function(String path)? fileExists,
    void Function(Duration delay, void Function() onFlush)? flushScheduler,
  }) : _injected = prefs,
       _clock = clock ?? DateTime.now,
       _flushDebounce = debounce,
       _fileExists = fileExists ?? _defaultFileExists,
       _scheduler = flushScheduler;

  /// 进程级单例：远控页反复进出都读同一份，页面销毁不影响它。
  static final RemoteComposerDraftStore shared = RemoteComposerDraftStore();

  /// 测试隔离：换一份干净的实例（不改动已落盘的数据）。
  static void resetSharedForTesting() {
    shared._entries.clear();
    shared._recoverable.clear();
    shared._dismissedLegacy.clear();
    shared._loaded = false;
    shared._loadTask = null;
    shared._flushTimer?.cancel();
    shared._flushTimer = null;
    shared._dirty = false;
  }

  final SharedPreferences? _injected;
  final DateTime Function() _clock;
  final Duration _flushDebounce;
  final bool Function(String path) _fileExists;

  /// 排期函数：生产不传（走真 Timer），单测注入以便把 500ms 捏在手里。
  final void Function(Duration delay, void Function() onFlush)? _scheduler;

  /// 复合键 -> 草稿。键形如 `hostId\u0000sessionId`。
  final Map<String, _Entry> _entries = <String, _Entry>{};

  /// 可找回列表：升级前的旧记录 + 被容量挤出去的草稿，按最近编辑时间倒序。
  final List<RemoteRecoverableDraft> _recoverable = <RemoteRecoverableDraft>[];

  /// 本人明确丢弃过的旧记录（`host\u0000sid`）。
  ///
  /// 上一版那份数据在盘上原样不动，丢弃只记在一边，下次启动才不会再冒出来。
  final Set<String> _dismissedLegacy = <String>{};

  bool _loaded = false;
  Future<void>? _loadTask;
  Timer? _flushTimer;
  bool _dirty = false;

  /// 当前缓存着多少条草稿（诊断与单测用）。
  int get cachedCount => _entries.length;

  /// 可找回的草稿条数。
  int get recoverableCount => _recoverable.length;

  /// 可找回的草稿（最近编辑在前）。要放回输入框请走 [restoreRecoverable]。
  List<RemoteRecoverableDraft> get recoverable =>
      List<RemoteRecoverableDraft>.unmodifiable(_recoverable);

  /// 盘上还有没有没写下去的改动（单测用来验防抖）。
  bool get hasPendingWrite => _dirty;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读一次盘（幂等：并发调用共用同一次读取）。
  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loadTask ??= _load();
  }

  Future<void> _load() async {
    try {
      final SharedPreferences prefs = await _prefs;
      _readCurrent(prefs);
      _readLegacy(prefs);
      _sortRecoverable();
    } catch (_) {
      // 盘上那份坏了就当没存过：草稿是便利，不是业务事实，坏掉不该拖垮远控页。
      _entries.clear();
      _recoverable.clear();
    } finally {
      _loaded = true;
      _loadTask = null;
    }
  }

  /// 读当前格式：正在用的草稿，外加「被容量挤出去」的那批。
  void _readCurrent(SharedPreferences prefs) {
    final Object? raw = prefs.get(kRemoteComposerDraftStorageKey);
    if (raw is! String || raw.isEmpty) return;
    final Object? decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    final Object? dismissed = decoded['dismissedLegacy'];
    if (dismissed is List) {
      for (final Object? item in dismissed) {
        if (item is String && item.trim().isNotEmpty) {
          _dismissedLegacy.add(item.trim());
        }
      }
    }
    _readEntries(decoded['entries'], parked: false, legacy: false);
    _readEntries(decoded['parked'], parked: true, legacy: false);
  }

  void _readEntries(
    Object? raw, {
    required bool parked,
    required bool legacy,
  }) {
    if (raw is! List) return;
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Map<String, Object?> json = item.cast<String, Object?>();
      final Object? host = json['host'];
      final Object? sid = json['sid'];
      if (host is! String || sid is! String) continue;
      if (host.trim().isEmpty || sid.trim().isEmpty) continue;
      final _StoredDraft? parsed = _StoredDraft.fromJson(json);
      if (parsed == null) continue;
      final _StoredDraft draft = _pruneMissingAttachments(parsed);
      if (draft.isBlank) continue;
      // 本人已经丢弃过的旧记录不再出现，也不再打扰。
      if (legacy && _dismissedLegacy.contains(_keyOf(host, sid))) continue;
      if (parked || legacy) {
        // 上一版记录 parked 传 false：界面上要区分「升级前留下的」与
        // 「草稿位不够被挤出去的」两种来源。
        _pushRecoverable(
          hostId: host,
          sessionId: sid,
          draft: draft,
          parked: parked,
        );
        continue;
      }
      _entries[_keyOf(host, sid)] = _Entry(
        draft: _draftOfStored(draft),
        updatedAt: draft.updatedAt,
      );
    }
  }

  /// 读上一版格式：只进「可找回」，绝不回填输入框，也不改写盘上那份。
  void _readLegacy(SharedPreferences prefs) {
    final Object? raw = prefs.get(kRemoteComposerDraftLegacyStorageKey);
    if (raw is! String || raw.isEmpty) return;
    final Object? decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    _readEntries(decoded['entries'], parked: false, legacy: true);
  }

  void _pushRecoverable({
    required String hostId,
    required String sessionId,
    required _StoredDraft draft,
    required bool parked,
  }) {
    if (draft.isBlank) return;
    final String host = hostId.trim();
    final String sid = sessionId.trim();
    if (host.isEmpty || sid.isEmpty) return;
    _recoverable.removeWhere(
      (RemoteRecoverableDraft e) =>
          e.hostId == host && e.sessionId == sid && e.parked == parked,
    );
    _recoverable.add(
      RemoteRecoverableDraft(
        hostId: host,
        sessionId: sid,
        draft: _draftOfStored(draft),
        updatedAt: draft.updatedAt,
        parked: parked,
      ),
    );
    if (_recoverable.length > kRemoteComposerDraftMaxRecoverable) {
      _sortRecoverable();
      _recoverable.removeRange(
        kRemoteComposerDraftMaxRecoverable,
        _recoverable.length,
      );
    }
  }

  void _sortRecoverable() {
    _recoverable.sort(
      (RemoteRecoverableDraft a, RemoteRecoverableDraft b) =>
          b.updatedAt.compareTo(a.updatedAt),
    );
  }

  /// 取一条草稿。没有就返回空草稿（调用方不必判空）。
  RemoteComposerDraft read(String hostId, String sessionId) {
    final _Entry? entry = _entries[_keyOf(hostId, sessionId)];
    if (entry == null) return RemoteComposerDraft.empty;
    return entry.draft;
  }

  /// 这条会话有没有未发草稿。
  bool has(String hostId, String sessionId) =>
      _entries.containsKey(_keyOf(hostId, sessionId));

  /// 这个身份上有草稿的会话 id（按最近编辑时间倒序）。
  ///
  /// 给「附件终态回写要找回是哪条会话挂的」用：上传是异步的，回包时用户
  /// 可能已经切到新建会话草稿态，只能按附件 id 反查。
  List<String> sessionIdsOf(String hostId) {
    final String prefix = '${hostId.trim()}\u0000';
    final List<String> keys = <String>[
      for (final String key in _entries.keys)
        if (key.startsWith(prefix)) key,
    ]..sort((String a, String b) {
        final DateTime left = _entries[a]!.updatedAt;
        final DateTime right = _entries[b]!.updatedAt;
        return right.compareTo(left);
      });
    return <String>[for (final String key in keys) _sessionOf(key)];
  }

  /// 写入（或更新）一条草稿：只动内存，磁盘等防抖。
  ///
  /// 空草稿（无文字且无附件）等价于「用户手动清空了输入框」，直接删键。
  /// 临时身份（[isTemporaryRemoteScope]）的草稿只留内存，不标脏、不落盘。
  void write(String hostId, String sessionId, RemoteComposerDraft draft) {
    final String key = _keyOf(hostId, sessionId);
    final bool temporary = _isTemporaryKey(key);
    final bool hasPreset =
        draft.agentPreset != null && draft.agentPreset!.trim().isNotEmpty;
    if (draft.isEmpty && !hasPreset) {
      if (_entries.remove(key) != null && !temporary) _markDirty();
      return;
    }
    _entries[key] = _Entry(draft: draft, updatedAt: _clock());
    _pruneToCapacity();
    if (!temporary) _markDirty();
  }

  /// 页面销毁时叫停挂起的防抖定时器，把脏草稿立刻写下去。
  ///
  /// 库是进程级单例，定时器不随页面走：退页后还留着一个 500ms 定时器，
  /// 既会拖住测试的定时器断言，也让「退页立刻落盘」变成「退页后再等半秒」。
  Future<void> flushAndStop() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    await flush();
  }

  /// 删掉一条草稿（只在发送成功或用户清空时调用）。
  void remove(String hostId, String sessionId) {
    final String key = _keyOf(hostId, sessionId);
    if (_entries.remove(key) != null && !_isTemporaryKey(key)) _markDirty();
  }

  /// 把一条「可找回」的草稿放回输入框所在的会话。
  ///
  /// [intoHostId] 是当前身份，默认放回它原来的身份。目标会话已经有草稿时
  /// **不动它**并返回 false——用户此刻正在写的东西优先，覆盖是不可逆的损失。
  /// 成功时只写内存，等用户自己决定发送还是继续改。
  bool restoreRecoverable(RemoteRecoverableDraft item, {String? intoHostId}) {
    final String host = (intoHostId ?? item.hostId).trim();
    if (host.isEmpty) return false;
    final String key = _keyOf(host, item.sessionId);
    if (_entries.containsKey(key)) return false;
    _entries[key] = _Entry(draft: item.draft, updatedAt: _clock());
    _recoverable.removeWhere(
      (RemoteRecoverableDraft e) =>
          e.hostId == item.hostId &&
          e.sessionId == item.sessionId &&
          e.parked == item.parked,
    );
    // 旧格式那条在盘上原样留着：记一笔「已放回」，下次启动不再当作可找回项。
    if (!item.parked) {
      _dismissedLegacy.add(_keyOf(item.hostId, item.sessionId));
    }
    if (!_isTemporaryKey(key)) _markDirty();
    return true;
  }

  /// 丢掉一条「可找回」的记录（本人明确不要了）。
  ///
  /// 旧格式那条**不删盘上那份**：它作为独立旧记录留着，这里只记一笔「本人不要
  /// 了」，下次启动不再冒出来。当前格式被挤出去的那批才随快照重写一起消失。
  void discardRecoverable(RemoteRecoverableDraft item) {
    final int before = _recoverable.length;
    _recoverable.removeWhere(
      (RemoteRecoverableDraft e) =>
          e.hostId == item.hostId &&
          e.sessionId == item.sessionId &&
          e.parked == item.parked,
    );
    if (_recoverable.length == before) return;
    if (item.parked) {
      _markDirty();
      return;
    }
    _dismissedLegacy.add(_keyOf(item.hostId, item.sessionId));
    _markDirty();
  }

  /// 清空当前草稿（测试与「清空所有草稿」入口用）。
  ///
  /// 只删当前格式的键：上一版那份作为独立旧记录留在盘上，仍可在「找回旧草稿」
  /// 里看到并由本人决定，不随一次清空被顺手抹掉。
  Future<void> clear() async {
    _entries.clear();
    _recoverable.clear();
    _flushTimer?.cancel();
    _flushTimer = null;
    _dirty = false;
    try {
      final SharedPreferences prefs = await _prefs;
      await prefs.remove(kRemoteComposerDraftStorageKey);
    } catch (_) {
      // 清不掉就留到下次覆盖写：这里不抛，避免把「清草稿」变成会失败的按钮。
    }
  }

  /// 立刻落盘（退页、切后台、测试用）。没有脏改动时是空操作。
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!_dirty) return;
    _dirty = false;
    final String payload = jsonEncode(<String, Object?>{
      'v': 2,
      'entries': <Object?>[
        for (final MapEntry<String, _Entry> entry in _entries.entries)
          if (!_isTemporaryKey(entry.key))
            <String, Object?>{
              'host': _hostOf(entry.key),
              'sid': _sessionOf(entry.key),
              ..._storedOf(entry.value.draft, entry.value.updatedAt).toJson(),
            },
      ],
      'dismissedLegacy': <String>[..._dismissedLegacy],
      'parked': <Object?>[
        for (final RemoteRecoverableDraft item in _recoverable)
          if (item.parked && !isTemporaryRemoteScope(item.hostId))
            <String, Object?>{
              'host': item.hostId,
              'sid': item.sessionId,
              ..._storedOf(item.draft, item.updatedAt).toJson(),
            },
      ],
    });
    try {
      final SharedPreferences prefs = await _prefs;
      await prefs.setString(kRemoteComposerDraftStorageKey, payload);
    } catch (_) {
      // 写失败只丢这一次快照：内存里还在，下一拍还会再写。
      _dirty = true;
    }
  }

  void _markDirty() {
    _dirty = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    final void Function(Duration, void Function())? scheduler = _scheduler;
    if (scheduler != null) {
      scheduler(_flushDebounce, () => unawaited(flush()));
      return;
    }
    _flushTimer = Timer(_flushDebounce, () {
      _flushTimer = null;
      unawaited(flush());
    });
  }

  /// 内存草稿的落盘形态：只留带路径的文件附件。
  ///
  /// 上传中的附件、图片的字节都不进偏好文件——字节会把偏好文件撑爆，也把
  /// 用户正文之外的像素留在盘上。它们在本次进程内仍然有效，冷启后不复活。
  static _StoredDraft _storedOf(RemoteComposerDraft draft, DateTime updatedAt) =>
      _StoredDraft(
        text: draft.text,
        updatedAt: updatedAt,
        agentPreset: draft.agentPreset,
        mode: draft.mode,
        attachments: <_StoredAttachment>[
          for (final RemoteAttachmentDraft a in draft.attachments)
            if ((a.workspacePath ?? '').trim().isNotEmpty)
              _StoredAttachment(name: a.name, path: a.workspacePath!.trim()),
        ],
      );

  /// 盘上读回来的一条，还原成内存草稿。
  static RemoteComposerDraft _draftOfStored(_StoredDraft stored) =>
      RemoteComposerDraft(
        text: stored.text,
        agentPreset: stored.agentPreset,
        mode: stored.mode,
        attachments: <RemoteAttachmentDraft>[
          for (final _StoredAttachment a in stored.attachments)
            RemoteAttachmentDraft(
              id: 'restored_${a.path.hashCode}',
              kind: RemoteComposerAttachmentKind.workspaceFile,
              name: a.name,
              workspacePath: a.path,
            ),
        ],
      );

  /// 按最近编辑时间只留 [kRemoteComposerDraftMaxSessions] 条；挤出去的进「可找回」。
  void _pruneToCapacity() {
    if (_entries.length <= kRemoteComposerDraftMaxSessions) return;
    final List<String> keys = _entries.keys.toList()
      ..sort((String a, String b) {
        final DateTime left = _entries[a]!.updatedAt;
        final DateTime right = _entries[b]!.updatedAt;
        return right.compareTo(left);
      });
    for (final String key in keys.skip(kRemoteComposerDraftMaxSessions)) {
      final _Entry? gone = _entries.remove(key);
      if (gone == null) continue;
      // 临时身份的草稿本来就不落盘，挤出去只从内存消失，不进可找回列表。
      if (_isTemporaryKey(key)) continue;
      _pushRecoverable(
        hostId: _hostOf(key),
        sessionId: _sessionOf(key),
        draft: _storedOf(gone.draft, gone.updatedAt),
        parked: true,
      );
    }
  }

  /// 冷启恢复：路径已经不在了的附件温和剔除，正文照旧保留。
  _StoredDraft _pruneMissingAttachments(_StoredDraft draft) {
    if (draft.attachments.isEmpty) return draft;
    final List<_StoredAttachment> alive = <_StoredAttachment>[
      for (final _StoredAttachment a in draft.attachments)
        if (_safeExists(a.path)) a,
    ];
    if (alive.length == draft.attachments.length) return draft;
    return _StoredDraft(
      text: draft.text,
      updatedAt: draft.updatedAt,
      agentPreset: draft.agentPreset,
      mode: draft.mode,
      attachments: alive,
    );
  }

  bool _safeExists(String path) {
    try {
      return _fileExists(path);
    } catch (_) {
      return false;
    }
  }

  static bool _defaultFileExists(String path) {
    try {
      return File(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  static String _keyOf(String hostId, String sessionId) =>
      '${hostId.trim()}\u0000${sessionId.trim()}';

  static bool _isTemporaryKey(String key) =>
      isTemporaryRemoteScope(_hostOf(key));

  static String _hostOf(String key) {
    final int at = key.indexOf('\u0000');
    return at < 0 ? '' : key.substring(0, at);
  }

  static String _sessionOf(String key) {
    final int at = key.indexOf('\u0000');
    return at < 0 ? key : key.substring(at + 1);
  }
}
