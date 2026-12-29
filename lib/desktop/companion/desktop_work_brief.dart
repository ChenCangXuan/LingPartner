import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 大脑建议的一份多项交办草稿。
///
/// 每项沿用现有个人交办的标题和正文，另外允许指定负责人、引用其他子项
/// 作为前置条件，并把整批共同的限制写进每份提案正文。解析只做校验，
/// 不写库也不执行，[proposals] 可按顺序逐项交给 `DesktopPlans.propose`
/// 建立独立提案。
final class DesktopWorkBrief {
  DesktopWorkBrief._({
    required this.requestId,
    required this.ticket,
    required this.constraints,
    required this.items,
  });

  static const minItems = 2;
  static const maxItems = 8;
  static const maxTitleLength = 256;
  static const maxBodyLength = 32768;
  static const maxAssigneeLength = 40;
  static const maxConstraintsLength = 2048;
  static const _ticketPrefix = 'wbrief_';

  /// 本轮请求编号，只参与回执单号和校验，不写进任何提案。
  final String requestId;

  /// 全部子项共用的派发单号。相同请求和相同内容重放时保持一致。
  final String ticket;

  /// 整批共同生效的限制。没有时为 null。
  final String? constraints;

  final List<DesktopWorkBriefItem> items;

  /// 按原顺序生成可交给 `DesktopPlans.propose` 的独立交办提案。
  List<Map<String, Object?>> get proposals => List.unmodifiable(
    <Map<String, Object?>>[for (final item in items) item.proposal],
  );

  static DesktopWorkBrief parse(Object? raw, {required String requestId}) {
    final request = _checkRequestId(requestId);
    if (raw is! Map<String, Object?> ||
        !raw.containsKey('items') ||
        raw.keys.any((key) => key != 'items' && key != 'constraints')) {
      throw const FormatException();
    }
    final rows = raw['items'];
    if (rows is! List || rows.length < minItems || rows.length > maxItems) {
      throw const FormatException();
    }
    final constraints = _constraintsOf(raw);
    final titles = <String>{};
    final drafts = <_Draft>[];
    for (final (index, row) in rows.indexed) {
      if (row is! Map<String, Object?> ||
          !row.containsKey('title') ||
          !row.containsKey('body') ||
          row.keys.any((key) => !_itemKeys.contains(key))) {
        throw const FormatException();
      }
      final title = row['title'];
      final body = row['body'];
      if (title is! String || body is! String) {
        throw const FormatException();
      }
      final cleanTitle = title.trim();
      if (cleanTitle.isEmpty ||
          cleanTitle.length > maxTitleLength ||
          _unsafeTitle.hasMatch(cleanTitle) ||
          !titles.add(cleanTitle) ||
          body.trim().isEmpty ||
          body.length > maxBodyLength ||
          _unsafeBody.hasMatch(body)) {
        throw const FormatException();
      }
      drafts.add((
        position: index + 1,
        title: cleanTitle,
        body: body,
        assignee: _assigneeOf(row['assignee']),
        dependsOn: _dependsOn(row['dependsOn'], rows.length, index + 1),
      ));
    }
    _checkAcyclic(<List<int>>[for (final draft in drafts) draft.dependsOn]);
    final ticket = _ticketOf(request, constraints, drafts);
    final items = <DesktopWorkBriefItem>[];
    for (final draft in drafts) {
      final proposalBody = _renderBody(draft, drafts, constraints);
      final payload = <String, Object?>{
        'kind': 'work',
        'title': draft.title,
        'body': proposalBody,
      };
      // DesktopPlans 冻结交办时同时限制正文和标题加正文的长度。
      if (proposalBody.length > maxBodyLength ||
          draft.title.length + 1 + proposalBody.length > maxBodyLength ||
          utf8.encode(jsonEncode(payload)).length > 48 * 1024 - 128) {
        throw const FormatException();
      }
      items.add(
        DesktopWorkBriefItem._(
          position: draft.position,
          title: draft.title,
          body: draft.body,
          assignee: draft.assignee,
          dependsOn: draft.dependsOn,
          receiptId: ticket,
          proposalBody: proposalBody,
        ),
      );
    }
    return DesktopWorkBrief._(
      requestId: request,
      ticket: ticket,
      constraints: constraints,
      items: List.unmodifiable(items),
    );
  }

  static String? _constraintsOf(Map<String, Object?> raw) {
    if (!raw.containsKey('constraints')) return null;
    final value = raw['constraints'];
    if (value is! String) throw const FormatException();
    final text = value.trim();
    if (text.isEmpty ||
        text.length > maxConstraintsLength ||
        _unsafeBody.hasMatch(text)) {
      throw const FormatException();
    }
    return text;
  }

  static String? _assigneeOf(Object? value) {
    if (value == null) return null;
    if (value is! String ||
        value.isEmpty ||
        value.length > maxAssigneeLength ||
        value != value.trim() ||
        _unsafeTitle.hasMatch(value)) {
      throw const FormatException();
    }
    return value;
  }

  static List<int> _dependsOn(Object? value, int count, int position) {
    if (value == null) return const <int>[];
    if (value is! List) throw const FormatException();
    final refs = <int>[];
    for (final ref in value) {
      if (ref is! int ||
          ref < 1 ||
          ref > count ||
          ref == position ||
          refs.contains(ref)) {
        throw const FormatException();
      }
      refs.add(ref);
    }
    return List.unmodifiable(refs);
  }

  static void _checkAcyclic(List<List<int>> dependencies) {
    final state = List<int>.filled(dependencies.length, 0);
    bool visit(int node) {
      if (state[node] == 1) return false;
      if (state[node] == 2) return true;
      state[node] = 1;
      for (final ref in dependencies[node]) {
        if (!visit(ref - 1)) return false;
      }
      state[node] = 2;
      return true;
    }

    for (var index = 0; index < dependencies.length; index++) {
      if (!visit(index)) throw const FormatException();
    }
  }

  static String _renderBody(
    _Draft draft,
    List<_Draft> drafts,
    String? constraints,
  ) {
    final sections = <String>[draft.body];
    if (draft.assignee != null) sections.add('负责人：${draft.assignee}');
    if (draft.dependsOn.isNotEmpty) {
      final refs = <String>[
        for (final ref in draft.dependsOn) '$ref. ${drafts[ref - 1].title}',
      ];
      sections.add('前置：${refs.join('；')}');
    }
    if (constraints != null) sections.add('共同限制：$constraints');
    return sections.join('\n\n');
  }

  static String _ticketOf(
    String requestId,
    String? constraints,
    List<_Draft> drafts,
  ) {
    final canonical = jsonEncode(<String, Object?>{
      'contract': 'desktop-work-brief-v1',
      'requestId': requestId,
      'constraints': constraints,
      'items': <Map<String, Object?>>[
        for (final draft in drafts)
          <String, Object?>{
            'title': draft.title,
            'body': draft.body,
            'assignee': draft.assignee,
            'dependsOn': draft.dependsOn,
          },
      ],
    });
    final digest = sha256.convert(utf8.encode(canonical)).toString();
    return '$_ticketPrefix${digest.substring(0, 32)}';
  }

  static String _checkRequestId(String value) {
    if (!_requestId.hasMatch(value)) throw const FormatException();
    return value;
  }
}

/// 草稿中的一项交办。
final class DesktopWorkBriefItem {
  DesktopWorkBriefItem._({
    required this.position,
    required this.title,
    required this.body,
    required this.assignee,
    required this.dependsOn,
    required this.receiptId,
    required this._proposalBody,
  });

  /// 在原草稿中的顺序，从 1 开始。依赖也用它引用。
  final int position;

  final String title;

  /// 未附加负责人、共同限制和前置说明的原文。
  final String body;

  /// 指定负责人。未指定时为 null。
  final String? assignee;

  /// 前置子项的位置，从 1 开始。
  final List<int> dependsOn;

  /// 与同一草稿所有子项共用的稳定回执单号。
  final String receiptId;

  final String _proposalBody;

  Map<String, Object?> get proposal => Map.unmodifiable(<String, Object?>{
    'kind': 'work',
    'title': title,
    'body': _proposalBody,
  });
}

typedef _Draft = ({
  int position,
  String title,
  String body,
  String? assignee,
  List<int> dependsOn,
});

const _itemKeys = <String>{'title', 'body', 'assignee', 'dependsOn'};

final _requestId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

final _unsafeTitle = RegExp(
  r'[\x00-\x1f\x7f\u2028\u2029\u202a-\u202e\u2066-\u2069]',
);

final _unsafeBody = RegExp(
  r'[\x00-\x08\x0b-\x1f\x7f\u2028\u2029\u202a-\u202e\u2066-\u2069]',
);
