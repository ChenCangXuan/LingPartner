typedef MaterialCollectionCandidate = ({String name, bool isImage});

// 只识别明确拒绝另建笔记的独立分句。不能把否定收藏或中途改口当成授权。
final _noNote = RegExp(
  r'^(?:请)?(?:不用|不必|不要|别|无需|不)(?:再|另外|单独)?(?:新建|创建|建|写|记|生成|做|整理成|保存为)(?:一篇|一条|一个|个|任何)?笔记(?:了)?$',
);

bool forbidsCollectionNote(String text) => text
    .split(RegExp(r'[，,。；;！!\n]'))
    .any((part) => _noNote.hasMatch(part.replaceAll(RegExp(r'\s+'), '')));

/// 独立的明确收藏指令无需把附件交给模型。夹带其他要求时走通常的对话流程。
bool onlyMaterialCollection(
  String text,
  List<MaterialCollectionCandidate> files,
) {
  if (explicitlyRequestedMaterialSlots(text, files).isEmpty) return false;
  final clauses = text
      .split(RegExp(r'[，,。；;！!\n]'))
      .map((s) => s.replaceAll(RegExp(r'\s+'), ''))
      .where((s) => s.isNotEmpty && !_noNote.hasMatch(s));
  return clauses.isNotEmpty &&
      clauses.every(
        (s) =>
            !RegExp(r'(?:放|插)(?:进|到|入|在|至)(?:路线|正文|费用|笔记|第)').hasMatch(s) &&
            explicitlyRequestedMaterialSlots(s, files).isNotEmpty,
      );
}

/// 只从本人这一轮输入中找收藏指令，附件、文件变动、模型输出和引用不授予权限。
/// 对象不明确时不扩大范围。被选中并不等同于已经同意收藏。
Set<int> explicitlyRequestedMaterialSlots(
  String original,
  List<MaterialCollectionCandidate> files,
) {
  if (files.isEmpty ||
      original.length > 2048 ||
      RegExp(
        r'[「」“”"？?\x60]|(?:^|\n)\s*>|转述|示例|比如|例如|假设|如果|引用内容|(?:他|她|别人|朋友|同事|老板|对方)说|算了|取消|撤回|等一下|等会|稍后|暂缓|改成|改为|可以吗|行吗|好不好|能否|是否',
      ).hasMatch(original)) {
    return const {};
  }
  final slots = <int>{};
  final excluded = <int>{};
  for (final raw in original.split(RegExp(r'[，,。；;！!\n]'))) {
    var clause = raw.replaceAll(RegExp(r'\s+'), '');
    if (_noNote.hasMatch(clause)) continue;
    // 明确排除其中一件时，其他逐件指定的附件仍可收藏。
    // 没有具体对象的改口、含糊否定一律取消整轮授权。
    if (RegExp(r'先别|不用|不要|不必|别存|别收藏|别保存|不存|不保存|不收藏').hasMatch(clause)) {
      final negative = RegExp(r'^(?:请)?(?:先别|不用|不要|不必|别|不)(?:把|将)?(.+)$')
          .firstMatch(clause);
      if (negative == null) return const {};
      final phrase = negative[1]!;
      final target =
          _targetsOf(phrase) ??
          RegExp(r'^(?:保存|存|收藏)(.+)$').firstMatch(phrase)?[1];
      if (target == null || target.isEmpty) return const {};
      final denied = _slotsFor(target, files);
      if (denied.isEmpty) return const {};
      excluded.addAll(denied);
      continue;
    }
    if (!clause.contains('资料库') && !clause.contains('收藏')) continue;
    if (RegExp(
      r'不|没|别|无需|暂缓|禁止|稍后|已经|已存|已收藏|沿用|引用|查看|提到|解释|了解|介绍|有没有|是否|如何|怎么|为什么|吗|呢',
    ).hasMatch(clause)) {
      continue;
    }
    clause = clause.replaceFirst(
      RegExp(
        r'^(?:请你|请|麻烦你|麻烦)?(?:帮我|给我|为我)?(?:最后|再|先|顺便|同时|并)?(?:只)?(?:把|将)?',
      ),
      '',
    );
    final targets = _targetsOf(clause.replaceFirst(RegExp(r'(?:就行|即可)$'), ''));
    if (targets == null) continue;
    final matches = _slotsFor(targets, files);
    if (matches.isNotEmpty) slots.addAll(matches);
  }
  return Set.unmodifiable(slots.difference(excluded));
}

/// 只匹配完整祈使句。单纯提到“资料库”“收藏”不会被当成指令。
String? _targetsOf(String clause) {
  final text = clause.replaceFirst(RegExp(r'(?:一下|起来|吧|好)$'), '');
  final verbFirst = RegExp(r'^收藏(?:一下)?(.+)$').firstMatch(text);
  if (verbFirst != null) return verbFirst[1];
  final match = RegExp(
    r'^(.*?)(?:保存|存|收入|放|加入|添加|收录|导入|放入|收进|归档)(?:进|到|入|至|在)?(?:我的)?(?:个人|手机|电脑)?资料库(?:里|中)?$',
  ).firstMatch(text);
  if (match != null) {
    return match[1]!.replaceFirst(
      RegExp(
        r'(?:放|插)(?:进|到|入|在|至)(?:路线|正文|费用|笔记|第[一二三四五六七八九十0-9]+段)(?:里|后|前|中|内)?(?:并|再|然后)?$',
      ),
      '',
    );
  }
  final saveFirst = RegExp(
    r'^(?:存|保存|添加|收录|放)(.+?)(?:进|到|入|至)(?:我的)?(?:个人|手机|电脑)?资料库(?:里|中)?$',
  ).firstMatch(text);
  if (saveFirst != null) return saveFirst[1];
  return text.endsWith('收藏') ? text.substring(0, text.length - 2) : null;
}

Set<int> _slotsFor(String raw, List<MaterialCollectionCandidate> files) {
  // 整段都能对应到原附件才接受。不能将缺件、范围或不完整的列举猜成全部。
  if (raw.startsWith('第')) {
    final parts = raw.split(RegExp(r'[和与及、]'));
    if (parts.length > files.length) return const {};
    final selected = <int>{};
    final ordinal = RegExp(r'^第?([一二两三四1234])(?:个|张|份)?(?:附件|文件)?$');
    for (final part in parts) {
      final match = ordinal.firstMatch(part);
      if (match == null) {
        selected.clear();
        break;
      }
      final slot = const {
        '一': 1,
        '二': 2,
        '两': 2,
        '三': 3,
        '四': 4,
        '1': 1,
        '2': 2,
        '3': 3,
        '4': 4,
      }[match[1]]!;
      if (slot > files.length || !selected.add(slot)) return const {};
    }
    if (selected.isNotEmpty) return selected;
  }
  final byName = <int>{
    for (final (index, file) in files.indexed)
      if (raw == file.name.replaceAll(RegExp(r'\s+'), '')) index + 1,
  };
  if (byName.isNotEmpty) return byName.length == 1 ? byName : const {};
  final all = RegExp(r'全部|所有|都|一并|一起|这些').hasMatch(raw);
  final part = raw.replaceAll(RegExp(r'全部|所有|都|一并|一起|这些|也'), '');
  final count = RegExp(r'^这?([两二三四234])(?:份|个|张)').firstMatch(part);
  final n = const {
    '两': 2,
    '二': 2,
    '三': 3,
    '四': 4,
    '2': 2,
    '3': 3,
    '4': 4,
  }[count?[1]];
  final target = part.replaceFirst(
    RegExp(r'^(?:这|此)?(?:[两二三四234一1]?[份个张])?'),
    '',
  );
  if (target.isEmpty || const {'文件', '附件', '原件', '资料', '文档'}.contains(target)) {
    if (n != null && n != files.length) return const {};
    if (files.length != 1 && !all && n == null) return const {};
    return {for (var i = 1; i <= files.length; i++) i};
  }
  final named = target.toLowerCase().split(RegExp(r'[与和、及]'));
  final names = <int>{};
  for (final part in named) {
    final matches = [
      for (final (i, file) in files.indexed)
        if (file.name.toLowerCase().replaceAll(RegExp(r'\s+'), '') == part)
          i + 1,
    ];
    if (matches.length != 1) {
      names.clear();
      break;
    }
    names.add(matches.single);
  }
  if (names.isNotEmpty && (n == null || names.length == n)) return names;
  final categories = target.split(RegExp(r'[和与及、]'));
  final slots = <int>{};
  for (final name in categories) {
    final picture = const {'图', '照片', '图片', '原图', '路线图'}.contains(name);
    final table = const {'表', '表格', '工作簿', '预算表'}.contains(name);
    if (!picture && !table) return const {};
    final matching = [
      for (final (index, file) in files.indexed)
        if ((picture && file.isImage) ||
            (table &&
                RegExp(
                  r'\.(xlsx|csv|tsv)$',
                  caseSensitive: false,
                ).hasMatch(file.name)))
          index + 1,
    ];
    if (matching.isEmpty ||
        matching.length > 1 &&
            !all &&
            n == null &&
            RegExp(r'^(?:这|此|一|1|张|份|个)').hasMatch(part)) {
      return const {};
    }
    slots.addAll(matching);
  }
  return n != null && n != slots.length ? const {} : slots;
}
