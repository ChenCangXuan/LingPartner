/// 动作槽位表的**唯一声明处**（契约 `07` §7.6.6）。
///
/// ## 这张表是什么
///
/// 模型侧只认这 24 个槽位 id。系统提示词注入的就是本文件的
/// [kActionSlotLabels]（顺序即字节顺序）。槽位**不是**角色包的上限：包内多出来
/// 的动作经 [kLegacySlotAliases] 归到最近的槽位，解析得出路径就照样能播。
///
/// ## 为什么槽位与旧动作 id 要分开
///
/// 旧动作 id（`poke-left`、`building` 这类）是**包内**词汇，随包变化；槽位是
/// **模型侧**词汇闭集，编进提示词就不能随包变（重排一个字节就会让 system prompt
/// 前缀变化、KV cache 全失效）。两者用别名表桥接。
///
/// ## 一致性
///
/// [kLegacySlotAliases] 的真源是 `tools/convert_aboutme_pack.py::SLOT_ALIASES`
/// （转换器独占维护，见裁定文档），本文件是它的 Dart 镜像，由
/// `scripts/check_action_slots.py` 逐项对账，两侧不一致即门禁红。
library;

/// 角色包六槽的 wire id（槽位表的前六条）。
///
/// `ActionPath.slotIds` 直接引用本常量，免第二套翻译表；六槽与槽位表同名同义
/// 是刻意的：包内已有六槽，再为它们起一套槽位名只会多一层映射。
const List<String> kCoreSlotIds = <String>[
  'idle',
  'listening',
  'thinking',
  'speaking',
  'executing',
  'waiting_confirmation',
];

/// 24 条槽位的 wire id，**顺序即注入文本的字节顺序**。
const List<String> kActionSlotIds = <String>[
  ...kCoreSlotIds,
  'happy',
  'sad',
  'surprised',
  'shy',
  'angry',
  'sleepy',
  'cheering',
  'sorry',
  'warm',
  'greeting',
  'celebrate',
  'playing',
  'dancing',
  'magic',
  'eating',
  'stretching',
  'waking',
  'festival',
];

/// 槽位 id → 中文名（键顺序与 [kActionSlotIds] 严格一致）。
const Map<String, String> kActionSlotLabels = <String, String>{
  'idle': '无事待命',
  'listening': '在听你说',
  'thinking': '在想事情',
  'speaking': '在说话',
  'executing': '在忙手上的活',
  'waiting_confirmation': '等你确认',
  'happy': '开心',
  'sad': '低落',
  'surprised': '惊讶',
  'shy': '害羞',
  'angry': '生气',
  'sleepy': '困了',
  'cheering': '加油打气',
  'sorry': '抱歉',
  'warm': '贴心陪伴',
  'greeting': '打个招呼',
  'celebrate': '庆祝成果',
  'playing': '玩耍',
  'dancing': '唱歌跳舞',
  'magic': '施法变戏法',
  'eating': '吃东西',
  'stretching': '伸展身体',
  'waking': '刚醒过来',
  'festival': '应景过节',
};

/// 旧动作 id / 包语义键 → 槽位 id。
///
/// 真源是 `tools/convert_aboutme_pack.py::SLOT_ALIASES`，本表是 Dart 镜像，
/// 由 `scripts/check_action_slots.py` 对账。**归不上就归不上**：不设 `other`
/// 兜底槽，新语义键必须由改包的人显式加一行。
const Map<String, String> kLegacySlotAliases = <String, String>{
  'idle': 'idle',
  'listening': 'listening',
  'thinking': 'thinking',
  'speaking': 'speaking',
  'executing': 'executing',
  'waiting_confirmation': 'waiting_confirmation',
  'happy': 'happy',
  'sad': 'sad',
  'surprised': 'surprised',
  'shy': 'shy',
  'angry': 'angry',
  'sleepy': 'sleepy',
  'cheering': 'cheering',
  'sorry': 'sorry',
  'warm': 'warm',
  'greeting': 'greeting',
  'celebrate': 'celebrate',
  'playing': 'playing',
  'dancing': 'dancing',
  'magic': 'magic',
  'eating': 'eating',
  'stretching': 'stretching',
  'waking': 'waking',
  'festival': 'festival',
  'idle-look': 'idle',
  'idle-spout': 'idle',
  'idle-stretch': 'stretching',
  'music': 'dancing',
  'poke-left': 'shy',
  'poke-right': 'shy',
  'tickle': 'shy',
  'smile-hearts': 'shy',
  'thumbs-up': 'cheering',
  'building': 'executing',
  'carrying': 'executing',
  'compacting': 'executing',
  'conducting': 'executing',
  'sleeping': 'sleepy',
  'error': 'sad',
  'notification': 'greeting',
  'neutral': 'idle',
  'scared': 'surprised',
  'coding': 'executing',
  'counting': 'executing',
  'snacking': 'eating',
  'sweet': 'eating',
  'hotpot': 'eating',
  'fruit': 'eating',
  'tokens': 'eating',
  'resting': 'sleepy',
  'rich': 'celebrate',
  'broke': 'sad',
  'gift': 'festival',
  'working': 'executing',
};

/// 应景槽位在窗口内无候选时的显式回落链（契约 §7.6.6：空窗必须回落）。
///
/// 只有应景槽位需要回落链：其余槽位池空时直接出行内语义标签文本。
const Map<String, List<String>> kSlotFallback = <String, List<String>>{
  'festival': <String>['celebrate', 'warm', 'happy'],
};

/// 把任意 id 归一到槽位 id；本身就是槽位则原样返回，归不上返回 null。
String? normalizeSlotId(String id) {
  if (id.isEmpty) return null;
  if (kActionSlotLabels.containsKey(id)) return id;
  return kLegacySlotAliases[id];
}
