import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/partner/material_collection_request.dart';
import '../../core/partner/material_insert_intent.dart';
import '../../core/partner/persona_keys.dart';
import '../../remote/partner_link/partner_chat_attachment.dart';
import '../../remote/partner_link/partner_link_base.dart'
    show PartnerLinkRefusal;
import '../../core/partner/present_result.dart';
import '../../core/partner/todo_batch.dart';
import '../../ui/partner/partner_conversation_activity.dart';
import '../../ui/partner/partner_delivery_message.dart';
import '../../ui/partner/partner_todo_preview.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/todo_creation_settings.dart';
import '../../core/partner/companion_profile.dart';
import 'desktop_identity.dart';
import '../../present/companion_look_sync.dart';
import '../../ui/partner/partner_context_anchor.dart';
import '../../ui/partner_write_flow.dart';
import '../../writechain/confirm_card.dart';
import '../local_rpc.dart';
import 'desktop_note_display.dart';
import '../partner/desktop_partner_page.dart';
import '../personal/desktop_task_rpc.dart';
import '../windows_launch.dart';
import 'desktop_collection_messages.dart';
import 'desktop_documents.dart';
import 'desktop_attention.dart';
import 'desktop_tray_alert.dart';
import '../desktop_shell.dart';
import 'desktop_model.dart';
import '../../widgets/common/partner_model_manager.dart';
import '../../widgets/common/partner_model_picker.dart';
import '../storage_root.dart' show DesktopChannel;
import 'desktop_office.dart';

part 'desktop_plan_messages.dart';
part 'desktop_live_identity.dart';
part 'desktop_window_upload.dart';
part 'desktop_todo_dialog.dart';
part 'desktop_todo_edit.dart';

/// The background service owns all durable state. Sending and reading are
/// independent so closing a window does not abandon an accepted turn.
class DesktopLiveSession extends ChangeNotifier {
  DesktopLiveSession({
    required this.configured,
    required this.configure,
    this.models,
    this.channel = desktopChannel,
  });
  final DesktopChannel channel;
  final ModelCommand? models;

  factory DesktopLiveSession.windows() {
    final access = DesktopModelAccess.forChannel(desktopChannel);
    return DesktopLiveSession(
      configured: () async => await access.client() != null,
      configure: access.openManager,
      models: access.localModels,
    );
  }

  final Future<bool> Function() configured;
  final Future<bool> Function(BuildContext context) configure;
  CompanionProfile _profile = CompanionProfile.defaultFor(
    PartnerPersonaKeys.dafeiyu,
  );
  String get persona => _profile.personaKey;
  String get name => _profile.displayName;
  Widget get avatar => DesktopIdentity.avatar(_profile);

  Future<void> editIdentity(
    BuildContext context, {
    bool switching = false,
  }) async {
    if (!ready || _loading || _sending || _pending || _deciding.isNotEmpty) {
      return;
    }
    final epoch = _epoch;
    final next = await DesktopIdentity.edit(
      context,
      _profile,
      switching: switching,
    );
    if (next == null || epoch != _epoch) return;
    await _applyIdentity(next, epoch, local: true);
  }

  void _identityChanged() => notifyListeners();

  DesktopNotesConnection? _connection;
  RemotePersonalStore? personal;
  DesktopOffice? office;
  DesktopShellController? shell;
  DesktopAttention? attention;
  Future<void> Function()? remoteReady;
  List<PartnerMessage> history = const [];
  final _plans = <String, RpcValues>{};
  final _deciding = <String>{};
  List<RpcValues> _items = const [];
  Completer<void>? _queuedRefresh;
  int? _todoReplyVersion;
  String? _revisedPlan, _editWarning;
  bool _showingTodo = false;

  void _noticeTodoRevision() => notifyListeners();

  void _project() {
    history = displayDeliveries([
      for (final item in _items)
        (
          id: item['id'] as String? ?? '',
          first: item['deliveryFirst'] as int?,
          count: item['deliveryCount'] as int?,
          message: _projectMessage(
            item,
            _plans[item['planId']],
            _deciding.contains(item['planId']),
            _feedback[item['planId']],
            persona,
          ),
        ),
    ]);
  }

  Future<bool> decide(String id, bool confirm, {String? deadlineHash}) async {
    final source = _connection;
    final plan = _plans[id];
    if (source == null ||
        plan == null ||
        plan['status'] != 'pending' ||
        !_deciding.add(id)) {
      return false;
    }
    final epoch = _epoch;
    _project();
    notifyListeners();
    try {
      final receipt = await source.request(
        deadlineHash == null ? 'companion.decide' : 'companion.todoTimer',
        {
          'personaId': persona,
          'operationId': const Uuid().v4(),
          'planId': id,
          'expectedVersion': plan['version'],
          'action': deadlineHash != null
              ? 'elapsed'
              : confirm
              ? 'confirm'
              : 'cancel',
          'payloadHash': ?deadlineHash,
        },
      );
      if (epoch != _epoch || receipt['status'] != 'committed') return false;
      return true;
    } catch (_) {
      if (epoch == _epoch) notice = '暂时无法核对执行结果，请刷新对话。';
      return false;
    } finally {
      if (epoch == _epoch) {
        _deciding.remove(id);
        _plans.remove(id);
        await refresh();
        if (epoch == _epoch &&
            const {'work', 'revise'}.contains(plan['kind'])) {
          await syncInbox();
        }
      }
    }
  }

  Future<String> undoBatch(String id) async {
    final plan = _plans[id];
    if (plan == null ||
        plan['status'] != 'committed' ||
        plan['items'] is! List ||
        plan['undoUntil'] is! int ||
        (plan['undoUntil'] as int) <= DateTime.now().millisecondsSinceEpoch) {
      return '撤销时间已过，请到我的待办中查看。';
    }
    final count = (plan['items'] as List).length;
    final epoch = _epoch;
    final source = _connection;
    if (source == null || !ready || !_deciding.add(id)) {
      return '未能送达撤销请求，请回原对话核对。';
    }
    try {
      final receipt = await source.request('companion.decide', {
        'personaId': persona,
        'operationId': const Uuid().v4(),
        'planId': id,
        'expectedVersion': 3,
        'action': 'undo',
      });
      if (epoch != _epoch ||
          receipt['planId'] != id ||
          receipt['status'] != 'undone') {
        return '请刷新对话核对撤销结果。';
      }
      final removed = (receipt['removedIds'] as List).length;
      return '已撤销 $removed 项待办。${count == removed ? '' : '另有 ${count - removed} 项已变动，未撤销。'}';
    } on LocalRpcError catch (error) {
      if (error == LocalRpcError.conflict) return '无法撤销，请核对待办和撤销时限。';
      return '暂时无法核对撤销结果，请刷新对话。';
    } catch (_) {
      return '暂时无法核对撤销结果，请刷新对话。';
    } finally {
      if (_epoch == epoch) {
        _deciding.remove(id);
        _plans.remove(id);
        await refresh();
      }
    }
  }

  // Only the latest agreement for a job follows its live delivery state.
  final _feedback = <String, String>{};
  int? _lastBoard;
  bool _running = false;
  Map<String, String> _tracked = const {};

  Future<void> _syncProgress() async {
    final source = _connection;
    if (source == null || !ready) return;
    final jobs = <String, String>{};
    for (final message in _items.reversed) {
      final id = message['planId'];
      final plan = _plans[id];
      if (id is String &&
          plan?['status'] == 'committed' &&
          const {'work', 'revise'}.contains(plan?['kind']) &&
          plan?['recordId'] is String) {
        jobs.putIfAbsent(plan!['recordId'] as String, () => id);
        if (jobs.length >= 8) break;
      }
    }
    if (jobs.isEmpty) {
      if (_running) {
        _running = false;
        notifyListeners();
      }
      return;
    }
    final epoch = _epoch;
    final target = persona;
    final items = _items;
    bool current() =>
        _epoch == epoch && persona == target && identical(items, _items);
    try {
      final board = await source.request('work.read', const {'limit': 1});
      if (!current()) return;
      final revision = board['revision'] as int;
      if (revision == _lastBoard &&
          jobs.length == _tracked.length &&
          jobs.entries.every((entry) => _tracked[entry.key] == entry.value)) {
        return;
      }
      final next = <String, String>{};
      var finished = false, running = false;
      for (final entry in jobs.entries) {
        final data = await source.request('runs.read', {'workId': entry.key});
        if (!current()) return;
        final row = (data['items'] as List)
            .cast<RpcValues>()
            .where((r) => r['revision'] == data['currentRevision'])
            .firstOrNull;
        final done = data['hasResults'] == true;
        if (!done && row?['state'] == 'running') running = true;
        final status = done
            ? _readyMessage
            : switch (row?['state']) {
                'running' => '正在整理材料，做好后我会把成品放在这里。',
                'failed' || 'interrupted' => row?['message'] as String?,
                'delivered' => '暂时无法核实这版成品，请打开交办查看。',
                _ => null,
              };
        if (status != null) next[entry.value] = status;
        if (done &&
            _tracked[entry.key] == entry.value &&
            _feedback[entry.value] != _readyMessage) {
          finished = true;
        }
      }
      _running = running;
      _lastBoard = revision;
      _tracked = jobs;
      _feedback
        ..clear()
        ..addAll(next);
      _project();
      if (finished) unawaited(attention?.alert(DesktopTrayAlert.completed));
      notifyListeners();
    } catch (_) {
      // 原回执留在消息中，失联时不让上次的执行状态一直占着席位。
      if (current() && _running) {
        _running = false;
        _lastBoard = null;
        notifyListeners();
      }
    }
  }

  static const _readyMessage = '成品已经核对好，打开这件事就能查看和保存。';
  Timer? _poll, _inbox;
  int phonePending = 0;
  int personalRevision = 0;
  int _lastDecision = 0;
  bool _paired = false;

  Future<void> _updates(DesktopNotesConnection source, int epoch) async {
    final target = persona;
    try {
      final rev = await source.request('companion.activity', {
        'personaId': target,
      });
      if (_epoch != epoch || persona != target) return;
      _paired = rev['linked'] == true;
      if (rev['tasks'] is int && rev['tasks'] != personalRevision) {
        personalRevision = rev['tasks'] as int;
        notifyListeners();
      }
      final next = rev['decisions'] as int? ?? 0;
      if ((next != _lastDecision ||
              (rev['chat'] is int && (rev['chat'] as int) > _version)) &&
          !_sending) {
        if (next != _lastDecision) {
          _plans.removeWhere(
            (_, p) => p['items'] != null && p['status'] == 'committed',
          );
        }
        _lastDecision = next;
        await refresh();
      }
    } catch (_) {
      // 切换后台连接时保留原来的阅读位置。
    }
  }

  Future<void> syncInbox() async {
    final source = _connection;
    if (source == null || !ready) return;
    _inbox?.cancel();
    final epoch = _epoch;
    try {
      await _updates(source, epoch);
      if (epoch != _epoch) return;
      await _syncProgress();
      if (epoch != _epoch) return;
      final reply = await source.request('phone.pending', const {});
      if (epoch != _epoch) return;
      final count = reply['count'] as int;
      if (count != phonePending) {
        if (count > phonePending) {
          unawaited(attention?.alert(DesktopTrayAlert.confirmation));
        }
        phonePending = count;
        notifyListeners();
      }
    } catch (_) {
      // A lost reply cannot acknowledge or dismiss a pending request.
    } finally {
      if (epoch == _epoch) {
        _inbox?.cancel();
        _inbox = Timer(
          Duration(seconds: _running || _paired ? 3 : 12),
          syncInbox,
        );
      }
    }
  }

  int _version = 0, _epoch = 0;
  bool _pending = false, _loading = false, _polling = false, _sending = false;
  bool _hasModel = false;
  String? notice;
  ({String body, String id, int version})? _retry;

  bool get pending => _pending;
  bool get ready => _connection?.ready == true;
  bool get hasModel => _hasModel;
  String? get seatStatus => PartnerConversationActivity.read(
    history,
    pending: _pending,
    running: _running,
    connected: ready && !_loading && notice == null,
  ).label;

  String get status {
    if (!ready) return '等待打开本机资料';
    if (_loading) return '正在接续对话';
    if (_pending) return '正在思考';
    if (!_hasModel) return '选择对话模型';
    return '在这里';
  }

  final _looks = CompanionLookSync();
  Timer? _lookPoll;
  void disconnect() {
    _lookPoll?.cancel();
    _lookPoll = null;
    ++_epoch;
    _todoReplyVersion = null;
    _revisedPlan = _editWarning = null;
    _inbox?.cancel();
    phonePending = 0;
    personalRevision = 0;
    _lastDecision = 0;
    _paired = false;
    _poll?.cancel();
    _connection = null;
    personal = null;
    unawaited(office?.tools.close());
    office = null;
    attention?.dispose();
    attention = null;
    _version = 0;
    _loading = _polling = _pending = _sending = _hasModel = false;
    notice = null;
    _retry = null;
    history = const [];
    _items = const [];
    _plans.clear();
    _feedback.clear();
    _tracked = const {};
    _lastBoard = null;
    _running = false;
    _deciding.clear();
    _queuedRefresh?.complete();
    _queuedRefresh = null;
  }

  @override
  void dispose() {
    disconnect();
    super.dispose();
  }

  Future<void> attach(DesktopNotesConnection connection) async {
    if (identical(_connection, connection)) return;
    disconnect();
    final epoch = _epoch;
    _connection = connection;
    personal = RemotePersonalStore.byRequest(connection.request);
    if (shell case final platform?) {
      final alerts = attention = DesktopAttention(platform);
      alerts.addListener(() {
        if (epoch == _epoch) notifyListeners();
      });
      unawaited(alerts.start(connection));
    }
    office = DesktopOffice(
      connection.request,
      () {
        if (epoch == _epoch) notifyListeners();
      },
      () => remoteReady?.call() ?? Future<void>.value(),
      ensureModel: (context) async {
        if (epoch != _epoch || !ready) return false;
        if (!await configured()) {
          if (!context.mounted || epoch != _epoch) return false;
          return chooseModel(context);
        }
        return epoch == _epoch && ready;
      },
    );
    await retry();
  }

  String _profileText(CompanionProfile data) => jsonEncode({
    '伙伴称呼': data.displayName,
    '代词': data.pronoun,
    if (data.userNotes.trim().isNotEmpty) '相处偏好': data.userNotes,
  });

  Future<void> _publishProfiles(int epoch) async {
    final link = _connection;
    if (link == null || shell == null) return;
    for (final profile in DesktopIdentity.profiles) {
      if (epoch != _epoch) return;
      try {
        await link.request('companion.preferences', {
          'personaId': profile.personaKey,
          'preferences': _profileText(profile),
        });
      } catch (_) {
        if (epoch == _epoch) notice = '暂时无法更新接续对话的称呼和偏好。';
      }
    }
  }

  Future<void> retry() async {
    if (!ready) return;
    final epoch = _epoch;
    _loading = true;
    if (shell != null) {
      try {
        // The identity is required for chat. Local artwork may be on a slow volume.
        final saved = await DesktopIdentity.loadProfile();
        if (epoch != _epoch) return;
        _profile = saved;
        unawaited(_look(epoch, refreshLocal: true));
        _lookPoll ??= Timer.periodic(
          const Duration(seconds: 30),
          (_) => unawaited(_look(epoch)),
        );
        await _publishProfiles(epoch);
      } catch (_) {
        if (epoch != _epoch) return;
        notice = '暂时无法读取伙伴档案。';
        _loading = false;
        notifyListeners();
        return;
      }
    }
    try {
      final hasModel = await configured();
      if (_epoch == epoch) _hasModel = hasModel;
    } catch (_) {
      if (_epoch == epoch) _hasModel = false;
    }
    if (_epoch == epoch) await refresh();
    if (_epoch == epoch) unawaited(syncInbox());
  }

  Future<bool> ensureModel(BuildContext context) async {
    if (_hasModel) return true;
    final epoch = _epoch;
    final available = await configured();
    if (epoch != _epoch || !context.mounted || !ready) return false;
    if (!available) return chooseModel(context);
    _hasModel = true;
    notifyListeners();
    return true;
  }

  Future<bool> chooseModel(BuildContext context) async {
    final command = models;
    if (command == null) return editModel(context);
    final epoch = _epoch;
    if (!await PartnerModelPicker.open(context, command, desktop: true) ||
        epoch != _epoch) {
      return false;
    }
    final model = await configured();
    if (epoch != _epoch) return false;
    _hasModel = model;
    notifyListeners();
    return model;
  }

  Future<bool> editModel(BuildContext context) async {
    final epoch = _epoch;
    if (!await configure(context) || epoch != _epoch) return false;
    final model = await configured();
    if (epoch != _epoch) return false;
    _hasModel = model;
    notice = null;
    notifyListeners();
    return model;
  }

  void _later() {
    _poll?.cancel();
    _poll = Timer(const Duration(milliseconds: 650), refresh);
  }

  Future<void> refresh() async {
    final source = _connection;
    if (source == null) return;
    if (_polling) {
      // 确认期间可能已有旧版本在读。请求者必须等到下一次回读才看见本次结果。
      return (_queuedRefresh ??= Completer<void>()).future;
    }
    final epoch = _epoch;
    _polling = true;
    try {
      final target = persona;
      final page = await source.request('chat.read', {
        'personaId': persona,
        'chatId': 'main',
        'limit': 80,
      });
      if (_epoch != epoch || target != persona) return;
      final version = page['version'] as int;
      if (version < _version) return;
      final items = (page['items'] as List).cast<RpcValues>();
      final keys = items.map((e) => e['planId']).whereType<String>().toSet();
      _plans.removeWhere((k, _) => !keys.contains(k));
      var missing = false;
      for (final id in keys) {
        if (_deciding.contains(id) ||
            const {
              'cancelled',
              'undone',
              'committed',
              'failed',
            }.contains(_plans[id]?['status'])) {
          continue;
        }
        try {
          final plan = await source.request('companion.plan', {
            'planId': id,
            'personaId': target,
          });
          if (_epoch != epoch || target != persona) return;
          if (plan['planId'] != id) throw const FormatException();
          _plans[id] = plan;
        } catch (_) {
          if (_epoch != epoch) return;
          missing = true;
        }
      }
      _items = items;
      _project();
      _version = version;
      if (_pending && page['pending'] != true && page['error'] == null) {
        unawaited(attention?.alert(DesktopTrayAlert.reply));
      }
      _pending = page['pending'] == true;
      notice = page['error'] as String? ?? (missing ? '部分草稿暂时无法读取。' : null);
      if (_pending || _plans.values.any((e) => e['status'] == 'confirming')) {
        _later();
      }
    } catch (_) {
      if (_epoch != epoch) return;
      notice = '对话暂时无法读取，请检查本机服务。';
      if (_pending) _later();
    } finally {
      if (_epoch == epoch) {
        _loading = _polling = false;
        final queued = _queuedRefresh;
        _queuedRefresh = null;
        notifyListeners();
        if (queued != null) {
          queued.complete(refresh());
        }
      }
    }
  }

  Future<bool> send(
    DesktopPartnerDraft draft, {
    Map<String, String> originals = const {},
  }) async {
    final source = _connection;
    if (source == null || !ready || _loading) {
      throw const DesktopSendNotice('对话还在准备中，请稍后发送。');
    }
    if (_sending || _pending) throw const DesktopSendNotice('等这条回复回来，就可以继续发送。');
    final epoch = _epoch;
    _sending = true;
    try {
      final upload = await _windowMaterials(draft);
      final attachments = upload.source;
      if (epoch != _epoch) return false;
      final text = [
        if (draft.reference != null) '引用「${draft.reference}」',
        for (final name in originals.values) '原稿「$name」',
        if (upload.bytes == null)
          for (final a in draft.attachments) '附件「${a.name}」',
        if (upload.bytes != null && draft.text.isEmpty) '请查看附件。',
        if (draft.text.isNotEmpty) draft.text,
      ].join('\n');
      if (text.trim().isEmpty) return false;
      final fields = <String, Object?>{
        'chatId': 'main',
        'workId': ?draft.workId,
        if (originals.isNotEmpty) 'fileIds': originals.keys.toList(),
        'personaId': persona,
        'preferences': _profileText(_profile),
        'text': text,
        if (attachments.isNotEmpty) 'sourceText': attachments,
        'uploadDigest': ?upload.digest,
      };
      final body = jsonEncode(fields);
      if (utf8.encode(body).length > 60000 ||
          text.length > 32768 ||
          attachments.length > 32768) {
        throw const DesktopSendNotice('消息或附件内容太长，请分开发送或选取需要的部分。');
      }
      final retrying = _retry?.body == body;
      final op = retrying
          ? _retry!
          : (body: body, id: const Uuid().v4(), version: _version);
      _retry = op;
      if (upload.bytes case final bytes?) {
        await _sendWindowMaterials(
          source,
          persona,
          op.id,
          bytes,
          () => epoch == _epoch,
        );
        if (epoch != _epoch) return false;
      }
      final receipt = await source.request('chat.send', {
        ...fields,
        'operationId': op.id,
        'expectedVersion': op.version,
      });
      if (epoch != _epoch) return false;
      _retry = null;
      if (receipt['operationId'] != op.id || receipt['accepted'] != true) {
        await refresh();
        return false;
      }
      // Only the response to this window's fresh send may trigger a preview.
      _todoReplyVersion =
          !retrying &&
              draft.reference == null &&
              draft.workId == null &&
              draft.attachments.isEmpty &&
              originals.isEmpty
          ? op.version + 2
          : null;
      _pending = true;
      notice = null;
      notifyListeners();
      _later();
      await refresh();
      return true;
    } on LocalRpcError catch (e) {
      if (epoch == _epoch) {
        if (e == LocalRpcError.conflict) _retry = null;
        await refresh();
      }
      return false;
    } finally {
      if (epoch == _epoch) _sending = false;
    }
  }
}
