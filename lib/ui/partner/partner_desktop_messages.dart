part of 'partner_desktop_source.dart';

/// 手机输入框从不换内容。个人版整页和快聊共用 entry 策略，其他入口沿用手动接续。
class PartnerDesktopSource extends ChangeNotifier {
  PartnerDesktopSource(
    this._owner, {
    this.entry,
    this.quick = false,
    this.fresh = false,
  });
  final bool quick;
  final bool fresh;
  final _focus = FocusNode();
  final _release = <VoidCallback>[];
  final DesktopDraftOwner Function() _owner;
  final PartnerDesktopEntry? entry;
  final _drafts = <(DesktopDraftOwner, String), _DesktopDraft>{};
  DesktopConversation? _active;
  DesktopConversation? get active => _active;
  List<PartnerMessage>? _cachedMessages;
  List<PartnerMessage>? get cachedMessages =>
      _active == null && hasPairedComputer ? _cachedMessages : null;
  bool _resolving = false;
  bool _opening = false;
  bool _automatic = false;
  bool get opening => _opening;
  int _generation = 0;
  bool _visible = true;
  bool _disposed = false;
  String? _notice;
  String? get notice => _notice;
  bool _connectionFailed = false;
  DesktopDraftOwner? _pairedOwner;
  bool get hasPairedComputer => _pairedOwner == _owner();
  bool get blockPhoneSend =>
      _resolving || _connectionFailed || _opening || _active != null;
  bool get reconnect => _connectionFailed;
  bool get personal => entry != null;

  /// 第一次核实必须读到电脑返回的实际页面。只有原配对成功打开过才允许离线续写。
  Future<DesktopOpenResult> open({bool automatic = false}) async {
    final policy = entry;
    if (_resolving && _automatic && !automatic) close();
    if (_disposed ||
        _resolving ||
        _active != null ||
        (automatic && (policy == null || !_visible))) {
      return DesktopOpenResult.cancelled;
    }
    final owner = _owner();
    final generation = ++_generation;
    _cachedMessages = null;
    bool current() => generation == _generation && owner == _owner();
    bool eligible() => current() && (!automatic || _visible);
    // 无配对或只读时保持手机输入可用，查找本机授权不显示“连接中”。
    _resolving = true;
    _opening = !automatic;
    _automatic = automatic;
    if (_opening) notifyListeners();
    try {
      final chat = await resolveDesktopChat();
      if (!eligible()) return DesktopOpenResult.cancelled;
      if (chat == null || chat.sessionId.isEmpty) {
        _notice = null;
        _pairedOwner = null;
        _connectionFailed = false;
        return DesktopOpenResult.needsPairing;
      }
      _pairedOwner = policy != null && chat.canSend ? owner : null;
      _connectionFailed = _pairedOwner != null;
      if (automatic) {
        _opening = true;
        notifyListeners();
      }
      final pair = chat.pairingKey;
      if (pair.isEmpty) return DesktopOpenResult.needsPairing;
      bool same(PartnerDesktopChat live) =>
          live.sessionId == chat.sessionId &&
          pair == live.pairingKey &&
          chat.canSend == live.canSend;
      final key = (owner, pair);
      final root = policy?.dataLayer()?.filesDir;
      if (policy != null && chat.canSend && root == null) {
        _notice = '本机资料尚未就绪，请重试';
        return DesktopOpenResult.unavailable;
      }
      var draft = _drafts[key];
      if (draft == null) {
        void changed() {
          if (!_disposed) notifyListeners();
        }

        _DraftFile? disk;
        if (root != null && chat.canSend) {
          disk = _DraftFile(root, pair, owner);
          if (quick) {
            final id = fresh ? const Uuid().v4() : await disk.lastQuickId();
            if (!eligible()) return DesktopOpenResult.cancelled;
            if (id != null) disk = _DraftFile(root, pair, owner, quickId: id);
          }
        }
        final next = _DesktopDraft.acquire(disk, changed);
        try {
          await next.ready;
        } on Object {
          next.release(changed);
          if (eligible()) _notice = '暂时无法恢复本机草稿，原稿已保留';
          return DesktopOpenResult.unavailable;
        }
        if (!eligible()) {
          next.release(changed);
          return DesktopOpenResult.cancelled;
        }
        _release.add(() => next.release(changed));
        draft = _drafts[key] = next;
      }
      // 既有手机内容仅在本机旧记录中读取。打开已配对的对话不迁移或发送任何原文。
      if (!eligible()) return DesktopOpenResult.cancelled;
      final cache = !quick && chat.canSend && policy != null && root != null
          ? PartnerDesktopCache(root, pair, owner)
          : null;
      final snapshot = await cache?.load();
      if (!eligible()) return DesktopOpenResult.cancelled;
      _Page? page;
      try {
        if (snapshot != null) {
          _cachedMessages = snapshot.messages;
          notifyListeners();
        }
        page = _Page.parse(
          await PartnerDesktopReads.newest(chat, owner.persona),
        );
      } on Object catch (error) {
        if (!eligible()) return DesktopOpenResult.cancelled;
        if (policy == null || !_offline(error) || !draft.verified) {
          if (automatic && _offline(error)) {
            _notice = '电脑未连接，可先写草稿';
            _connectionFailed = true;
          } else if (automatic) {
            _notice = '暂时无法核实电脑对话，请检查配对';
          }
          if (!_offline(error)) _cachedMessages = null;
          if (_revoked(error)) {
            await cache?.clear().catchError((Object _) {});
            draft.invalidate();
            return DesktopOpenResult.needsPairing;
          }
          return DesktopOpenResult.unavailable;
        }
      }
      if (!eligible()) return DesktopOpenResult.cancelled;
      final live = await resolveDesktopChat();
      if (!eligible()) return DesktopOpenResult.cancelled;
      if (live == null || !same(live)) {
        _cachedMessages = null;
        return DesktopOpenResult.needsPairing;
      }
      _notice = null;
      _connectionFailed = false;
      if (page != null && live.canSend) draft.verified = true;
      _active = DesktopConversation._(
        owner.persona,
        live,
        draft,
        page,
        cache: cache,
        snapshot: snapshot,
        personal: policy != null,
        quick: quick,
        fresh: fresh,
        fullDraft: draft.disk?.quickId != null && live.canSend && root != null
            ? _DraftFile(root, pair, owner)
            : null,
        focus: _focus,
        current: current,
        changed: notifyListeners,
        visible: _visible,
      );
      _cachedMessages = null;
      if (page != null && cache != null) {
        notifyListeners();
        await cache
            .save(PartnerDesktopPreview._fromPage(page))
            .catchError((Object _) {});
      }
      if (draft.disk != null && !fresh) unawaited(draft.save());
      return DesktopOpenResult.opened;
    } on Object {
      if (current() && policy != null) {
        _connectionFailed = true;
        _notice = '暂时无法核实连接，请重试';
      }
      return current()
          ? DesktopOpenResult.unavailable
          : DesktopOpenResult.cancelled;
    } finally {
      if (generation == _generation) {
        _resolving = false;
        _opening = false;
        notifyListeners();
      }
    }
  }

  void setVisible(bool visible) {
    _visible = visible;
    _active?.setVisible(visible);
  }

  void close() {
    _cachedMessages = null;
    // 取消也要使尚在读取本机配对的旧请求失效。
    _generation++;
    if (_active == null &&
        !_resolving &&
        _notice == null &&
        !_connectionFailed) {
      return;
    }
    _resolving = false;
    _opening = false;
    _notice = null;
    _connectionFailed = false;
    _active?._stop();
    _active = null;
    notifyListeners();
  }

  void releaseOwner() {
    close();
    _pairedOwner = null;
    for (final release in _release) {
      release();
    }
    _release.clear();
    _drafts.clear();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _active?._stop();
    _active = null;
    for (final release in _release) {
      release();
    }
    _focus.dispose();
    _release.clear();
    _drafts.clear();
    super.dispose();
  }
}

String _noteDraftBody(PartnerDesktopDraft data) {
  if (data.materials.isEmpty) return data.body;
  return [
    data.body,
    '本次附件',
    for (final material in data.materials)
      '${material.name} · ${material.instruction}',
  ].join('\n');
}

/// 两条内容时间完全一样的消息仍有各自的引用锚点。
class _DesktopMessage extends PartnerMessage {
  _DesktopMessage(
    this.id, {
    required super.text,
    required super.fromPartner,
    required super.createdAt,
    this.draft,
    this.deliveryFirst,
    this.deliveryCount,
    super.card,
    super.collection,
    super.results,
    super.workFiles,
    super.contextAnchor,
  });
  final String id;
  final PartnerDesktopDraft? draft;
  final int? deliveryFirst;
  final int? deliveryCount;

  // 同一消息中的第二项也可能被撤销或替换，对话版本和第一项不一定变化。
  bool sameResults(_DesktopMessage other) {
    if (workFiles != other.workFiles) return false;
    if (results.length != other.results.length) return false;
    if (draft?.kind == 'collection' || other.draft?.kind == 'collection') {
      if (draft?.previewId != other.draft?.previewId ||
          draft?.status != other.draft?.status ||
          !listEquals(draft?.added, other.draft?.added)) {
        return false;
      }
    }
    for (final (index, item) in results.indexed) {
      final next = other.results[index];
      if (item.identity != next.identity ||
          item.title != next.title ||
          item.preview != next.preview ||
          item.start != next.start ||
          item.available != next.available) {
        return false;
      }
    }
    return true;
  }

  _DesktopMessage project(PartnerDesktopDraft data) {
    if (data.kind == 'collection') return _projectCollection(this, data);
    final (target, done) = switch (data.kind) {
      'task' => ('待办', '已记到电脑的待办中。'),
      'note' => ('笔记', '已保存到电脑的笔记中。'),
      'revise' => ('更新交办', '电脑已收到修改要求，请回电脑查看进度。'),
      _ => ('交办', '电脑已接下这件事，请回电脑查看进度。'),
    };
    final phase = switch (data.status) {
      'pending' => ConfirmCardPhase.pending,
      'confirming' => ConfirmCardPhase.confirming,
      'cancelled' => ConfirmCardPhase.cancelled,
      'failed' => ConfirmCardPhase.failed,
      _ => null,
    };
    final completion = workFiles == null
        ? done
        : data.kind == 'revise'
        ? '电脑已收到修改要求。'
        : '电脑已接下这件事。';
    final title = data.title;
    final bodyText = data.kind == 'note' ? _noteDraftBody(data) : data.body;
    return _DesktopMessage(
      id,
      createdAt: createdAt,
      fromPartner: true,
      draft: data,
      workFiles: workFiles,
      deliveryFirst: deliveryFirst,
      deliveryCount: deliveryCount,
      results: data.status == 'committed' ? results : const [],
      text: switch (data.status) {
        'pending' =>
          data.kind == 'note'
              ? '请核对电脑上的笔记提案，展开可看全文和附件安排。'
              : data.batch != null
              ? ''
              : '请核对电脑上的草稿，展开可看全文。',
        'confirming' => data.kind == 'note' ? '正在核对电脑上的笔记结果。' : '正在核对电脑上的处理结果。',
        'cancelled' => '已取消这份草稿。',
        'committed' =>
          data.batch == null
              ? completion
              : '已新增 ${data.batch!.items.length} 项待办。',
        'undone' => '已撤销 ${data.removed} 项待办。',
        'failed' => '电脑未能办理，请回电脑核对原记录。',
        _ => '「$title」的结果尚未核实，请回电脑核对原记录。',
      },
      // 用原对话的回执标题，保留电脑草稿身份，不让手机按本地记录号查找。
      contextAnchor:
          data.status == 'committed' && results.isEmpty && data.kind != 'note'
          ? PartnerContextAnchor(
              kind: PartnerContextAnchorKind.proposal,
              targetId: data.planId,
              badgeLabel: data.kind == 'task' ? '电脑待办' : '电脑交办',
              title: title,
            )
          : null,
      card: phase == null
          ? null
          : ConfirmCardState(
              planId: data.planId,
              bodyText: bodyText,
              todoBatch: data.batch,
              phase: phase,
              summary: ConfirmCardSummary(
                title: title,
                targetKind: target,
                bodyLength: bodyText.runes.length,
                stepCount: data.batch?.items.length ?? 1,
                when: data.start,
                where: switch (data.kind) {
                  'task' => '电脑上的个人待办',
                  'note' => '电脑上的笔记',
                  _ => '电脑上的交办',
                },
                touchesExisting: data.kind == 'revise' ? '更新这件事的要求' : null,
              ),
            ),
    );
  }

  @override
  String get stableTimestampKey => 'desktop:$id';
}

class _Page {
  _Page(this.items, this.version, this.pending, this.error, this.cursor);
  final List<_DesktopMessage> items;
  final int version;
  final bool pending;
  final String? error;
  final int? cursor;

  factory _Page.parse(Map<String, Object?> data) {
    final items = <String, _DesktopMessage>{};
    for (final raw in data['items'] as List<Object?>) {
      final item = raw as Map<String, Object?>;
      final id = item['id'] as String;
      final role = item['role'];
      if (id.isEmpty || (role != 'user' && role != 'assistant')) {
        throw const FormatException();
      }
      final draft = item['draft'] as PartnerDesktopDraft?;
      final result = item['result'] as PresentResult?;
      final batch = item['results'] as List?;
      final deliveryFirst = item['deliveryFirst'];
      final deliveryCount = item['deliveryCount'];
      if ((deliveryFirst != null && deliveryFirst is! int) ||
          (deliveryCount != null && deliveryCount is! int)) {
        throw const FormatException();
      }
      final results = <PresentResult>[
        ?result,
        if (batch != null) ...batch.cast<PresentResult>(),
      ];
      if ((role != 'assistant' && (draft != null || results.isNotEmpty)) ||
          (result != null && (draft != null || batch != null)) ||
          (batch != null &&
              (batch.isEmpty ||
                  results.any((r) => r.kind != PresentKind.task) ||
                  (draft != null &&
                      (draft.status != 'committed' ||
                          draft.batch?.items.length != batch.length)))) ||
          results.any((r) => r.source != PresentSource.pairedDesktop) ||
          results.map((r) => r.identity).toSet().length != results.length) {
        throw const FormatException();
      }
      final message = _DesktopMessage(
        id,
        results: List.unmodifiable(results),
        workFiles: item['workFiles'] as ({String session, String work})?,
        text: item['text'] as String,
        fromPartner: role == 'assistant',
        createdAt: DateTime.fromMillisecondsSinceEpoch(item['at'] as int),
        deliveryFirst: deliveryFirst as int?,
        deliveryCount: deliveryCount as int?,
      );
      items[id] = draft == null ? message : message.project(draft);
    }
    final version = data['version'] as int;
    final cursor = data['cursor'] as int?;
    if (version < 0 || (cursor != null && cursor <= 0)) {
      throw const FormatException();
    }
    return _Page(
      items.values.toList(),
      version,
      data['pending'] as bool,
      data['error'] as String?,
      cursor,
    );
  }
}

extension _DesktopDeliveryGroups on DesktopConversation {
  List<_DesktopMessage> get _displayItems => fresh
      ? [
          for (final item in _items)
            if ((PartnerDesktopDraft.sequence(item.id) ?? -1) >
                (_initialTail ?? 0))
              item,
        ]
      : _items;

  List<PartnerMessage> get _displayMessages => displayDeliveries([
    for (final item in _displayItems)
      (
        id: item.id,
        first: item.deliveryFirst,
        count: item.deliveryCount,
        message: item,
      ),
  ]);

  _DesktopMessage? _resolveDeliveryPart(
    PartnerMessage message,
    bool Function(_DesktopMessage part) matches,
  ) {
    if (message is! PartnerDeliveryMessage) return null;
    final parts = message.parts;
    if (parts.isEmpty || parts.any((part) => part is! _DesktopMessage)) {
      return null;
    }
    final groupId = message.group;
    final expectedIds = [
      for (final part in parts) (part as _DesktopMessage).id,
    ];
    final current = _displayMessages.whereType<PartnerDeliveryMessage>().where((
      group,
    ) {
      if (group.group != groupId || group.parts.length != expectedIds.length) {
        return false;
      }
      for (var index = 0; index < expectedIds.length; index++) {
        final actual = group.parts[index];
        if (actual is! _DesktopMessage || actual.id != expectedIds[index]) {
          return false;
        }
      }
      return true;
    }).firstOrNull;
    if (current == null) return null;
    return current.parts.cast<_DesktopMessage>().where(matches).singleOrNull;
  }

  _DesktopMessage? _resultTarget(PartnerMessage message, PresentResult result) {
    if (message is _DesktopMessage) return message;
    return _resolveDeliveryPart(
      message,
      (part) => part.results.any((item) => item.identity == result.identity),
    );
  }
}

extension _DesktopPageProjection on DesktopConversation {
  void _apply(_Page page, {required bool older}) {
    if (older) {
      final combined = {
        for (final m in [...page.items, ..._items]) m.id: m,
      };
      _items = combined.values.toList(growable: false);
      _cursor = page.cursor;
      _reconcileUndo();
      return;
    }
    if (_cached) {
      _items = const [];
      _cached = false;
    }
    // 确认只改变草稿状态。对话版本未变时也必须用电脑的新回执替换原卡。
    final tail = {
      for (final m in _items.reversed.take(page.items.length)) m.id: m,
    };
    if (page.version != _version ||
        page.items.any((item) {
          final old = tail[item.id];
          return old == null ||
              old.text != item.text ||
              !old.sameResults(item) ||
              old.deliveryFirst != item.deliveryFirst ||
              old.deliveryCount != item.deliveryCount ||
              old.draft?.previewId != item.draft?.previewId ||
              old.draft?.status != item.draft?.status ||
              old.draft?.undoRemainingMs != item.draft?.undoRemainingMs;
        })) {
      final overlap = page.items.isEmpty
          ? -1
          : _items.indexWhere((m) => m.id == page.items.first.id);
      final last = _items.isEmpty
          ? null
          : PartnerDesktopDraft.sequence(_items.last.id);
      final first = page.items.isEmpty
          ? null
          : PartnerDesktopDraft.sequence(page.items.first.id);
      if (overlap < 0 &&
          page.cursor != null &&
          last != null &&
          first == last + 1) {
        _items = [..._items, ...page.items];
      } else if (overlap < 0 || page.cursor == null) {
        _items = page.items;
        _cursor = page.cursor;
      } else {
        _items = [..._items.take(overlap), ...page.items];
      }
    }
    if (fresh && !older) {
      _initialTail ??=
          PartnerDesktopDraft.sequence(page.items.lastOrNull?.id) ?? 0;
    }
    if (_editingTodo case final key?) {
      final last = _items.lastOrNull;
      if (last?.id != key.$1 ||
          last?.draft?.planId != key.$2 ||
          last?.draft?.previewId != key.$3 ||
          page.version != key.$4 ||
          last?.draft?.status != 'pending') {
        _editingTodo = null;
      }
    }
    if (_writable) _draft.verified = true;
    _version = page.version;
    _pending = page.pending;
    _error = page.error;
    _awaitingRefresh = false;
    _disconnected = false;
    _reconcileUndo();
  }
}
