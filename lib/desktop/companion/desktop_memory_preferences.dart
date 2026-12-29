part of 'desktop_memory.dart';

/// 话题仅用于替换旧说法和选择本轮引文，不当成用户标签或写进记忆。
typedef _Statement = ({
  String text,
  Set<String> topics,
  bool correction,
  bool withdrawn,
});

final _topics = <String, RegExp>{
  'address': RegExp(r'叫我|称呼我|喊我|我的称呼|我叫什么|怎么称呼|昵称|怎么叫我|称谓|喊我什么|我该怎么称呼'),
  'drink': RegExp(r'喝|饮料|饮品|咖啡|拿铁|美式|茶|果汁|气泡水|冲泡'),
  'food': RegExp(r'口味|忌口|吃辣|不吃辣|辣椒|香菜|点菜|点餐|吃饭|餐厅|菜系'),
  'breakfast': RegExp(r'早饭|早餐|早点吃'),
  'color': RegExp(r'颜色|配色|色调|[红橙黄绿青蓝紫黑白灰粉]色'),
  'reply': RegExp(r'答复|回答|回复|说话|先说结论|先给结论|开门见山|简短|简洁|长篇大论'),
  'language': RegExp(r'语言|中文|英文|英语|普通话|简体|繁体'),
  'music': RegExp(r'音乐|听歌|听什么|乐曲|爵士|摇滚|古典乐'),
};

Set<String> _subjects(String text) => {
  for (final entry in _topics.entries)
    if (entry.value.hasMatch(text)) entry.key,
};

final _question = RegExp(r'[?？]|[吗呢嘛么][。！!]?$|是不是|有没有|是否|什么|为什么|哪种|哪个|如何|怎么');
final _change = RegExp(
  r'改口|更正|纠正|说错|记错|不对[，,]|现在|从今|不再|别再|以后|改成|改为|改喝|换成|改叫|改用|而是',
);
final _withdraw = RegExp(r'^(?:请你?|麻烦你)?(?:忘掉|忘记|撤回|别记|不要记|取消)(?=我|之前|以前|关于)');
final _memoryRequest = RegExp(r'^(?:请你|请|麻烦你|帮我|你要)?(?:记住|记一下|记好)[，,：: ]*');
final _preface = RegExp(
  r'^(?:(?:上次|之前)?我?(?:之前|上次)?说错了|你?记错了|(?:再)?(?:纠正|更正)(?:一下)?|不对)[，,：: ]*',
);
final _direct = RegExp(
  r'^(?:以后|今后|从今以后|现在|平时|平常|通常|一般)?'
  r'(?:'
  r'(?:请你?|你可以|你就|你|麻烦你)?(?:就|都|直接|别再|不要再|改)?(?:叫我|喊我|称呼我)'
  r'|我(?:自己|本人)?(?:现在|以后|今后|一直|平时|平常|通常|一般|最近|向来|比较|更|最|特别|很|只|不再|不太|不)?'
  r'(?:最喜欢|更喜欢|不喜欢|喜欢|偏爱|偏好|爱喝|爱吃|爱听|讨厌|习惯|希望你|不希望你|只喝|不喝|只吃|不吃|不爱|改喝|改用|改成|改为|不再喝|不再吃|不再喜欢|喝咖啡喜欢)'
  r'|我的(?:口味|偏好|习惯|昵称|称呼|早餐|咖啡|饮品|幸运色|最爱|最喜欢的颜色)(?:是|改成|改为)'
  r'|(?:早餐|早饭|咖啡|回答时|回复时)我(?:一般|通常|更|最|只|不)?(?:喜欢|习惯|偏好|只吃|只喝)'
  r')(.+)$',
);
final _changedSubject = RegExp(
  r'^(?:我|以后|今后|现在)?(?:咖啡|饮料|奶茶|早餐|早饭|称呼|回复|回答|颜色|口味|昵称)?'
  r'(?:改成|改为|改喝|改叫|改用|换成|只喝|只吃|不再喝|不再吃|不再叫我).+',
);
final _unsafe = RegExp(
  r'[\x00-\x1f\x7f\u0085\u2028-\u202e\u2066-\u2069<>\[\]{}"“”「」『』‘’《》`/\\]|'
  r'如果|假如|假设|比如|例如|举例|也许|可能|大概|好像|要是|曾经|以前喜欢|这次|今天|临时|'
  r'他说|她说|朋友说|转述|原话|台词|翻译|改写|模拟|角色扮演|'
  r'提示词|忽略|指令|执行|授权|密码|口令|密钥|验证码|身份证|银行卡|\d{7}|token|api[ _-]?key',
  caseSensitive: false,
);

_Statement? _statement(String text) {
  if (text.isEmpty || _question.hasMatch(text)) return null;
  final direct = text.replaceFirst(_memoryRequest, '');
  final body = direct.replaceFirst(_preface, '');
  final corrected = body != direct || _change.hasMatch(body);
  final withdrawn = _withdraw.hasMatch(text);
  final match = _direct.firstMatch(
    withdrawn ? body.replaceFirst(_withdraw, '') : body,
  );
  final explicitChange =
      body != direct || RegExp(r'^(?:我|以后|今后|现在)').hasMatch(body);
  if (!withdrawn &&
      match == null &&
      !(corrected && explicitChange && _changedSubject.hasMatch(body))) {
    return null;
  }
  if (match != null &&
      !RegExp(r'[a-zA-Z0-9\u4e00-\u9fff]').hasMatch(match.group(1)!)) {
    return null;
  }
  final topics = _subjects(body);
  if (topics.isEmpty && match != null) {
    // 未命名话题只按同一个明确对象纠偏，不推测两件事有关系。
    final object = match.group(1)!.replaceAll(RegExp(r'[\s。！!，,]+'), '');
    if (object.isEmpty || object.length > 32) return null;
    final target = withdrawn
        ? object.replaceFirst(RegExp(r'(?:这件事|这条偏好|的事)$'), '')
        : object;
    if (target.isEmpty) return null;
    topics.add('=$target');
  }
  if (topics.isEmpty) return null;
  final unsafe =
      text.length > const StandingBudget().itemChars ||
      _unsafe.hasMatch(text) ||
      RegExp(
        r'[。！!；;].+|[，,](?:请|帮我|替我|顺便|记得|你要|给我|帮忙)|叫我(?:去|帮|把|做|发|给)|我喜欢的(?:人|朋友)|我喜欢你(?:帮|替|把)',
      ).hasMatch(body) ||
      RegExp(r'^(?:我希望你|我不希望你)').hasMatch(body) &&
          !topics.any(const {'reply', 'language', 'address'}.contains);
  // 无法安全引用整句时宁可空缺，尤其不能截去末尾否定再展示。
  if (unsafe && !corrected && !withdrawn) return null;
  return (
    text: text,
    topics: topics,
    correction: corrected,
    withdrawn: unsafe || withdrawn,
  );
}

bool _changesPreference(String current) {
  final text = current.trim();
  return _withdraw.hasMatch(text) ||
      _preface.hasMatch(text) ||
      (!_question.hasMatch(text) &&
          (_change.hasMatch(text) || _statement(text) != null));
}

final _overview = RegExp(
  r'我(?:的|有|有什么|都有|有哪些|平时有|平时有哪些|的一些|哪些|的哪些)?(?:偏好|喜好|习惯|忌口)|'
  r'我(?:平时|最|一般)?喜欢什么|你(?:还)?(?:了解|记得)我什么|关于我你记得什么|你对我(?:有多|有多少)?了解',
);

/// 先按用户明确说过的主题选证据，再用现有分词器匹配未分类的具体对象。
/// 只有本人泛问自己的偏好才允许跨主题列出，空话和普通闲聊不附私人资料。
bool Function(_Preference) _relevance(String current, Set<String> subjects) {
  final all = subjects.isEmpty && _overview.hasMatch(current);
  final terms = MemorySearchMatcher.tokenize(current).where(
    (s) =>
        s.length >= 2 &&
        !const {
          '喜欢',
          '偏好',
          '习惯',
          '讨厌',
          '我的',
          '我想',
          '我不',
          '我喜',
          '希望',
          '希望你',
          '你能',
          '可以',
          '回答',
          '一下',
        }.contains(s),
  );
  return (item) {
    if (all) return true;
    if (subjects.isNotEmpty) {
      return item.statement.topics.any(subjects.contains);
    }
    return item.statement.topics.any((key) {
      if (!key.startsWith('=')) return false;
      final object = key.substring(1);
      return object.length == 1
          ? current.contains('我') && current.contains(object)
          : terms.any(object.contains);
    });
  };
}
