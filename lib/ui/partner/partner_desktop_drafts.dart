part of 'partner_desktop_source.dart';

final class _UndoWindow {
  _UndoWindow(this.until, {required this.trusted, this.anchor});
  DateTime until;
  DateTime? timerUntil;
  final bool trusted;
  Object? anchor;
  bool expired = false;
  Timer? timer;
}

/// 只存这一对设备、这一位伙伴的输入，不缓存对话库。重试号与原文、原件一起提交。
/// 电脑稿使用 App 私有暂存区，不进 SharedPreferences、模型配置或资料同步队列。
class _DraftFile {
  _DraftFile(String root, String pair, DesktopDraftOwner owner, {this.quickId})
    : directory = Directory(p.join(root, PartnerPaths.inboxDir)),
      key = sha256
          .convert(
            utf8.encode(jsonEncode([pair, owner.persona, owner.session])),
          )
          .toString();

  // 10 MiB 原件的 Base64 约 13.34 MiB，另留正文、选区和重试信息。
  static const _maxDraftBytes = 16 * 1024 * 1024;
  final Directory directory;
  final String key;
  final String? quickId;
  String get _quickPrefix => '.desktop-quick-$key-';
  File get file => File(
    p.join(
      directory.path,
      quickId == null
          ? '.desktop-draft-$key.json'
          : '$_quickPrefix$quickId.json',
    ),
  );

  /// 从外部唤起时不读旧稿。回到应用内快聊才恢复同一配对最近未发的原稿。
  /// 不沿用目录里的任意文件名，不跟随链接，也不在空白唤起时创建文件。
  Future<String?> lastQuickId() async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException();
    }
    final pattern = RegExp(
      '^${RegExp.escape(_quickPrefix)}([a-f0-9-]{36})[.]json'
      r'$',
    );
    final candidates = <String, DateTime>{};
    for (final path in _pending.keys.toList()) {
      if (p.dirname(path) == directory.path &&
          pattern.hasMatch(p.basename(path))) {
        await _pending[path];
      }
    }
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! File) continue;
      final id = pattern.firstMatch(p.basename(entry.path))?.group(1);
      if (id == null || partnerLinkSessionId(id) == null) continue;
      candidates[id] = await entry.lastModified();
    }
    if (candidates.isEmpty) return null;
    return candidates.keys.reduce(
      (a, b) => candidates[a]!.isAfter(candidates[b]!) ? a : b,
    );
  }

  // 旧页面释放前的最后一次保存必须先于新页面读取。失败不会截断后续保存。
  static final _pending = <String, Future<void>>{};
  Future<T> _serial<T>(Future<T> Function() action) {
    final path = file.path;
    final before = _pending[path] ?? Future<void>.value();
    final result = before.then((_) => action());
    final done = result.then<void>((_) {}, onError: (Object _) {});
    _pending[path] = done;
    unawaited(
      done.then((_) {
        if (identical(_pending[path], done)) _pending.remove(path);
      }),
    );
    return result;
  }

  Future<bool> _exists() async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException();
    }
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) throw const FormatException();
    return true;
  }

  Future<Map<String, dynamic>?> load() => _serial(() async {
    if (!await _exists()) return null;
    if (await file.length() > _maxDraftBytes) throw const FormatException();
    final saved = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (saved['v'] != 1 || saved['owner'] != key) throw const FormatException();
    return saved;
  });

  Future<void> save(
    Map<String, Object?> value,
    List<PartnerChatAttachment> files,
  ) => _serial(() async {
    final exists = await _exists();
    if (quickId != null && value['raw'] == '' && files.isEmpty) {
      if (exists) await file.delete();
      return;
    }
    final temp = File('${file.path}.${const Uuid().v4()}.tmp');
    await temp.create(exclusive: true);
    try {
      // 排队时只持有不可变原件。在轮到本次保存后才编码，避免连续编辑堆积多份大字符串。
      final data = utf8.encode(
        jsonEncode({
          'v': 1,
          'owner': key,
          ...value,
          'files': [for (final file in files) file.toWire()],
        }),
      );
      if (data.length > _maxDraftBytes) throw const FormatException();
      await temp.writeAsBytes(data, flush: true);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  });
}

class _DesktopDraft {
  // 快聊和整页可以同时挂载。只有同一个私有目录、配对和伙伴共享正文；
  // 两个输入框各持有自己的焦点，最后一个页面离开时一起释放原件。
  static final _open = <String, _DesktopDraft>{};
  final _subscribers = <VoidCallback>{};
  late final Future<void> ready = disk == null ? Future.value() : restore();

  static _DesktopDraft acquire(_DraftFile? disk, VoidCallback subscriber) {
    final draft = disk == null
        ? _DesktopDraft._(null)
        : _open.putIfAbsent(disk.file.path, () => _DesktopDraft._(disk));
    draft._subscribers.add(subscriber);
    return draft;
  }

  void release(VoidCallback subscriber) {
    if (!_subscribers.remove(subscriber) || _subscribers.isNotEmpty) return;
    if (disk != null) _open.remove(disk!.file.path);
    dispose();
  }

  void _changed() {
    for (final listener in _subscribers.toList()) {
      listener();
    }
  }

  _DesktopDraft._(this.disk) {
    field.addListener(() {
      if (_text == field.text) return;
      _text = field.text;
      edited();
    });
  }
  final _DraftFile? disk;
  final field = QuoteAwareTextEditingController();
  String _text = '';
  int revision = 0;
  _Attempt? unconfirmed;
  String? timeoutId;
  String? acceptedTodo, todoPaused;
  bool todoQuick = false;
  List<PartnerChatAttachment> files = const [];
  bool disposed = false;
  bool verified = false;
  bool saveFailed = false;
  Timer? _delay;
  static const _maxExpiredUndo = 32;
  final undoWindows = <(String, String), _UndoWindow>{};
  final _expiredUndo = <(String, String)>{};

  void _rememberExpired((String, String) key) {
    _expiredUndo.remove(key);
    _expiredUndo.add(key);
    if (_expiredUndo.length > _maxExpiredUndo) {
      _expiredUndo.remove(_expiredUndo.first);
    }
  }

  void _armUndo((String, String) key, _UndoWindow mark) {
    if (disposed || mark.expired) return;
    final timer = mark.timer;
    if (timer != null && timer.isActive && mark.timerUntil == mark.until) {
      return;
    }
    timer?.cancel();
    final wait = mark.until.difference(DateTime.now());
    final next = Timer(wait.isNegative ? Duration.zero : wait, () {
      if (disposed || !identical(undoWindows[key], mark)) return;
      _expireUndo(key, mark);
      _changed();
    });
    mark.timer = next;
    mark.timerUntil = mark.until;
  }

  void _expireUndo((String, String) key, _UndoWindow? mark) {
    final target = mark ?? undoWindows[key];
    if (target != null) {
      target.expired = true;
      target.anchor = null;
      target.timer?.cancel();
      target.timer = null;
      if (identical(undoWindows[key], target)) undoWindows.remove(key);
    }
    _rememberExpired(key);
  }

  void revokeUndo(String message, String plan) =>
      _expireUndo((message, plan), null);

  bool observeUndo(String message, String plan, PartnerDesktopDraft draft) {
    if (disposed) return false;
    final key = (message, plan);
    final remaining = draft.undoRemainingMs;
    final existing = undoWindows[key];
    if (remaining != null) {
      if (remaining <= 0) {
        _expireUndo(key, existing);
        return false;
      }
      if (_expiredUndo.contains(key)) return false;
      final now = DateTime.now();
      if (existing == null || !existing.trusted) {
        existing?.timer?.cancel();
        final mark = _UndoWindow(
          now.add(Duration(milliseconds: remaining)),
          trusted: true,
          anchor: draft,
        );
        undoWindows[key] = mark;
        _armUndo(key, mark);
        return true;
      }
      if (!identical(existing.anchor, draft)) {
        existing.anchor = draft;
        final candidate = now.add(Duration(milliseconds: remaining));
        if (candidate.isBefore(existing.until)) {
          existing.until = candidate;
          _armUndo(key, existing);
        }
      }
      if (!now.isBefore(existing.until)) {
        _expireUndo(key, existing);
        return false;
      }
      _armUndo(key, existing);
      return true;
    }
    if (existing == null || existing.expired) return false;
    final now = DateTime.now();
    if (!now.isBefore(existing.until)) {
      _expireUndo(key, existing);
      return false;
    }
    _armUndo(key, existing);
    return true;
  }

  void offerUndo(String message, String plan, PartnerDesktopDraft draft) {
    if (disposed || draft.batch == null || draft.status != 'committed') {
      return;
    }
    if (draft.undoRemainingMs != null) {
      observeUndo(message, plan, draft);
      return;
    }
    final key = (message, plan);
    if (_expiredUndo.contains(key)) return;
    final existing = undoWindows[key];
    if (existing != null) {
      if (!existing.expired) _armUndo(key, existing);
      return;
    }
    final mark = _UndoWindow(
      DateTime.now().add(const Duration(seconds: 15)),
      trusted: false,
      anchor: draft,
    );
    undoWindows[key] = mark;
    _armUndo(key, mark);
  }

  String get manifest => files.map((f) => '${f.digest}:${f.name}').join('|');
  String get outgoing {
    final text = field.serializeForSend();
    return text.isEmpty && files.isNotEmpty ? '附件' : text;
  }

  bool get awaitingAck =>
      unconfirmed?.text == outgoing && unconfirmed?.manifest == manifest;

  String _stamp(String id, int version) => sha256
      .convert(
        utf8.encode(jsonEncode([disk!.key, id, version, outgoing, manifest])),
      )
      .toString();

  Future<void> restore() async {
    final saved = await disk?.load();
    if (saved == null) return;
    final previouslyVerified = saved['verified'] as bool;
    final attachments = saved['files'] as List;
    if (attachments.isNotEmpty) {
      files = PartnerChatAttachment.decode(attachments, draft: true);
    }
    _text = saved['raw'] as String;
    field.text = _text;
    if (field.text != saved['raw']) throw const FormatException();
    final base = saved['base'] as int;
    final extent = saved['extent'] as int;
    if (base >= 0 &&
        extent >= 0 &&
        base <= _text.length &&
        extent <= _text.length) {
      field.selection = TextSelection(baseOffset: base, extentOffset: extent);
    }
    if (saved['attempt'] case final Map attempt) {
      final id = partnerLinkSessionId(attempt['id']);
      final version = attempt['version'] as int;
      if (id == null ||
          version < 0 ||
          attempt['stamp'] != _stamp(id, version)) {
        throw const FormatException();
      }
      if (attempt['timedOut'] == true) timeoutId = id;
      unconfirmed = (
        id: id,
        version: version,
        text: outgoing,
        manifest: manifest,
      );
    } else if (saved.containsKey('attempt')) {
      throw const FormatException();
    }
    verified = previouslyVerified;
  }

  void invalidate() {
    if (disk == null || !verified || disposed) return;
    verified = false;
    unawaited(save());
  }

  void edited() {
    revision++;
    if (disk == null || !verified) return;
    _delay?.cancel();
    final large =
        files.isNotEmpty &&
        PartnerChatAttachment.checkBatch(files) >
            PartnerChatAttachment.maxBytes;
    _delay = Timer(
      Duration(milliseconds: large ? 750 : 180),
      () => unawaited(save()),
    );
  }

  Future<bool> save() async {
    _delay?.cancel();
    _delay = null;
    if (disk == null || disposed) return true;
    final attempt = unconfirmed;
    var failed = false;
    try {
      await disk!.save({
        'verified': verified,
        'raw': field.text,
        'base': field.selection.baseOffset,
        'extent': field.selection.extentOffset,
        if (attempt != null && awaitingAck)
          'attempt': {
            'id': attempt.id,
            'version': attempt.version,
            'stamp': _stamp(attempt.id, attempt.version),
            if (timeoutId == attempt.id) 'timedOut': true,
          },
      }, files);
    } on Object {
      failed = true;
    }
    if (!disposed && saveFailed != failed) {
      saveFailed = failed;
      _changed();
    }
    return !failed;
  }

  void flush() {
    if (_delay != null || saveFailed) unawaited(save());
  }

  void dispose() {
    flush();
    disposed = true;
    for (final window in undoWindows.values) {
      window.timer?.cancel();
    }
    undoWindows.clear();
    _expiredUndo.clear();
    files = const [];
    field.dispose();
  }
}

extension DesktopQuickExpansion on DesktopConversation {
  /// 仅在本人把这次快聊展开为同一部手机上的完整对话时沿用输入，不跨设备传输。
  Future<bool> prepareExpansion() async {
    if (_fullDraft == null && !fresh) return saveDraft();
    if (_draft.outgoing.isEmpty) return true;
    if (_fullDraft == null || _sending || _draft.awaitingAck) return false;
    final revision = _draft.revision;
    void changed() {}
    final target = _DesktopDraft.acquire(_fullDraft, changed);
    try {
      await target.ready;
      final live = await resolveDesktopChat();
      if (!_current() ||
          live == null ||
          !_matches(live) ||
          !live.canSend ||
          revision != _draft.revision ||
          target.awaitingAck ||
          target.field.text.isNotEmpty ||
          target.files.isNotEmpty) {
        return false;
      }
      target.verified = _draft.verified;
      target.files = _draft.files;
      target.field.value = field.value;
      target._changed();
      if (!await target.save() || revision != _draft.revision || !_current()) {
        return false;
      }
      // 只有完整页已妥善保存同一份输入，才移除临时快聊原稿。
      _draft.files = const [];
      field.clear();
      return await _draft.save();
    } on Object {
      return false;
    } finally {
      target.release(changed);
    }
  }
}
