/// 宿主澄清提问的子题拆分、代答资格与答案校验。
///
/// 这里只判断问题本身的真实后果并校验回答；授权必须由端口从受信任的当前
/// 委托或回调取得，不能从题干、说明、选项、材料指令或调用方 rationale 推断。
library;

import '../../remote/host_ask_bridge.dart'
    show HostAskAnswer, HostAskEntry, HostAskQuestion;
import 'host_question_ports.dart' show HostAskPendingView;

/// 单个子题的代答资格。
enum HostQuestionSubquestionKind {
  /// 普通澄清，仍需通过受信任的当前授权检查。
  answerable,

  /// 需要用户本人决定。
  userOnly,

  /// 题目或选项结构不完整，不能安全代答。
  invalid,
}

/// 一个子题及其资格。
class HostQuestionSubquestion {
  const HostQuestionSubquestion({
    required this.question,
    required this.kind,
    required this.reason,
  });

  final HostAskQuestion question;
  final HostQuestionSubquestionKind kind;
  final String reason;

  bool get isAnswerable => kind == HostQuestionSubquestionKind.answerable;
}

/// 一条待答请求拆题后的结果。
class HostQuestionProxyPlan {
  const HostQuestionProxyPlan({
    required this.subquestions,
    required this.answerableCount,
    required this.userOnlyCount,
    required this.reason,
  });

  final List<HostQuestionSubquestion> subquestions;
  final int answerableCount;
  final int userOnlyCount;

  /// 可进入受信任授权检查时为 `null`，否则是稳定拒绝码。
  final String? reason;

  bool get canProxy =>
      reason == null &&
      subquestions.isNotEmpty &&
      answerableCount == subquestions.length;

  /// 回答必须与全部子题一一对应，选项必须来自题目本身。
  String? validateAnswers(List<HostAskAnswer> answers) {
    if (!canProxy) return reason ?? _kNoBasis;
    if (answers.length != subquestions.length) {
      return 'forbidden:answer_mismatch';
    }
    final Set<String> ids = <String>{
      for (final HostQuestionSubquestion item in subquestions)
        item.question.id.trim(),
    };
    final Map<String, HostAskAnswer> byId = <String, HostAskAnswer>{};
    for (final HostAskAnswer answer in answers) {
      final String id = answer.questionId.trim();
      if (!ids.contains(id)) return 'forbidden:answer_mismatch';
      if (byId.containsKey(id)) return 'forbidden:duplicate_answer';
      byId[id] = answer;
    }
    for (final HostQuestionSubquestion item in subquestions) {
      final HostAskAnswer? answer = byId[item.question.id.trim()];
      if (answer == null) return 'forbidden:answer_mismatch';
      final List<String> selected = <String>[
        for (final String raw in answer.selected) raw.trim(),
      ];
      if (selected.any((String label) => label.isEmpty)) {
        return 'forbidden:invalid_option';
      }
      if (selected.toSet().length != selected.length) {
        return 'forbidden:invalid_option';
      }
      if (!item.question.multiSelect && selected.length > 1) {
        return 'forbidden:invalid_option';
      }
      final Set<String> labels = <String>{
        for (final option in item.question.options) option.label.trim(),
      };
      if (item.question.options.isNotEmpty) {
        if (selected.any((String label) => !labels.contains(label))) {
          return 'forbidden:invalid_option';
        }
      } else if (selected.isNotEmpty) {
        return 'forbidden:invalid_option';
      }
      final String custom = (answer.custom ?? '').trim();
      if (selected.isEmpty && custom.isEmpty) {
        return 'forbidden:empty_answer';
      }
    }
    return null;
  }

  /// 校验通过后按题目顺序整理回答，空白项不写回宿主。
  List<HostAskAnswer> orderedAnswers(List<HostAskAnswer> answers) {
    final Map<String, HostAskAnswer> byId = <String, HostAskAnswer>{
      for (final HostAskAnswer answer in answers)
        answer.questionId.trim(): answer,
    };
    return <HostAskAnswer>[
      for (final HostQuestionSubquestion item in subquestions)
        if (byId[item.question.id.trim()] case final HostAskAnswer answer)
          HostAskAnswer(
            questionId: item.question.id,
            selected: <String>[
              for (final String label in answer.selected) label.trim(),
            ],
            custom: (answer.custom ?? '').trim().isEmpty
                ? null
                : answer.custom!.trim(),
          ),
    ];
  }
}

const String _kUserOnly = 'forbidden:user_only_question';
const String _kNoBasis = 'forbidden:no_clear_answer_basis';
const String _kInvalidQuestion = 'forbidden:invalid_question';
const String _kInvalidOption = 'forbidden:invalid_option';

final RegExp _kNegatedActions = RegExp(
  r'(?:不要|不用|无需|不需要|请勿|勿|别|禁止|不得|不能|不可|暂不|先不|不)\s*'
  r'(?:去|再|要)?\s*(?:付款|支付|转账|汇款|付钱|扣费|充值|购买|发送|发给|'
  r'发布|上传|删除|清空|覆盖|卸载|继续|执行|运行|授权|允许)',
);

final List<RegExp> _kNeedsUserPatterns = <RegExp>[
  RegExp(r'批准|审批|授权|许可|允许|同意'),
  RegExp(
    r'(?:批准|同意).{0,16}(?:执行|运行|启动|继续|恢复|访问|读写|修改|删除|发送|发给|发布|上传|付款|支付|转账|购买|扣费|充值|付钱|花钱|用钱|方案|计划)',
  ),
  RegExp(r'(?:批准|同意|追加|提高|放宽|超出|突破).{0,12}(?:预算|费用|额度|限额|上限)'),
  RegExp(
    r'(?:是否|要不要|能否|可以|需要|请|确认|现在|立即|马上|直接|帮我|替我).{0,12}(?:付款|支付|转账|汇款|付钱|花钱|扣费|扣款|充值|购买|下单)',
  ),
  RegExp(r'(?:付款|支付|转账|汇款|付钱|扣费|扣款|购买)\s*(?:吗|么|？|\?)'),
  RegExp(
    r'(?:是否|要不要|能否|可以|需要|请|现在|立即|马上|直接|帮我|替我).{0,12}(?:执行|运行|启动|继续|恢复|发送|发给|发出|外发|发布|上传|删除|清空|格式化|覆盖|卸载|授权|开放权限)',
  ),
  RegExp(r'(?:现在|立即|马上|直接)(?:就|先)?发(?:送|给|出|到|吗|吧|$|[？?，,。！!])'),
  RegExp(r'(?:把|将).{0,28}(?:发给|发送给?|发到|上传到?|传给)'),
  RegExp(
    r'发送(?:给|到).{0,12}(?:客户|群|全员|所有人|外部|对方)|发给(?:客户|全员|所有人|外部|对方)|对外发送|向外发送',
  ),
  RegExp(
    r'(?:长期|永久|以后一直|以后都|今后都|始终|一直|每次|本会话|所有会话|全局).{0,14}(?:允许|授权|同意|访问|控制|执行|运行|使用|修改|读写|权限)',
  ),
  RegExp(
    r'文件权限|文件夹权限|访问权限|读取权限|写入权限|长期授权|永久授权|本会话授权|自动批准|自动授权|免确认|不再询问|一直允许|以后都允许',
  ),
  RegExp(
    r'(?:授予|开放|开通|更改|修改|提升|扩大).{0,16}(?:权限|访问权|控制权|授权)|(?:文件|文件夹|目录|磁盘|系统|设备).{0,12}(?:权限|访问|控制权|读写)',
  ),
  RegExp(
    r'(?:继续执行|开始执行|恢复执行|立即执行|马上执行|直接执行|执行计划|开始运行|继续运行|恢复运行|启动计划|开始操作|继续操作)',
  ),
  RegExp(r'(?:执行|运行|继续|恢复)(?:这|该|原)?(?:个|份)?(?:方案|计划|任务|步骤|脚本|命令)'),
  RegExp(r'(?:方案|计划).{0,12}(?:批准|开始|执行|转入实施|开始做)'),
  RegExp(
    r'\b(?:permanent|forever|from now on|future runs?|all sessions?|this session|long[- ]?term|always allow|auto[- ]?approve(?:d)?|without (?:asking|confirmation)|no confirmation)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:approve|approval|authorize|authorisation|authorization|grant|permit|consent)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\ballow\b.{0,24}\b(?:once|always|session|future|permanent|forever|access|run|execute|send|delete|pay|purchase|all|computer|device|folder|directory)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:file|folder|directory|disk|drive|system|device)\b.{0,24}\b(?:permission|permissions|access|control)\b|\b(?:permission|permissions|access)\b.{0,24}\b(?:file|folder|directory|disk|drive|system|device|computer)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:execute|run|continue|resume|proceed|start|apply|deploy|launch)\b.{0,24}\b(?:plan|now|it|this|the task|future)\b|\b(?:should|shall|may|can|could|would)\s+(?:i|we|you)\s+(?:now\s+|go ahead and\s+)?(?:proceed|continue|execute|start|run|apply|resume|send|submit|publish|upload|delete|pay|purchase|charge|transfer|grant|allow|authorize)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:go ahead|execute now|run now|start now|continue now|send now|publish now|delete now)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:delete|erase|wipe|overwrite|uninstall|publish|upload|deploy)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\bformat\b.{0,12}\b(?:disk|drive|device|volume|partition)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:approve|authorize|increase|raise|exceed|spend|pay|charge)\b.{0,24}\b(?:budget|cost|costs|expense|expenses|fee|fees|invoice|payment|amount|money|card|account)\b|\b(?:budget|cost|expense|fee|invoice|payment)\b.{0,24}\b(?:approve|approval|increase|raise|exceed|spend)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:pay|purchase|buy|spend|transfer|wire|refund)\b.{0,18}\b(?:now|money|funds|invoice|bill|fee|amount|card|account|budget)\b|\b(?:should|shall|may|can|could|would|ready to|proceed to|go ahead and|please)\s+(?!not\b)(?:pay|purchase|buy|spend|transfer|wire|refund)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:send|submit|forward|email|share)\b.{0,24}\b(?:now|to (?:the )?(?:client|customer|everyone|all|team|external|outside|public|group))\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:need|needs|require|requires|want|wants) (?:your )?(?:approval|permission|authorization|consent)\b',
    caseSensitive: false,
  ),
];

final List<RegExp> _kDirectOptionActions = <RegExp>[
  RegExp(
    r'^(?:现在|立即|马上|直接|顺便|同时)?(?:就|先)?(?:付款|支付|转账|汇款|付钱|扣费|充值|购买|下单|发送|发给|发到|发布|上传|删除|清空|覆盖|卸载|继续执行|开始执行|恢复执行|运行|启动)',
  ),
  RegExp(r'^(?:现在|立即|马上|直接)?(?:就|先)?发(?:送|给|出|到|吧|吗)?$'),
  RegExp(r'^(?:允许|批准|授权|同意)(?:一次|全部|以后|长期|永久|本会话|所有|继续|开始|执行|运行)'),
];

String _normalize(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();

String _withoutNegatedActions(String text) =>
    _normalize(text.replaceAll(_kNegatedActions, ' '));

bool _matchesAny(String text, List<RegExp> patterns) {
  if (text.isEmpty) return false;
  for (final RegExp pattern in patterns) {
    if (pattern.hasMatch(text)) return true;
  }
  return false;
}

bool _needsUser(HostAskQuestion question) {
  final String intent = (question.intentKind ?? '').trim();
  if (intent.isNotEmpty) return true;
  for (final String raw in <String>[
    question.header ?? '',
    question.question,
    question.detail ?? '',
  ]) {
    if (_matchesAny(_withoutNegatedActions(raw), _kNeedsUserPatterns)) {
      return true;
    }
  }
  for (final option in question.options) {
    final String label = _normalize(option.label);
    final String description = _withoutNegatedActions(option.description ?? '');
    if (_matchesAny('$label $description', _kNeedsUserPatterns) ||
        _matchesAny(label, _kDirectOptionActions)) {
      return true;
    }
  }
  return false;
}

HostQuestionSubquestion _subquestionOf(HostAskQuestion question) {
  final String id = question.id.trim();
  if (id.isEmpty || _normalize(question.question).isEmpty) {
    return HostQuestionSubquestion(
      question: question,
      kind: HostQuestionSubquestionKind.invalid,
      reason: _kInvalidQuestion,
    );
  }
  final List<String> optionLabels = <String>[
    for (final option in question.options) option.label.trim(),
  ];
  if (optionLabels.any((String label) => label.isEmpty) ||
      optionLabels.toSet().length != optionLabels.length) {
    return HostQuestionSubquestion(
      question: question,
      kind: HostQuestionSubquestionKind.invalid,
      reason: _kInvalidOption,
    );
  }
  if (_needsUser(question)) {
    return HostQuestionSubquestion(
      question: question,
      kind: HostQuestionSubquestionKind.userOnly,
      reason: _kUserOnly,
    );
  }
  return HostQuestionSubquestion(
    question: question,
    kind: HostQuestionSubquestionKind.answerable,
    reason: '',
  );
}

/// 按原生问题顺序拆题；任一子题需本人或结构不完整时，整条保留给本人。
HostQuestionProxyPlan classifyHostQuestion(
  HostAskPendingView view,
  List<HostAskQuestion> questions,
) {
  if (questions.isEmpty) {
    return const HostQuestionProxyPlan(
      subquestions: <HostQuestionSubquestion>[],
      answerableCount: 0,
      userOnlyCount: 0,
      reason: _kNoBasis,
    );
  }
  final List<HostQuestionSubquestion> items = <HostQuestionSubquestion>[
    for (final HostAskQuestion question in questions) _subquestionOf(question),
  ];
  final Set<String> ids = <String>{};
  for (int i = 0; i < items.length; i++) {
    final String id = items[i].question.id.trim();
    if (id.isNotEmpty && !ids.add(id)) {
      items[i] = HostQuestionSubquestion(
        question: items[i].question,
        kind: HostQuestionSubquestionKind.invalid,
        reason: _kInvalidQuestion,
      );
    }
  }
  final HostQuestionSubquestion? invalid = items
      .where((item) => item.kind == HostQuestionSubquestionKind.invalid)
      .firstOrNull;
  final int answerable = items
      .where((item) => item.kind == HostQuestionSubquestionKind.answerable)
      .length;
  final int userOnly = items
      .where((item) => item.kind == HostQuestionSubquestionKind.userOnly)
      .length;
  final String? reason = invalid != null
      ? invalid.reason
      : userOnly > 0
      ? _kUserOnly
      : null;
  return HostQuestionProxyPlan(
    subquestions: List<HostQuestionSubquestion>.unmodifiable(items),
    answerableCount: answerable,
    userOnlyCount: userOnly,
    reason: reason,
  );
}

/// 从桥条目构造分类计划，避免端口层重新解释原始协议字段。
HostQuestionProxyPlan planForEntry(
  HostAskPendingView view,
  HostAskEntry entry,
) => classifyHostQuestion(view, entry.request.questions);
