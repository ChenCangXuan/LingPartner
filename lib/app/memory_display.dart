import '../data/memory/memory_document.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_types.dart';

/// 记忆类型的人话（11 种 wire 值全覆盖；未识别走兜底，**不甩枚举名**）。
String memoryTypeWord(String wire) {
  return switch (wire) {
    'work_context' => '工作上下文',
    'environment_fact' => '环境事实',
    'episode' => '一段经历',
    'impression_relation' => '印象与关系',
    'belief' => '看法',
    'action_experience' => '做事经验',
    'self_narrative' => '伙伴自述',
    'self_state' => '伙伴近况',
    'index' => '记忆目录',
    'portrait' => '画像',
    'anchor' => '伙伴设定',
    _ => '类型不明',
  };
}

/// 记忆状态的人话（5 种 wire 值全覆盖）。
String memoryStatusWord(String wire) {
  return switch (wire) {
    'candidate' => '待定',
    'active' => '在用',
    'stale' => '已过期',
    'retracted' => '已撤回',
    'archived' => '已归档',
    _ => '状态不明',
  };
}

String memoryAreaWord(MemoryArea? area) {
  if (area != null) {
    for (final type in MemoryType.values) {
      if (MemoryArea.areaOfType(type) == area) return memoryTypeWord(type.wire);
    }
  }
  return '其他记忆';
}

String memorySourceWord(String source) => switch (source.split(':').first) {
  'session' => '对话',
  'task' => '任务',
  'event' => '活动',
  'record' => '记录',
  'file' => '文件',
  'day' => '当日日记',
  'episode' => '一段经历',
  _ => switch (MemoryType.tryParseIdPrefix(source)) {
    final type? => memoryTypeWord(type.wire),
    null => '其他来源',
  },
};

/// 只处理 EpisodeStore 生成的日记尾注及与来源一致的行末引用。
final _diaryFooter = RegExp(
  r'\r?\n- 覆盖区间：\d{4}-\d\d-\d\dT\S+ → \d{4}-\d\d-\d\dT\S+\r?\n- 显著性：\d+(?:\.\d+)?$',
);
final _diaryItem = RegExp(
  r'^(- (?:经历|任务|记录|活动)：)(.*)（([^（）]+)）$',
  multiLine: true,
);

String memoryDisplayBody(MemoryDocument document) {
  final body = document.body.trim();
  if (document.type != MemoryType.episode || !_diaryFooter.hasMatch(body)) {
    return body;
  }
  final sources = document.sources?.toSet() ?? const <String>{};
  return body
      .replaceFirst(_diaryFooter, '')
      .trimRight()
      .replaceFirst(
        RegExp(r'本日共 \d+ 项变化，压成一条日记：任务 \d+、记录 \d+、活动 \d+、经历 \d+。'),
        '这一天的记录',
      )
      .replaceAllMapped(_diaryItem, (match) {
        final ref = match[3]!;
        if (!sources.contains(ref)) return match[0]!;
        final summary = match[2] == ref ? '暂无摘要' : match[2];
        return '${match[1]}$summary';
      });
}
