/// 确认卡的确定性摘要（契约 `06` §6.1.2；W1）。
///
/// ## 契约原文要点（`06:93`）
///
/// > 创建与普通更新默认使用一张总确认卡。壳从冻结步骤**确定性生成**摘要，
/// > 不由模型自由生成承诺，也不把任务表单搬进对话。摘要展示目标类型、标题、
/// > 文件夹/清单、任务层级、步骤数、正文长度和更新前后差异，完整正文与结构可展开。
///
/// 以及 `06:316`：
/// > 不得让 draft 里的 `summary` 直接进确认卡。确认卡摘要由壳从冻结步骤
/// > 确定性生成（§6.1.2）。`summary` 只作为转述素材给 Router。
///
/// ## 为什么「确定性」是硬要求
///
/// 若摘要来自模型，模型就可以用措辞把「删除 30 条」说成「整理一下」。
/// 确定性生成意味着：**同一批冻结步骤，两次生成逐字节相同**——用户看到的
/// 与将要执行的永远一一对应，且可被审计复算。
///
/// 所以本文件**不读模型输出**，只读 `FrozenStep` 的字段。
library;

import 'payload_hash.dart';

/// 一张确认卡的摘要（契约 §6.1.2 的七要素）。
class ConfirmCardSummary {
  const ConfirmCardSummary({
    required this.targetKind,
    required this.title,
    required this.stepCount,
    required this.bodyLength,
    this.folderOrList,
    this.hierarchyHint,
    this.keyDifference,
    this.hiddenEngineStepCount = 0,
    this.when,
    this.where,
    this.touchesExisting,
  });

  /// 目标类型（`task` / `record` / `file`）。**取自主步的 domain**，不猜。
  final String targetKind;

  /// 标题。创建步取 payload 的 `title`；更新步取「原值 → 新值」的简写。
  final String title;

  /// 步骤总数（含 engine 步）。
  final int stepCount;

  /// 正文长度（字符数）。契约要求的「正文长度」要素。
  final int bodyLength;

  /// 文件夹或清单（记录域是 `folderPath`，任务域是 `listId` 的清单名）。
  final String? folderOrList;

  /// 任务层级提示（如「子任务，挂在 #3」）。
  final String? hierarchyHint;

  /// 更新前后差异（只对 update 步有值）。
  final String? keyDifference;

  /// 未在轻量层展示的 engine 步骤数。
  ///
  /// 轻量层只渲染封闭集合六成员（S15），engine 步的细节放不进那张卡；
  /// 契约 `07` §7.4.3 要求**明示差额**，所以这里单列一个计数。
  final int hiddenEngineStepCount;

  /// 什么时候：从冻结 payload 的文本或时间键确定性抽取，缺数据为 null。
  final String? when;

  /// 在哪：优先取显式的 where，其次取文件夹/清单，缺数据为 null。
  final String? where;

  /// 是否改动已有：由业务步的操作确定性推导，纯 engine 步为 null。
  final String? touchesExisting;

  /// 是否需要显示差额提示。
  bool get needsDifferenceNotice => hiddenEngineStepCount > 0;

  /// 差额提示文案（与 `lightweight_set.dart` 的 `LightweightConfirmSummary`
  /// 同一句话，避免两处措辞漂移）。
  String? get differenceNotice => needsDifferenceNotice
      ? '另有 $hiddenEngineStepCount 个执行步骤在完整页'
      : null;

  /// 逐字段的规范化形状（**确定性**：字段顺序固定、无时间戳、无 planId）。
  ///
  /// 单测用它做「两次生成逐字节相同」的判据。
  Map<String, Object?> toCanonical() => <String, Object?>{
    'targetKind': targetKind,
    'title': title,
    'stepCount': stepCount,
    'bodyLength': bodyLength,
    'folderOrList': folderOrList,
    'hierarchyHint': hierarchyHint,
    'keyDifference': keyDifference,
    'hiddenEngineStepCount': hiddenEngineStepCount,
    'when': when,
    'where': where,
    'touchesExisting': touchesExisting,
  };
}

/// 从冻结步骤生成摘要（契约 §6.1.2）。
///
/// **纯函数**：不读时钟、不读库、不读模型输出。这是「确定性」的结构保证。
abstract final class ConfirmCardBuilder {
  /// 生成摘要。
  ///
  /// [steps] 是已冻结的步骤（`ProposalStore.freeze` 的产物）。
  /// 空列表返回一张「无内容」的卡——**调用方不得把空卡渲染给用户**
  /// （空提案在 `Precheck` 阶段就该被拒，这里只是防御）。
  static ConfirmCardSummary build(List<FrozenStep> steps) {
    final int engineCount =
        steps.where((FrozenStep s) => s.domain == 'engine').length;
    final List<FrozenStep> business =
        steps.where((FrozenStep s) => s.domain != 'engine').toList();

    if (business.isEmpty) {
      return ConfirmCardSummary(
        targetKind: 'engine',
        title: '执行步骤',
        stepCount: steps.length,
        bodyLength: 0,
        hiddenEngineStepCount: engineCount,
        when: null,
        where: null,
        touchesExisting: null,
      );
    }

    final FrozenStep main = business.first;
    final String kind = _kindOf(main.domain);
    final String title = _titleOf(main);
    final int bodyLength = _bodyLengthOf(business);
    final String? folder = _folderOf(main);
    final String? hierarchy = _hierarchyOf(business);
    final String? difference = _differenceOf(business);
    final String? when = _whenOf(business);
    final String? where = _whereOf(main);
    final String? touches = _touchesExistingOf(business);

    return ConfirmCardSummary(
      targetKind: kind,
      title: title,
      stepCount: steps.length,
      bodyLength: bodyLength,
      folderOrList: folder,
      hierarchyHint: hierarchy,
      keyDifference: difference,
      hiddenEngineStepCount: engineCount,
      when: when,
      where: where,
      touchesExisting: touches,
    );
  }

  /// 文本里的时间短语：日期词与钟点之间允许夹「早上/晚上」这类时段词，
  /// 否则「明天早上 7:50」只会抽到「明天」，确认卡就丢了钟点。
  static final RegExp _whenPattern = RegExp(
    r'(今天|明天|后天|下周[一二三四五六日天]?|周[一二三四五六日天]|\d{4}-\d{1,2}-\d{1,2}|\d{1,2}月\d{1,2}日)'
    r'(?:\s*(?:早上|上午|中午|下午|傍晚|晚上|凌晨)?\s*\d{1,2}:\d{2})?|\d{1,2}:\d{2}',
  );

  /// 什么时候：只从冻结 payload 的文本/时间键抽取，绝不读当前时间或运行态。
  static String? _whenOf(List<FrozenStep> steps) {
    const List<String> timeKeys = <String>[
      'when',
      'time',
      'date',
      'due',
      '提醒',
      '时间',
      '日期',
    ];
    for (final FrozenStep step in steps) {
      final String? structured = _structuredWhenOf(step);
      if (structured != null) return structured;
      for (final String key in <String>[
        'title',
        'content',
        'body',
        'text',
        'description',
      ]) {
        final Object? value = step.payload[key];
        if (value is! String) continue;
        final RegExpMatch? match = _whenPattern.firstMatch(value);
        if (match != null) return match.group(0)?.trim();
      }
      for (final String key in <String>['before', 'after']) {
        final Object? map = step.payload[key];
        if (map is! Map) continue;
        for (final entry in map.entries) {
          final String name = entry.key.toString();
          if (!timeKeys.any(name.contains)) continue;
          final Object? value = entry.value;
          if (value is String && value.trim().isNotEmpty) return value.trim();
        }
      }
    }
    return null;
  }

  /// 任务域的结构化时间键（ISO-8601）：文本抽取正则只认「明天 7:50」这类
  /// 写法，`plannedStart` 这种带 T 与偏移的机器时间必须单独取，否则确认卡
  /// 在用户最关心的「什么时候提醒」一栏是空白。
  static const List<String> _structuredTimeKeys = <String>[
    'plannedStart',
    'plannedEnd',
    'remindAt',
    'dueAt',
    'startAt',
  ];

  /// 把 ISO-8601 的前半段转成人话；保留用户写下的墙上时间，不做时区换算。
  static String? _structuredWhenOf(FrozenStep step) {
    for (final String key in _structuredTimeKeys) {
      final Object? value = step.payload[key];
      if (value is! String) continue;
      final String text = value.trim();
      if (text.isEmpty) continue;
      final RegExpMatch? match = RegExp(
        r'^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})'
        r'(?::\d{2}(?:\.\d+)?)?(Z|[+-]\d{2}:\d{2})?)?',
      ).firstMatch(text);
      if (match == null) continue;
      final String? hour = match.group(4);
      final String? minute = match.group(5);
      if (hour == null || minute == null) {
        return '${match.group(1)}-${match.group(2)}-${match.group(3)}';
      }
      final String? offset = match.group(6);
      // 写链冻结时 DateTime 会归一成 UTC（例如用户写的 +08:00 变成前一日
      // 23:50Z）。带非零偏移的字符串保留原墙上时间；Z / +00:00 则按设备
      // 本地时区还原，否则确认卡会整整差一个时区。
      if (offset == 'Z' || offset == '+00:00' || offset == '-00:00') {
        final DateTime local = DateTime.parse(text).toLocal();
        return '${_two(local.year)}-${_two(local.month)}-${_two(local.day)} '
            '${_two(local.hour)}:${_two(local.minute)}';
      }
      return '${match.group(1)}-${match.group(2)}-${match.group(3)} '
          '$hour:$minute';
    }
    return null;
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  /// 从任意说明文本中确定性抽取时间短语，供远端审批卡复用同一口径。
  /// 不读当前时间；没有可识别的时间返回 null。
  static String? whenFromText(String text) {
    final RegExpMatch? match = _whenPattern.firstMatch(text);
    return match?.group(0)?.trim();
  }

  /// 在哪：显式 where 优先，其余复用文件夹/清单口径。
  static String? _whereOf(FrozenStep step) {
    final Object? explicit = step.payload['where'];
    if (explicit is String && explicit.trim().isNotEmpty) return explicit.trim();
    return _folderOf(step);
  }

  /// 是否改动已有：update/delete 或带 before 基线即为改动，否则只新建。
  static String? _touchesExistingOf(List<FrozenStep> steps) {
    if (steps.isEmpty) return null;
    final bool touches = steps.any(
      (FrozenStep step) =>
          step.operation == 'update' ||
          step.operation == 'delete' ||
          step.payload['before'] is Map,
    );
    return touches ? '是，改动了已有内容' : '否，只新建';
  }

  /// domain → 用户看得懂的类型名。
  static String _kindOf(String domain) => switch (domain) {
    'task' => 'task',
    'records' => 'record',
    'file' => 'file',
    _ => domain,
  };

  /// 标题：创建取 `title`，更新取「字段名 → 新值」的简写，删除明说。
  static String _titleOf(FrozenStep step) {
    final Object? title = step.payload['title'];
    if (step.operation == 'create' && title is String && title.isNotEmpty) {
      return title;
    }
    if (step.operation == 'delete') {
      // **删除必须明说**：契约 §6.1.2 要求删除单独授权，摘要上含糊其辞
      // 等于让用户在不知道后果的情况下确认。
      final String name = (title is String && title.isNotEmpty) ? title : '#${step.payload['id']}';
      return '删除「$name」';
    }
    if (step.operation == 'update') {
      final String name = (title is String && title.isNotEmpty) ? title : '#${step.payload['id']}';
      return '修改「$name」';
    }
    return step.operation;
  }

  /// 正文长度：所有业务步的 `content` / `body` / `text` 字段长度之和。
  ///
  /// **为什么是所有步而不是主步**：批内多步可能各带正文，
  /// 只报主步会让用户以为总量很小。
  static int _bodyLengthOf(List<FrozenStep> steps) {
    int total = 0;
    for (final FrozenStep step in steps) {
      for (final String key in <String>['content', 'body', 'text', 'description']) {
        final Object? value = step.payload[key];
        if (value is String) total += value.length;
      }
    }
    return total;
  }

  /// 文件夹或清单。
  static String? _folderOf(FrozenStep step) {
    final Object? folder = step.payload['folderPath'];
    if (folder is String && folder.isNotEmpty) return folder;
    final Object? list = step.payload['listId'];
    if (list != null) return '清单 #$list';
    return null;
  }

  /// 任务层级提示：批内出现 `parentTaskId` 时明示「是子任务」。
  static String? _hierarchyOf(List<FrozenStep> steps) {
    final int withParent = steps
        .where((FrozenStep s) => s.payload['parentTaskId'] != null)
        .length;
    if (withParent == 0) return null;
    return '其中 $withParent 条是子任务';
  }

  /// 更新前后差异（只对 update 步）。
  ///
  /// **只报键名与新旧值，不报正文**——正文可能很长，摘要要短；
  /// 完整正文与结构由「可展开」承担（契约 §6.1.2 末句）。
  static String? _differenceOf(List<FrozenStep> steps) {
    final List<String> parts = <String>[];
    for (final FrozenStep step in steps) {
      if (step.operation != 'update') continue;
      final Object? before = step.payload['before'];
      final Object? after = step.payload['after'];
      if (before is Map && after is Map) {
        for (final Object? key in after.keys) {
          if (before[key] != after[key]) {
            parts.add('$key: ${before[key]} → ${after[key]}');
          }
        }
      }
    }
    if (parts.isEmpty) return null;
    // **排序保证确定性**：Map 的迭代顺序在不同构造路径下可能不同。
    parts.sort();
    return parts.join('；');
  }
}
