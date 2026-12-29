part of 'partner_desktop_chat_protocol.dart';

/// 回执不含操作号。读原事要核对事项，提交还要核对新增轮次和最近一句原话。
abstract final class _CheckWire {
  static const _states = {
    'running',
    'answered',
    'unsent',
    'failed',
    'unknown',
    'changed',
  };
  static const _summary = {'workId', 'title', 'leadName', 'state'};
  static const _id = PartnerDesktopChatProtocol.validId;
  static const _text = PartnerDesktopChatProtocol.validText;
  static bool _count(Object? n) => n is int && n >= 0;
  static bool _label(Object? s) =>
      partnerLinkLabel(s, max: 32768)?.trim().isNotEmpty == true;
  static bool _strings(Object? list) =>
      list is List && list.every(_label) && list.toSet().length == list.length;

  static void request(_Values p) {
    final op =
        partnerLinkSessionId(p['operationId']) != null &&
        _text(p['text'], limit: 2000);
    final before = p['before'];
    final valid = switch (p['action']) {
      'list' => p.length == 1 || p.length == 2 && _id(before),
      'models' => p.length == 2 && _id(p['rootId']),
      'read' =>
        _id(p['workId']) &&
            (p.length == 2 || p.length == 3 && before is int && before > 1),
      'follow' =>
        p.length == 6 &&
            p['sameSession'] is bool &&
            op &&
            _id(p['workId']) &&
            _count(p['turn']),
      'start' =>
        op &&
            _id(p['rootId']) &&
            _label(p['workspace']) &&
            _label(p['model']) &&
            _label(p['effort']) &&
            (p.length == (p['shareRules'] == true ? 9 : 8) &&
                    _label(p['newLead']) &&
                    _text(p['newLead'], limit: 40) ||
                p.length == (p['shareRules'] == true ? 10 : 9) &&
                    _id(p['leadId']) &&
                    _count(p['leadVersion'])),
      _ => false,
    };
    if (!valid) partnerLinkInvalid();
  }

  static Iterable<_Values> _rows(
    Object? raw,
    Set<String> keys, [
    String? unique,
  ]) sync* {
    if (raw is! List) partnerLinkInvalid();
    final seen = <Object?>{};
    for (final row in raw) {
      if (row is! _Values ||
          row.length != keys.length ||
          !keys.containsAll(row.keys) ||
          (unique != null && !seen.add(row[unique]))) {
        partnerLinkInvalid();
      }
      yield row;
    }
  }

  static bool _item(_Values row) =>
      _id(row['workId']) &&
      _text(row['title']) &&
      _label(row['leadName']) &&
      _states.contains(row['state']);

  static void reply(_Values p, _Values r) {
    if (r.containsKey('error')) {
      final message = r['error'];
      if (r.length != 1 ||
          !_text(message, limit: 500) ||
          !RegExp(r'[\u3400-\u9fff]').hasMatch(message as String)) {
        partnerLinkInvalid();
      }
      return;
    }
    switch (p['action']) {
      case 'list':
        if (r.length != 3 ||
            !_rows(r['roots'], const {'id', 'name', 'path'}, 'id').every(
              (e) => _id(e['id']) && _label(e['name']) && _label(e['path']),
            ) ||
            !_rows(r['leads'], const {
              'id',
              'name',
              'version',
              'workspaces',
            }, 'id').every(
              (e) =>
                  _id(e['id']) &&
                  _label(e['name']) &&
                  _count(e['version']) &&
                  _strings(e['workspaces']),
            ) ||
            !_rows(
              r['items'],
              _summary,
              'workId',
            ).every((item) => _item(item) && item['workId'] != p['before']) ||
            (r['items'] as List).length >
                PartnerDesktopChatProtocol.checkListSize) {
          partnerLinkInvalid();
        }
        return;
      case 'models':
        if (r.length != 1 ||
            !_rows(
              r['models'],
              const {'model', 'efforts'},
              'model',
            ).every((e) => _label(e['model']) && _strings(e['efforts']))) {
          partnerLinkInvalid();
        }
        return;
    }
    const fields = {
      ..._summary,
      'workspace',
      'path',
      'model',
      'effort',
      'turn',
      'lines',
      'verified',
      'sameSession',
    };
    if (r.length != fields.length ||
        !fields.containsAll(r.keys) ||
        !_item(r) ||
        !_count(r['turn']) ||
        r['verified'] is! bool ||
        r['sameSession'] is! bool ||
        !_label(r['workspace']) ||
        !_label(r['path']) ||
        !_label(r['model']) ||
        !_label(r['effort']) ||
        (p.containsKey('workId') && r['workId'] != p['workId'])) {
      partnerLinkInvalid();
    }
    String? question;
    var turns = 0;
    var answered = false;
    var notice = false;
    final lines = r['lines'];
    if (lines is! List) partnerLinkInvalid();
    for (final row in lines) {
      if (row is! _Values || !_text(row['text'], limit: 524288)) {
        partnerLinkInvalid();
      }
      if (row.length != 2 &&
          !(row.length == 4 &&
              row['role'] == 'assistant' &&
              row.containsKey('turn') &&
              row.containsKey('length'))) {
        partnerLinkInvalid();
      }
      switch (row['role']) {
        case 'user':
          question = row['text'] as String;
          turns++;
          answered = false;
          notice = false;
        case 'assistant':
          answered = true;
        case 'notice':
          notice = true;
        default:
          partnerLinkInvalid();
      }
    }
    final turn = r['turn'] as int;
    final before = p['before'] as int?;
    if (turns > 5 ||
        turns > turn ||
        before != null && (turn >= before || turns == 0) ||
        r['state'] == 'answered' && !answered ||
        r['state'] == 'unsent' &&
            (turn < 2 || question == null || !notice || answered)) {
      partnerLinkInvalid();
    }
    if (p['action'] == 'read') return;
    if (r['turn'] != (p['turn'] as int? ?? 0) + 1 ||
        question != p['text'] ||
        p['action'] == 'start' &&
            (r['workspace'] != p['workspace'] ||
                r['model'] != p['model'] ||
                r['effort'] != p['effort'] ||
                p.containsKey('newLead') && r['leadName'] != p['newLead'])) {
      partnerLinkInvalid();
    }
  }
}
