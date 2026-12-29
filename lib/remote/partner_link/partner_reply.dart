import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_transport.dart';
import 'partner_work_action.dart';
import 'partner_work_preview.dart';

const _prefix = 'lingpartner.work.reply.v1 ';
const _timeout = Duration(seconds: 6);
final _digest = RegExp(r'^[0-9a-f]{64}$');
final _controls = RegExp(
  r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
);

String _hash(Object data) =>
    sha256.convert(utf8.encode(jsonEncode(data))).toString();

int _positive(Object? value) {
  if (value is! int || value < 1 || value > 0x7fffffff) partnerLinkInvalid();
  return value;
}

int _time(Object? value) {
  final time = partnerLinkMillis(value);
  if (time == null || time <= 0) partnerLinkInvalid();
  return time;
}

/// 一次邀请只能补充一句话。无执行、审批或替换要求的字段。
enum PartnerReplyFailure implements Exception { stale, conflict }

final class PartnerQuestion {
  const PartnerQuestion._(
    this._pair,
    this.id,
    this.workId,
    this.version,
    this.rev,
    this.text,
    this.askedAt,
    this.answeredAt,
  );

  final String _pair;
  final String id, workId, text;
  final int version, rev, askedAt;
  final int? answeredAt;

  // 8 条中文问题及全部元数据仍能放进工作通道的一帧。
  static const questionLimit = 180;
  static const answerLimit = 500;

  static bool validText(String text, {required bool question}) =>
      text.isNotEmpty &&
      text.trim() == text &&
      text.length <= (question ? questionLimit : answerLimit) &&
      !_controls.hasMatch(text) &&
      utf8.decode(utf8.encode(text)) == text;

  static String content(Object? raw, {required bool question}) {
    if (raw is! String || !validText(raw, question: question)) {
      partnerLinkInvalid();
    }
    return raw;
  }

  static PartnerQuestion parse(String pair, Object? raw) {
    final map = partnerLinkObject(raw, const {
      'id',
      'workId',
      'version',
      'rev',
      'text',
      'askedAt',
      'answeredAt',
    });
    final id = partnerLinkSessionId(map['id']);
    final workId = map['workId'];
    final at = _time(map['askedAt']);
    final answered = map.containsKey('answeredAt')
        ? _time(map['answeredAt'])
        : null;
    if (!_digest.hasMatch(pair) ||
        id == null ||
        workId is! String ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(workId) ||
        (answered != null && answered < at)) {
      partnerLinkInvalid();
    }
    return PartnerQuestion._(
      pair,
      id,
      workId,
      _positive(map['version']),
      _positive(map['rev']),
      content(map['text'], question: true),
      at,
      answered,
    );
  }

  // 与本次配对、原事项、两个版次和用户实际看到的问题绑定。
  String get ticket => _hash([_pair, id, workId, version, rev, text, askedAt]);

  Map<String, Object> toJson() => {
    'id': id,
    'workId': workId,
    'version': version,
    'rev': rev,
    'text': text,
    'askedAt': askedAt,
    'answeredAt': ?answeredAt,
  };
}

/// 协议只暴露已邀请的问题和单次答复。问答共用工作预览的监听器和身份校验。
final class PartnerReplies {
  PartnerReplies(PartnerWorkPreview preview)
    : _actions = PartnerWorkActions(preview);

  final PartnerWorkActions _actions;
  String get pair => _actions.pair;
  Future<void> checkCurrent() => _actions.checkCurrent();

  Future<List<PartnerQuestion>> list(
    PartnerLinkTransportConnector connector,
  ) async {
    final result = await _exchange(connector, const {'list': true});
    final rows = result['items'];
    if (rows is! List || rows.length > PartnerWorkPreview.limit) {
      partnerLinkInvalid();
    }
    final items = [for (final row in rows) PartnerQuestion.parse(pair, row)];
    if (items.map((e) => e.id).toSet().length != items.length ||
        items.map((e) => e.workId).toSet().length != items.length) {
      partnerLinkInvalid();
    }
    return List.unmodifiable(items);
  }

  /// 返回电脑回读后的首次接收时间。丢回执时用原问题和原文重发。
  Future<int> answer(
    PartnerLinkTransportConnector connector,
    PartnerQuestion question,
    String text,
  ) async {
    if (question._pair != pair || question.answeredAt != null) {
      throw PartnerReplyFailure.stale;
    }
    final result = await _exchange(connector, {
      'id': question.id,
      'ticket': question.ticket,
      'answer': PartnerQuestion.content(text.trim(), question: false),
    });
    final at = _time(result['receivedAt']);
    if (at < question.askedAt) partnerLinkInvalid();
    return at;
  }

  Future<Map<String, Object?>> _exchange(
    PartnerLinkTransportConnector connector,
    Map<String, Object> fields,
  ) async {
    try {
      await checkCurrent();
      return await _actions.preview.withChannel(connector, (channel) async {
        await checkCurrent();
        final raw = _prefix + jsonEncode({'pair': pair, ...fields});
        await channel.send(raw).timeout(_timeout);
        final result = partnerLinkObject(
          decodePartnerLinkJson(await channel.receive(_timeout)),
          const {'proof', 'items', 'receivedAt', 'error'},
        );
        await checkCurrent();
        if (result.length != 2 || result['proof'] != _hash(raw)) {
          partnerLinkInvalid();
        }
        if (result.containsKey('error')) {
          throw switch (result['error']) {
            'stale' => PartnerReplyFailure.stale,
            'conflict' => PartnerReplyFailure.conflict,
            _ => partnerLinkInvalid(),
          };
        }
        return result;
      });
    } on PartnerReplyFailure {
      rethrow;
    } on PartnerLinkRefusal {
      rethrow;
    } on Object {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '未能收到电脑的确认。');
    }
  }

  /// 由 PartnerWorkPreview.serve(onRequest:) 调用。只把严格解析的答复交给收件箱。
  Future<bool> respond(
    PartnerLinkChannel channel,
    String raw, {
    required Future<List<PartnerQuestion>> Function() questions,
    required Future<int> Function(String id, String ticket, String answer)
    receive,
  }) async {
    if (!raw.startsWith(_prefix)) return false;
    final peer = channel.peerStatic;
    if (!channel.isReady ||
        channel.isClosed ||
        peer == null ||
        partnerLinkEncodeKey(peer) !=
            _actions.preview.credential.peerPublicKey) {
      throw const PartnerLinkRefusal(PartnerLinkCode.peerMismatch, '手机身份未核实。');
    }
    final request = partnerLinkObject(
      decodePartnerLinkJson(raw.substring(_prefix.length)),
      const {'pair', 'list', 'id', 'ticket', 'answer'},
    );
    if (request['pair'] != pair) partnerLinkInvalid();
    await checkCurrent();
    final response = <String, Object>{'proof': _hash(raw)};
    try {
      if (request.length == 2 && request['list'] == true) {
        final items = await questions().timeout(_timeout);
        if (items.length > PartnerWorkPreview.limit ||
            items.any((item) => item._pair != pair)) {
          partnerLinkInvalid();
        }
        response['items'] = [for (final item in items) item.toJson()];
      } else {
        final id = partnerLinkSessionId(request['id']);
        final ticket = request['ticket'];
        if (request.length != 4 ||
            id == null ||
            ticket is! String ||
            !_digest.hasMatch(ticket)) {
          partnerLinkInvalid();
        }
        final answer = PartnerQuestion.content(
          request['answer'],
          question: false,
        );
        response['receivedAt'] = _time(
          await receive(id, ticket, answer).timeout(_timeout),
        );
      }
    } on PartnerReplyFailure catch (failure) {
      response['error'] = failure.name;
    }
    await checkCurrent();
    await channel.send(jsonEncode(response)).timeout(_timeout);
    return true;
  }
}
