import 'dart:async';

import 'desktop_shortcuts.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_icon_size.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_center_dialog.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_typography.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/partner_surface.dart';
import '../widgets/common/work_threads.dart';
import 'desktop_panes.dart';
import 'desktop_detail_frame.dart';
import 'companion/desktop_results.dart';
import 'desktop_work_heading.dart';
import 'companion/desktop_reply_view.dart';
import 'desktop_work_preview.dart' show desktopWorkSummary;
import 'local_rpc.dart';
import 'local_rpc_types.dart' show DesktopWorkCall;

export 'local_rpc_types.dart' show DesktopWorkCall;

part 'desktop_work_links.dart';
part 'desktop_work_reader.dart';
part 'desktop_work_delivery.dart';
part 'desktop_works_body.dart';
part 'desktop_work_list.dart';
part 'desktop_work_overview.dart';

class DesktopWorksPage extends StatefulWidget {
  const DesktopWorksPage({
    super.key,
    required this.request,
    this.watch = true,
    this.active = true,
    this.allowPhoneQuestions = false,
    this.onPair,
    this.onWorkspaces,
    this.onLeads,
    this.onAsk,
    this.onAskAboutWork,
    this.linksFor,
    this.onDiscuss,
  });

  final DesktopWorkCall request;
  final bool watch;
  final bool active;
  final bool allowPhoneQuestions;
  final VoidCallback? onPair;
  final VoidCallback? onWorkspaces;
  final VoidCallback? onLeads;
  final ValueChanged<String>? onAsk;
  final void Function(String, String)? onAskAboutWork;
  final DesktopWorkLinks? Function(String workId)? linksFor;
  final void Function(String id, String title, String? peerId)? onDiscuss;

  @override
  State<DesktopWorksPage> createState() => DesktopWorksPageState();
}

class DesktopWorksPageState extends State<DesktopWorksPage> {
  static const Uuid _uuid = Uuid();
  bool get hasDrafts =>
      _parkedDrafts.isNotEmpty ||
      _creatingDraft.trim().isNotEmpty ||
      _drafts.isNotEmpty;
  bool get saving => _busy;

  final _parkedDrafts = <String>[];
  final _pendingNavigation = <VoidCallback>[];
  final _expanded = <String>{};
  String? _threadId;
  String? _lastThread;
  // The choice belongs to this work selection, across polls and pane rebuilds.
  int? _historicalRevision;
  String? _lead;
  int _detailSerial = 0;
  DesktopWorkLinks _links(String id) =>
      widget.linksFor?.call(id) ?? const DesktopWorkLinks();

  /// Open a separate prefilled draft without committing or merging existing text.
  void startDraft(String text) {
    if (_busy) {
      _pendingNavigation.add(() => startDraft(text));
      return;
    }
    if (text.trim().isNotEmpty && text != _creatingDraft) {
      _parkedDrafts.remove(text);
      if (_creatingDraft.trim().isNotEmpty) _parkedDrafts.add(_creatingDraft);
      _creatingDraft = text;
    }
    _startCreating();
  }

  /// Resolve the item directly, even if a filter or pagination hid it.
  void openWork(String id) {
    if (id.trim().isEmpty) return;
    if (_busy) {
      _pendingNavigation.add(() => openWork(id));
      return;
    }
    _search.clear();
    _filter = _items.any((w) => w['workId'] == id && w['group'] == 'history')
        ? _WorkFilter.history
        : _WorkFilter.current;
    if (_selectedId == id && _detail != null) _followWork(_detail!);
    unawaited(_select(id));
  }

  void _showThread(String? id) {
    _workFocus.requestFocus();
    setState(() {
      if (id != null) {
        _lastThread = id;
        if (_selectedId != null) _expanded.add(_selectedId!);
      }
      _threadId = id;
    });
  }

  void _toggleThreads(String id) => setState(() {
    if (!_expanded.add(id)) _expanded.remove(id);
  });

  void _closeDetail() {
    _workFocus.requestFocus();
    setState(_clearSelection);
  }

  void _clearSelection() {
    _detailSerial++;
    _detailLoading = false;
    _error = _notice = null;
    _creating = _compactDetail = false;
    _lastThread = _selectedId = _threadId = _replyFor = null;
    _historicalRevision = null;
    _detail = null;
  }

  final List<RpcValues> _items = <RpcValues>[];
  final Map<String, String> _baseText = {};
  final Map<String, String> _drafts = <String, String>{};
  final TextEditingController _draft = TextEditingController();
  RpcValues? _detail;
  String? _selectedId;
  String? _error;
  String? _notice;
  String _creatingDraft = '';
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _draftFocus = FocusNode();
  final _workFocus = FocusNode();
  _WorkFilter _filter = _WorkFilter.current;
  String? _replyFor;
  int _revision = 0;
  int? _cursor;
  bool _offline = false;
  Timer? _poll;
  int _watchSerial = 0;
  int _loadSerial = 0;
  bool _loading = true;
  bool _detailLoading = false;
  bool _busy = false;
  bool _creating = false;
  bool _compactDetail = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadList());
  }

  @override
  void didUpdateWidget(DesktopWorksPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.watch != oldWidget.watch) {
      _watchSerial++;
      _poll?.cancel();
      if (widget.watch) {
        _workFocus.requestFocus();
        if (!_busy) unawaited(_loadList(silent: true));
      }
    }
  }

  @override
  void dispose() {
    _watchSerial++;
    _poll?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    _draftFocus.dispose();
    _workFocus.dispose();
    _loadSerial++;
    _draft.dispose();
    super.dispose();
  }

  void _redraw() => setState(() {});

  void _changeFilter(_WorkFilter filter) {
    if (_busy) return;
    setState(() {
      _filter = filter;
      final selected = _items
          .where((w) => w['workId'] == _selectedId)
          .firstOrNull;
      if (_creating ||
          (_selectedId != null && (selected == null || !_matches(selected)))) {
        _clearSelection();
      }
    });
  }

  Future<void> _loadList({bool silent = false, bool more = false}) async {
    _watchSerial++;
    _poll?.cancel();
    final int serial = ++_loadSerial;
    if (!silent && mounted) {
      setState(() {
        _loading = _items.isEmpty;
        _error = null;
      });
    }
    try {
      final RpcValues result = await widget.request(
        'work.read',
        <String, Object?>{'limit': 200, if (more) 'cursor': _cursor},
      );
      if (!mounted || serial != _loadSerial) return;
      // A direct link can already be showing a work from a later page.
      final items = {
        if (more)
          for (final row in _items) row['workId']: row,
        for (final row in (result['items'] as List).cast<RpcValues>())
          row['workId']: row,
      };
      final int revision = result['revision'] as int;
      final selected = _selectedId;
      setState(() {
        _revision = revision;
        _cursor = result['cursor'] as int?;
        _offline = false;
        if (selected == null) _detail = null;
        _items
          ..clear()
          ..addAll(items.values);
        _loading = false;
        _error = null;
      });
      if (selected != null && !_creating && !_detailLoading && !_busy) {
        await _loadDetail(selected, select: false);
      }
    } on LocalRpcError catch (error) {
      _failRead(serial, _rpcMessage(error));
    } on Object {
      _failRead(serial, '后台暂时没有回应，请稍后重试。');
    } finally {
      if (mounted && serial == _loadSerial && widget.watch) _watch();
    }
  }

  void _failRead(int serial, String message) {
    if (!mounted || serial != _loadSerial) return;
    setState(() {
      _loading = false;
      _offline = true;
      _error = message;
    });
  }

  void _watch() {
    _poll?.cancel();
    final serial = ++_watchSerial;
    _poll = Timer(const Duration(seconds: 3), () async {
      if (!mounted || serial != _watchSerial || !widget.watch) return;
      try {
        if (_busy || _detailLoading) return;
        final result = await widget.request('work.read', const {'limit': 200});
        if (!mounted || serial != _watchSerial || _busy || _detailLoading) {
          return;
        }
        final next = result['revision'] as int;
        if (next == _revision && !_offline) return;
        final items = (result['items'] as List).cast<RpcValues>();
        final selected = _selectedId;
        setState(() {
          _revision = next;
          _offline = false;
          _error = null;
          _cursor = result['cursor'] as int?;
          _items
            ..clear()
            ..addAll(items);
        });
        if (selected != null && !_creating) {
          await _loadDetail(selected, select: false);
        }
      } on Object {
        if (mounted && serial == _watchSerial && !_offline) {
          setState(() => _offline = true);
        }
      } finally {
        if (mounted && serial == _watchSerial && widget.watch) _watch();
      }
    });
  }

  Future<void> _readLead(String owner, int serial) async {
    try {
      final lead = await widget.request('lead.read', {'leadId': owner});
      if (!mounted ||
          serial != _detailSerial ||
          lead['found'] != true ||
          lead['id'] != owner) {
        return;
      }
      final name = lead['name'] as String?;
      if (name != null && name.trim().isNotEmpty) setState(() => _lead = name);
    } on Object {
      // A missing roster entry cannot establish who is handling the work.
    }
  }

  Future<void> _loadDetail(String workId, {bool select = true}) async {
    if (!mounted) return;
    final int serial = ++_detailSerial;
    setState(() {
      _error = null;
      _detailLoading = true;
      if (select) {
        _selectedId = workId;
        _creating = false;
        _detail = null;
        _lead = null;
        _draft.clear();
      }
    });
    try {
      final RpcValues result = await widget.request(
        'work.read',
        <String, Object?>{'workId': workId},
      );
      if (!mounted || serial != _detailSerial) return;
      if (result['found'] != true) {
        setState(() {
          _detail = null;
          _detailLoading = false;
          _error = '这件工作已不存在。';
        });
        return;
      }
      if (result['workId'] != workId) throw LocalRpcError.invalidResult;
      final String text = result['text'] as String? ?? '';
      if (_drafts[workId] == text) {
        _drafts.remove(workId);
        _baseText.remove(workId);
      }
      setState(() {
        if (_detail?['owner'] != result['owner']) _lead = null;
        _detail = result;
        // A delivered run may now be the document itself. Its vanished
        // thread must no longer consume the next Back or Escape.
        if (result['stage'] == 'done' && _lastThread != null) {
          final links = _links(workId);
          if (links.readResult != null &&
              !links.threads.any((item) => item.id == _lastThread)) {
            _threadId = _lastThread = null;
          }
        }
        _followWork(result);
        _detailLoading = false;
        _error = null;
      });
      final owner = result['owner'] as String?;
      if (owner != null &&
          owner.isNotEmpty &&
          owner != 'desktop-owner' &&
          _links(workId).leadName == null) {
        unawaited(_readLead(owner, serial));
      }
      if (select || _selectedId == workId) {
        final value = _drafts[workId] ?? text;
        if (_draft.text != value) _draft.text = value;
      }
    } on LocalRpcError catch (error) {
      if (!mounted || serial != _detailSerial) return;
      setState(() {
        _detailLoading = false;
        _error = _rpcMessage(error);
      });
    } on Object {
      if (!mounted || serial != _detailSerial) return;
      setState(() {
        _detailLoading = false;
        _error = '读取这件工作失败，请稍后重试。';
      });
    }
  }

  Future<void> _select(String workId, {String? threadId}) async {
    if (_busy) return;
    _workFocus.requestFocus();
    if (_creating) _creatingDraft = _draft.text;
    _creating = false;
    final bool alreadyLoaded = _selectedId == workId && _detail != null;
    setState(() {
      _selectedId = workId;
      _threadId = threadId;
      _historicalRevision = null;
      if (!alreadyLoaded || threadId != null) _lastThread = threadId;
      _compactDetail = true;
      _notice = null;
      _error = null;
    });
    if (alreadyLoaded) {
      _draft.text = _drafts[workId] ?? _detail!['text'] as String? ?? '';
      return;
    }
    await _loadDetail(workId);
  }

  void _startCreating() {
    if (_busy) return;
    _detailSerial++;
    setState(() {
      _lastThread = _threadId = null;
      _historicalRevision = null;
      _detailLoading = false;
      _selectedId = null;
      _creating = true;
      _compactDetail = true;
      _detail = null;
      _notice = null;
      _error = null;
    });
    if (_creatingDraft.isEmpty && _parkedDrafts.isNotEmpty) {
      _creatingDraft = _parkedDrafts.removeLast();
    }
    _draft.value = TextEditingValue(
      text: _creatingDraft,
      selection: TextSelection.collapsed(offset: _creatingDraft.length),
    );
    _draftFocus.requestFocus();
  }

  void _backToList() {
    if (_threadId != null) {
      _showThread(null);
      return;
    }
    _workFocus.requestFocus();
    setState(() {
      if (_creating) {
        _creatingDraft = _draft.text;
        _creating = false;
      }
      _compactDetail = false;
      _notice = null;
      _error = null;
    });
  }

  void _draftChanged(String value) {
    if (_creating) {
      _creatingDraft = value;
    } else if (_selectedId != null) {
      if (value == _detail?['text']) {
        _drafts.remove(_selectedId!);
        _baseText.remove(_selectedId!);
      } else {
        _baseText.putIfAbsent(
          _selectedId!,
          () => _detail?['text'] as String? ?? '',
        );
        _drafts[_selectedId!] = value;
      }
    }
    _redraw();
  }

  Future<void> _createWork() async {
    final String text = _draft.text.trim();
    if (_busy) return;
    if (text.characters.length > 8000) {
      setState(() => _error = '请把交办内容缩短到 8000 字以内。');
      return;
    }
    if (text.isEmpty) {
      setState(() => _error = '请先写下这件工作要做什么。');
      return;
    }
    final String workId = _uuid.v4();
    await _intent(
      action: 'create',
      workId: workId,
      expectedVersion: 0,
      text: text,
      onSuccess: () async {
        _drafts[workId] = text;
        _filter = _WorkFilter.current;
        _search.clear();
        _creatingDraft = '';
        _creating = false;
        _selectedId = workId;
        await _reloadAfterMutation();
        await _loadDetail(workId, select: false);
      },
    );
  }

  Future<void> _saveDetail() async {
    final String? workId = _selectedId;
    final RpcValues? detail = _detail;
    final String text = _draft.text.trim();
    if (workId == null ||
        detail == null ||
        _busy ||
        detail['stopped'] == true ||
        detail['stage'] != 'open' ||
        !_drafts.containsKey(workId)) {
      return;
    }
    if (text.length > 32768) {
      setState(() => _error = '交办内容过长，请缩短后再保存。草稿已保留。');
      return;
    }
    if (text.isEmpty) {
      setState(() => _error = '工作内容不能为空。');
      return;
    }
    final base = _baseText[workId];
    final current = detail['text'] as String? ?? '';
    if (base != null && base != current) {
      final replace = await AppConfirmDialog.show(
        context,
        title: '交办内容有更新',
        content: '最新内容：\n$current\n\n要用当前草稿替换这份更新吗？',
        confirmLabel: '用草稿替换',
        cancelLabel: '保留草稿',
      );
      if (!mounted ||
          replace != true ||
          _selectedId != workId ||
          _draft.text.trim() != text) {
        return;
      }
    }
    await _intent(
      action: 'update',
      workId: workId,
      expectedVersion: detail['version'] as int,
      text: text,
      onSuccess: () async {
        _drafts[workId] = text;
        await _reloadAfterMutation();
        await _loadDetail(workId, select: false);
      },
    );
  }

  Future<void> _workAction(String action) async {
    final String? workId = _selectedId;
    final RpcValues? detail = _detail;
    if (workId == null || detail == null || _busy) return;
    await _intent(
      action: action,
      workId: workId,
      expectedVersion: detail['version'] as int,
      onSuccess: () async {
        await _reloadAfterMutation();
        await _loadDetail(workId, select: false);
      },
    );
  }

  Future<void> _reloadAfterMutation() async {
    _watchSerial++;
    final int serial = ++_loadSerial;
    try {
      final RpcValues result = await widget.request(
        'work.read',
        const <String, Object?>{'limit': 200},
      );
      if (!mounted || serial != _loadSerial) return;
      setState(() {
        _loading = false;
        _revision = result['revision'] as int;
        _cursor = result['cursor'] as int?;
        _offline = false;
        _items
          ..clear()
          ..addAll((result['items'] as List).cast<RpcValues>());
      });
    } on Object {
      if (mounted && serial == _loadSerial) {
        setState(() {
          _loading = false;
          _offline = true;
        });
      }
    }
    if (mounted && widget.watch) _watch();
  }

  Future<void> _intent({
    required String action,
    required String workId,
    required int expectedVersion,
    String? text,
    required Future<void> Function() onSuccess,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final RpcValues result = await widget.request(
        'work.intent',
        <String, Object?>{
          'operationId': _uuid.v4(),
          'expectedVersion': expectedVersion,
          'workId': workId,
          'action': action,
          'text': ?text,
        },
      );
      final String outcome = result['outcome'] as String? ?? '';
      if (outcome == 'applied' || outcome == 'duplicate') {
        await onSuccess();
        if (mounted) setState(() => _notice = _actionNotice(action));
      } else if (outcome == 'stale' || outcome == 'conflict') {
        if (mounted && _selectedId != null) {
          await _loadDetail(_selectedId!, select: false);
        }
        if (mounted) setState(() => _error = '这件工作已经更新。草稿已保留，请核对最新要求后再保存。');
      } else {
        if (mounted) {
          setState(() => _error = _failureMessage(action, result['reason']));
        }
      }
    } on LocalRpcError catch (error) {
      if (mounted) setState(() => _error = _rpcMessage(error));
    } on Object {
      if (mounted) setState(() => _error = '后台没有确认这次操作，请重试。');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        while (_pendingNavigation.isNotEmpty) {
          _pendingNavigation.removeAt(0)();
        }
      }
    }
  }

  static String _actionNotice(String action) => switch (action) {
    'create' => '工作已创建。',
    'update' => '修改已保存。',
    'pause' => '这件工作已暂停。',
    'resume' => '已继续这件工作。',
    'cancel' => '这件工作已取消。',
    'complete' => '已标记完成。',
    'reopen' => '这件工作已重新打开。',
    _ => '已完成。',
  };

  static String _failureMessage(String action, Object? reason) {
    if (reason == 'paused') return '新工作已暂停，先恢复后再创建。';
    if (reason == 'incomplete') return '还有材料或核对未完成，暂时不能结束。';
    if (reason == 'frozen') return '这件工作当前已暂停或结束，不能直接修改。';
    if (reason == 'decision') return '还有待回答的问题，先把问题处理完。';
    if (reason == 'missing-text') return '请填写工作内容。';
    return '这次没有完成，请检查当前状态后再试。';
  }

  static String _rpcMessage(LocalRpcError error) => switch (error) {
    LocalRpcError.tooLarge => '内容超出单次传送大小，请缩短后再试。草稿已保留。',
    LocalRpcError.timeout => '后台回应超时，请稍后重试。',
    LocalRpcError.denied || LocalRpcError.forbidden => '当前连接不能执行这项操作。',
    LocalRpcError.conflict => '内容已经更新，请核对后再试。',
    LocalRpcError.invalidParams || LocalRpcError.invalidResult => '这次请求没有通过核对。',
    _ => '后台暂时没有回应，请稍后重试。',
  };

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool split = DesktopPaneKind.assignments.fits(
          context,
          constraints.maxWidth,
        );
        final host = DesktopPaneHost.of(context);
        final detail = _creating || _selectedId != null;
        final inDetail = !split && (_creating || (_compactDetail && detail));
        return CallbackShortcuts(
          bindings: {
            ...DesktopKeyScope.bindings(context, {
              DesktopAction.create: _startCreating,
              DesktopAction.find: () {
                if (_busy) return;
                if (_threadId != null) _showThread(null);
                if (inDetail) _backToList();
                if (split && host?.expanded == false) {
                  host!.showDirectory();
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _searchFocus.requestFocus();
                  });
                } else {
                  _searchFocus.requestFocus();
                }
              },
              if (_threadId == null && detail && (inDetail || split))
                DesktopAction.save: _creating
                    ? _createWork
                    : () => _saveDetail(),
            }),
            const SingleActivator(LogicalKeyboardKey.escape): () {
              if (_busy) return;
              if (_searchFocus.hasFocus && _search.text.isNotEmpty) {
                setState(_search.clear);
              } else if (_threadId != null || _creating || inDetail) {
                _backToList();
              } else if (split) {
                _closeDetail();
              }
            },
          },
          child: Focus(
            focusNode: _workFocus,
            autofocus: true,
            child: DesktopPanes(
              kind: DesktopPaneKind.assignments,
              directory: split ? Builder(builder: _listPane) : null,
              child: Builder(
                builder: (inner) {
                  if (!split && !inDetail) return _listPane(inner);
                  return detail
                      ? _detailSurface(inner, compact: !split)
                      : _overview(inner);
                },
              ),
            ),
          ),
        );
      },
    );
  }
}
