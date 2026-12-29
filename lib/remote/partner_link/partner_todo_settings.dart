import 'package:uuid/uuid.dart';

import '../../core/partner/persona_keys.dart';
import '../../core/partner/todo_batch.dart';
import 'partner_desktop_chat_protocol.dart';
import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_link_transport.dart';
import 'partner_work_preview.dart';

typedef PartnerTodoValues = Map<String, Object?>;

enum PartnerTodoMode { manual, quick, all }

/// 本人的电脑资料库是唯一保存点。未连上或未获授权时没有本地默认答复。
final class PartnerTodoPreferences {
  const PartnerTodoPreferences._(
    this.mode,
    this.seconds,
    this.version,
    this._session,
  );

  final PartnerTodoMode mode;
  final int seconds, version;
  final String _session;
}

/// 仅供显示。没有 deadline 时未计时，剩余时间为零也必须另查电脑的实际结果。
final class PartnerTodoStatus {
  const PartnerTodoStatus._(this.status, this.seconds, this.now, this.deadline);

  final String status;
  final int? seconds, now, deadline;

  Duration? get remaining {
    final end = deadline;
    if (end == null) return null;
    final left = end - (now ?? 0);
    return Duration(milliseconds: left > 0 ? left : 0);
  }
}

/// 两端都使用同一组字段约束。手机不能传账号、执行方法、截止时间或冻结内容。
abstract final class PartnerTodoWire {
  static bool validSeconds(Object? seconds) =>
      seconds is int &&
      seconds > 0 &&
      seconds <= 0x7fffffffffffffff ~/ Duration.microsecondsPerSecond;

  static PartnerTodoMode? _mode(Object? value) =>
      PartnerTodoMode.values.where((m) => m.name == value).firstOrNull;

  static void request(PartnerTodoValues data) {
    switch (data['action']) {
      case 'read':
        if (data.length != 1) partnerLinkInvalid();
      case 'save':
        final version = data['expectedVersion'];
        if (data.length != 5 ||
            !PartnerDesktopChatProtocol.validId(data['operationId']) ||
            version is! int ||
            version < 0 ||
            version == 0x7fffffffffffffff ||
            _mode(data['mode']) == null ||
            !validSeconds(data['seconds'])) {
          partnerLinkInvalid();
        }
      case 'status':
      case 'previewed':
      case 'pause':
        final version = data['chatVersion'];
        final previewed = data['action'] == 'previewed';
        final utterance = PartnerDesktopDraft.sequence(data['utteranceId']);
        if (data.length != (previewed ? 7 : 6) ||
            (previewed &&
                (utterance == null ||
                    utterance >=
                        (PartnerDesktopDraft.sequence(data['messageId']) ??
                            0))) ||
            !PartnerPersonaKeys.productionPersonas.contains(
              data['personaId'],
            ) ||
            PartnerDesktopDraft.sequence(data['messageId']) == null ||
            !PartnerDesktopChatProtocol.validId(data['planId']) ||
            !PartnerDesktopDraft.validPreview(data['previewId']) ||
            version is! int ||
            version < 0) {
          partnerLinkInvalid();
        }
      case 'revise':
        final version = data['chatVersion'];
        if (data.length != 8 ||
            !PartnerDesktopChatProtocol.validId(data['operationId']) ||
            !PartnerPersonaKeys.productionPersonas.contains(
              data['personaId'],
            ) ||
            PartnerDesktopDraft.sequence(data['messageId']) == null ||
            !PartnerDesktopChatProtocol.validId(data['planId']) ||
            !PartnerDesktopDraft.validPreview(data['previewId']) ||
            version is! int ||
            version < 0 ||
            !_validItems(data['items'])) {
          partnerLinkInvalid();
        }
      default:
        partnerLinkInvalid();
    }
  }

  static bool _validItems(Object? value) {
    try {
      TodoBatch.parse(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  static String revise(PartnerTodoValues sent, PartnerTodoValues reply) {
    if (sent['action'] != 'revise' ||
        reply.length != 6 ||
        reply['planId'] is! String ||
        !PartnerDesktopChatProtocol.validId(reply['planId']) ||
        reply['planId'] == sent['planId'] ||
        reply['previousPlanId'] != sent['planId'] ||
        reply['status'] != 'pending' ||
        reply['version'] != 1 ||
        reply['operationId'] != sent['operationId'] ||
        reply['receiptId'] != sent['operationId']) {
      partnerLinkInvalid();
    }
    return reply['planId'] as String;
  }

  static void preferences(PartnerTodoValues sent, PartnerTodoValues reply) {
    final save = sent['action'] == 'save';
    final version = reply['version'];
    if (reply.length != (save ? 5 : 3) ||
        version is! int ||
        version < 0 ||
        _mode(reply['mode']) == null ||
        !validSeconds(reply['seconds']) ||
        (version == 0 &&
            (reply['mode'] != 'manual' || reply['seconds'] != 5)) ||
        (save &&
            (reply['operationId'] != sent['operationId'] ||
                reply['receiptId'] != sent['operationId'] ||
                reply['mode'] != sent['mode'] ||
                reply['seconds'] != sent['seconds'] ||
                version != (sent['expectedVersion'] as int) + 1))) {
      partnerLinkInvalid();
    }
  }

  static PartnerTodoStatus status(
    PartnerTodoValues sent,
    PartnerTodoValues reply,
  ) {
    final state = reply['status'];
    if (!PartnerDesktopDraft.validState(state, reply['version']) ||
        reply['chatVersion'] is! int ||
        !sent.keys.every((key) => reply[key] == sent[key])) {
      partnerLinkInvalid();
    }
    if (!reply.containsKey('timer')) {
      if (reply.length != sent.length + 2) partnerLinkInvalid();
      return PartnerTodoStatus._(state as String, null, null, null);
    }
    if (reply.length != sent.length + 3 ||
        (sent['action'] != 'status' && sent['action'] != 'previewed') ||
        state != 'pending') {
      partnerLinkInvalid();
    }
    final timer = partnerLinkObject(reply['timer'], const {
      'seconds',
      'now',
      'deadline',
    });
    final seconds = timer['seconds'];
    final now = partnerLinkMillis(timer['now']);
    final deadline = timer.containsKey('deadline')
        ? partnerLinkMillis(timer['deadline'])
        : null;
    if (!validSeconds(seconds) ||
        now == null ||
        (sent['action'] == 'previewed' && deadline == null) ||
        (timer.containsKey('deadline') &&
            (deadline == null ||
                deadline - now > (seconds as int) * 1000 ||
                now - deadline > 1000))) {
      partnerLinkInvalid();
    }
    return PartnerTodoStatus._(state as String, seconds as int, now, deadline);
  }
}

/// 手机只读回电脑已保存的设置，修改须由本人操作。展示、刷新和暂停均不提交草稿。
final class PartnerTodoSettings {
  PartnerTodoSettings(
    PartnerWorkPreview preview, {
    this._connector = const PartnerLinkTcpTransportConnector(),
  }) : _exchange = PartnerDeviceExchange(preview),
       _session = preview.credential.sessionId;

  final PartnerDeviceExchange _exchange;
  final PartnerLinkTransportConnector _connector;
  final String _session;

  Future<PartnerTodoValues> _call(PartnerTodoValues request) {
    PartnerTodoWire.request(request);
    return _exchange
        .call(_connector, PartnerDeviceExchange.todoMethod, request)
        .timeout(const Duration(seconds: 30));
  }

  Future<PartnerTodoPreferences> _settings(PartnerTodoValues request) async {
    final reply = await _call(request);
    PartnerTodoWire.preferences(request, reply);
    return PartnerTodoPreferences._(
      PartnerTodoMode.values.byName(reply['mode'] as String),
      reply['seconds'] as int,
      reply['version'] as int,
      _session,
    );
  }

  Future<PartnerTodoPreferences> read() => _settings(const {'action': 'read'});

  /// 断线后优先重读。重试同一次保存时沿用原 operationId 和原版本。
  Future<PartnerTodoPreferences> save({
    required PartnerTodoPreferences previous,
    required PartnerTodoMode mode,
    required int seconds,
    String? operationId,
  }) async {
    if (previous._session != _session) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '配对已变化，请重新读取设置。',
      );
    }
    return _settings({
      'action': 'save',
      'mode': mode.name,
      'seconds': seconds,
      'expectedVersion': previous.version,
      'operationId': operationId ?? const Uuid().v4(),
    });
  }

  Future<PartnerTodoStatus> status(
    String personaId, {
    required String messageId,
    required PartnerDesktopDraft draft,
    required int chatVersion,
  }) => _timer('status', personaId, messageId, draft, chatVersion);

  Future<PartnerTodoStatus> pause(
    String personaId, {
    required String messageId,
    required PartnerDesktopDraft draft,
    required int chatVersion,
  }) => _timer('pause', personaId, messageId, draft, chatVersion);

  Future<String> revise(
    String personaId, {
    required String messageId,
    required PartnerDesktopDraft draft,
    required int chatVersion,
    required TodoBatch batch,
    required String operationId,
  }) async {
    final original = draft.batch;
    if (draft.kind != 'task' ||
        original == null ||
        draft.status != 'pending' ||
        _todoChanges(original.items, batch.items) != 1) {
      partnerLinkInvalid('只能修改原待办草稿中的一项。');
    }
    final request = <String, Object?>{
      'action': 'revise',
      'personaId': personaId,
      'messageId': messageId,
      'planId': draft.planId,
      'previewId': draft.previewId,
      'chatVersion': chatVersion,
      'items': batch.items,
      'operationId': operationId,
    };
    final reply = await _call(request);
    return PartnerTodoWire.revise(request, reply);
  }

  /// 完整预告已显示且语音回读结束后，由原配对通知电脑开始计时。
  Future<PartnerTodoStatus> previewed(
    String personaId, {
    required String utteranceId,
    required String messageId,
    required PartnerDesktopDraft draft,
    required int chatVersion,
  }) => _timer(
    'previewed',
    personaId,
    messageId,
    draft,
    chatVersion,
    utteranceId,
  );

  Future<PartnerTodoStatus> _timer(
    String action,
    String persona,
    String message,
    PartnerDesktopDraft draft,
    int version, [
    String? utteranceId,
  ]) async {
    if (draft.kind != 'task' ||
        draft.batch == null ||
        draft.status != 'pending') {
      partnerLinkInvalid();
    }
    final request = {
      'action': action,
      'personaId': persona,
      'messageId': message,
      'planId': draft.planId,
      'previewId': draft.previewId,
      'chatVersion': version,
      'utteranceId': ?utteranceId,
    };
    return PartnerTodoWire.status(request, await _call(request));
  }
}

int _todoChanges(
  List<Map<String, Object?>> before,
  List<Map<String, Object?>> after,
) {
  if (before.length != after.length) return -1;
  var changed = 0;
  for (var index = 0; index < before.length; index++) {
    final previous = before[index];
    final next = after[index];
    if (previous['title'] != next['title'] ||
        previous['body'] != next['body'] ||
        previous['start'] != next['start']) {
      changed++;
    }
  }
  return changed;
}
