/// 分段切点计算（契约 `04` §4.7.1 四条边界；C0 单元）。
///
/// 只回答一个问题：**下一段该折哪里**。它不生成卡片、不动窗口，纯函数式。
/// 四条边界逐条落在这里：
/// 1. 只在用户消息边界切——切点左端是 `user`，右端落在下一条用户消息之前；
/// 2. 不跨工具调用与其结果——右端不得停在 `toolCall` 上（它的结果不在段内）；
/// 3. 只在保留窗口之外出段——最近 25 轮与最近 10,000 字符两把尺子，
///    **25 轮是下限、10,000 字符是上限，冲突时字符尺胜**（见 [SegmentSelector.keepWindowStart]）；
/// 4. 不许跨过已存在的 digest——digest 是地板，段只能从最后一枚 digest 之后起。
library;

import 'session_window.dart';

/// 一段待折叠区间的端点（闭区间，`seq` 语义）。
typedef SegmentSpan = ({int startSeq, int endSeq});

/// 切点计算器。无状态，可复用。
class SegmentSelector {
  const SegmentSelector();

  /// 返回下一个该折叠的区间；不该折时返回 `null`。
  ///
  /// `null` 的四种来路：窗口为空 / 保留窗口两把尺都未触发（`keepWindowStart == 0`）/
  /// 段起点之前没有用户消息 / 右端之前找不到下一条用户消息边界。
  SegmentSpan? pick(SessionWindow window) {
    final List<SessionEntry> entries = window.entries;
    if (entries.isEmpty) return null;

    final int keepStart = keepWindowStart(entries);
    // 0 只表示「两把尺都没触发」——整窗都在保留窗口里，没有可折的段。
    if (keepStart <= 0) return null;

    // 规则 4：digest 是地板。段只能从最后一枚 digest 之后开始。
    int floor = 0;
    for (int index = 0; index < keepStart; index++) {
      if (entries[index].kind == SessionEntryKind.digest) floor = index + 1;
    }

    // 规则 1：左端必须是用户消息。
    int start = -1;
    for (int index = floor; index < keepStart; index++) {
      if (entries[index].kind == SessionEntryKind.user) {
        start = index;
        break;
      }
    }
    if (start < 0) return null;

    // 右端落在「保留窗口之前最后一条用户消息」之前：整段在窗口之外，
    // 而窗口起点所在的那一轮（若是按字符截断切进去的）留成不完整的尾巴，不动。
    int boundaryUser = -1;
    for (int index = start + 1; index <= keepStart; index++) {
      if (entries[index].kind == SessionEntryKind.user) boundaryUser = index;
    }
    if (boundaryUser < 0) return null;

    int end = boundaryUser - 1;
    // 规则 2：右端不得停在 toolCall 上——那会把调用与它的结果劈开。
    while (end > start && entries[end].kind == SessionEntryKind.toolCall) {
      end -= 1;
    }
    if (end < start) return null;

    // 规则 4 的另一面：段内不许夹着 digest。
    for (int index = start; index <= end; index++) {
      if (entries[index].kind == SessionEntryKind.digest) return null;
    }

    return (startSeq: entries[start].seq, endSeq: entries[end].seq);
  }

  /// 保留窗口的起始下标：这一下标及其右侧的条目一律不动。
  ///
  /// **极性（曾经取反过一次，勿再反）**：返回值是「保护起点」，下标**越大保护越少**。
  /// 两把尺子量的是同一个边界的两侧，语义并不对等：
  ///
  /// - 轮数尺 [_turnsCut]：倒数第 [kKeepWindowTurns] 条用户消息的下标。它是保护**下限**
  ///   ——最近 25 轮必留，折叠点不得比它更靠左；
  /// - 字符尺 [_charsCut]：从尾部逐条累加正文、刚跨过 [kKeepWindowChars] 的那一条的下标。
  ///   它是保护**上限**——留多了就超字符预算，折叠点至少要走到这里。
  ///
  /// 冲突时**字符尺胜**（契约 `04` §4.7.1：25 轮是下限、约 10,000 字符是上限，
  /// 「按字符截断不按轮数硬切」），所以取两把尺中**更大的下标**＝保护更少＝满足字符上限。
  /// 曾经取更小的下标（保护更多），后果是「25 轮本身已超 10,000 字符」或
  /// 「折叠一次后仍超限」的长窗口永远算不出切点，第二次 `pick` 恒返回 null，窗口永久超限。
  ///
  /// 某一把尺**未触发**（用户消息不足 25 条 / 全文不足 10,000 字符）时以另一把为准；
  /// **两把都没触发才返回 0**——此时整窗都在保留窗口内，`pick` 据此返回 null。
  ///
  /// 字符尺按**条目粒度**对齐：跨过阈值的那一条整条留下，所以被保护的字符数可能
  /// 略多于 10,000（最多多出一条正文的长度）；条目不可拆分，这是「按字符截断」在
  /// 消息流上的唯一可行形态。
  int keepWindowStart(List<SessionEntry> entries) {
    final int? turns = _turnsCut(entries);
    final int? chars = _charsCut(entries);
    if (turns == null && chars == null) return 0;
    if (turns == null) return chars!;
    if (chars == null) return turns;
    return turns > chars ? turns : chars;
  }

  /// 轮数尺：倒数第 [kKeepWindowTurns] 条用户消息的下标；不足 25 条用户消息返回 `null`。
  int? _turnsCut(List<SessionEntry> entries) {
    int userSeen = 0;
    for (int index = entries.length - 1; index >= 0; index--) {
      if (entries[index].kind != SessionEntryKind.user) continue;
      userSeen += 1;
      if (userSeen == kKeepWindowTurns) return index;
    }
    return null;
  }

  /// 字符尺：从尾部累加正文，刚达到 [kKeepWindowChars] 的那一条的下标；
  /// 全文不足 10,000 字符返回 `null`。
  int? _charsCut(List<SessionEntry> entries) {
    int chars = 0;
    for (int index = entries.length - 1; index >= 0; index--) {
      chars += entries[index].text.length;
      if (chars >= kKeepWindowChars) return index;
    }
    return null;
  }
}
