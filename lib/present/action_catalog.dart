// 由 scripts/check_action_catalog.py --write 生成，不要手改；真源是 lib/present/action_slots.dart 的 24 条槽位声明。
library;

/// 注入系统提示词的唯一动作槽位表（契约 `07` §7.6.6）。
///
/// **字节稳定性是硬要求**：同一代际内两次装配必须逐字节相同，
/// 否则 system prompt 前缀变一字节 → KV cache 全失效 → 每轮按全价重算。
/// 所以本常量不含任何插值、时间、随机。
const String kActionCatalogAppendix = '''
句末写 `[[emo:<槽位id>]]`，`槽位id` 取自上面的槽位表，一次至多一个。
严肃、失败、安全场景不写表情。
表情只表达心情，不承载业务指令，不替代回答。
festival 是应景槽位：今天是否过节、是否应季由本地日历决定播哪一条，你随时可以点名它表达应景与祝福。
| 槽位：含义 |
| `idle`：无事待命 |
| `listening`：在听你说 |
| `thinking`：在想事情 |
| `speaking`：在说话 |
| `executing`：在忙手上的活 |
| `waiting_confirmation`：等你确认 |
| `happy`：开心 |
| `sad`：低落 |
| `surprised`：惊讶 |
| `shy`：害羞 |
| `angry`：生气 |
| `sleepy`：困了 |
| `cheering`：加油打气 |
| `sorry`：抱歉 |
| `warm`：贴心陪伴 |
| `greeting`：打个招呼 |
| `celebrate`：庆祝成果 |
| `playing`：玩耍 |
| `dancing`：唱歌跳舞 |
| `magic`：施法变戏法 |
| `eating`：吃东西 |
| `stretching`：伸展身体 |
| `waking`：刚醒过来 |
| `festival`：应景过节 |
''';
