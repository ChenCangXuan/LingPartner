/// 从文本里抽取「被提及的人」（D39 的写入侧规则）。
///
/// ## 为什么需要一条显式规则
///
/// 人物表（`person_relations`）此前只有读链：`PersonTable.upsert` 零调用者，
/// 设备上 `person_relations` 恒 0 行。但库表里**没有任何结构化的人名列**——
/// 任务只有 `title`/`content`，观察段只有 `primaryLabel`，触达只有 `kind`。
/// 因此「谁是这个人」只能从**文本**里按一条**显式、可测**的规则抽取，
/// 不许靠模型猜（猜出来的名字进人物表就是造第二真源）。
///
/// 本文件只定义规则本身，不碰数据库；调用方（`EventEpisodeSource`）把
/// 抽出来的 [PersonDraft] 交给 `PersonTable.upsert`。
///
/// ## 两条规则（其余一律不抽）
///
/// 1. **显式提及标记** `@名字`：用户自己写的「@」就是「这是一个称呼」的信号。
/// 2. **亲属/关系词表**：中文里「给妈妈打电话」这类句子不需要 @，
///    称谓本身就是人称。词表闭集，映射到 `person_relations.relation` 的闭集值。
///
/// 两条都不命中就**不写**——宁可漏，不可编。人物表是「这个人是谁」的真源
/// （契约 `04` §4.6），编一个名字进去，后面所有召回都建在假数据上。
///
/// ## 还要挡掉两类「看着像名字、其实不是人」的东西
///
/// 1. **邮箱域名**：`reader@example.invalid` 里的 `@foxmail` 是邮箱的一部分，
///    不是用户写的提及标记。`@` 因此要求行首或边界字符前置（见 `_isBoundary`），
///    域名另有一张拒绝表兜第二道。
/// 2. **泛指职务与角色**：「领导班子开会」「和同事吃饭」里的「领导」「同事」不指向
///    某一个人。这类词抽进表里会变成一条无主记录，把「这个人是谁」的答案稀释掉。
library;

import '../data/memory/person_table.dart';

/// 关系词表：称谓 → `relation` 闭集值（`04` §4.6.1）。
///
/// 只收**明确指向某一个具体人**的称谓。地点（家/公司）与物件一律不收：契约明确
/// 规定宠物与地点是 `facts` 里的 `pet:`/`place:` 前缀，**不是独立行**。
///
/// 泛指职务与角色（同事/领导/老板/客户/搭档/朋友/好友/同学）同样不收：这类词
/// 不指向某一个具体的人，进人物表就是一条无主记录。它们进 [kGenericMentionDeny]。
const Map<String, String> kPersonRelationTerms = <String, String>{
  // 家人
  '妈妈': 'family',
  '母亲': 'family',
  '妈': 'family',
  '爸爸': 'family',
  '父亲': 'family',
  '爸': 'family',
  '女儿': 'family',
  '儿子': 'family',
  '孩子': 'family',
  '哥哥': 'family',
  '姐姐': 'family',
  '弟弟': 'family',
  '妹妹': 'family',
  '爷爷': 'family',
  '奶奶': 'family',
  '外公': 'family',
  '外婆': 'family',
  // 伴侣
  '老婆': 'partner',
  '妻子': 'partner',
  '老公': 'partner',
  '丈夫': 'partner',
  '女朋友': 'partner',
  '男朋友': 'partner',
  // **不收泛称职务与角色**：同事/领导/老板/客户/搭档/朋友/好友/同学 都不指向
  // 某一个具体的人，见 kGenericMentionDeny。
  // **不收宠物与地点**：契约 04 §4.6.3 明确规定宠物/地点是 facts 里的
  // `pet:`/`place:` 前缀，不是独立行。把它们当人名建行，等于给「这个人是谁」
  // 的真源塞进一条不是人的记录。
};

/// 邮箱域名：`@foxmail` / `@gmail` 这类命中不是人，是邮箱地址的中间段。
///
/// 前置边界已经挡住绝大多数邮箱（`@` 前面紧挨着字母），这张表是第二道闸：
/// 一旦有人写成「发到 @gmail 这个域名」这种带边界的形态，域名也不会被当成名字。
/// 比较时一律 `toLowerCase()`，表内条目本身写小写。
const Set<String> kEmailDomainDeny = <String>{
  'foxmail',
  'gmail',
  'qq',
  '163',
  '126',
  'outlook',
  'icloud',
  'hotmail',
  'yahoo',
  'sina',
  'live',
  'msn',
  'protonmail',
};

/// 统一拒绝表：抽到了也不许进人物表的名字（比较前转小写）。
///
/// 两类来源一并放在这里——邮箱域名，以及不指向具体某人的泛称职务与角色。
/// 合成一张表的理由："谁不许进人物表"只能有一个答案，否则 @ 分支、词表分支、
/// 以后新加的第三条规则各写一套，迟早互相打架。
const Set<String> kGenericMentionDeny = <String>{
  ...kEmailDomainDeny,
  '同事',
  '领导',
  '老板',
  '客户',
  '搭档',
  '朋友',
  '好友',
  '同学',
};

/// 单段文本最多抽几个提及（防一条长文本把人物表灌爆）。
const int kMaxMentionsPerText = 8;

/// 显式提及标记：`@名字`。名字允许汉字、拉丁字母、数字与间隔号，最长 16。
final RegExp _atMention = RegExp(r'@([\u4e00-\u9fa5A-Za-z][\u4e00-\u9fa5A-Za-z0-9_·]{0,15})');

/// 邮箱本地部分（`@` 左边那截）可能出现的 **ASCII** 码元。
///
/// 判据反过来写：**`@` 前面紧挨着这些字符时，它属于一个邮箱地址**，不是提及标记。
/// 比「列一张允许的边界字符表」更稳——后者每遇到一个没想到的标点（英文逗号、
/// 冒号、引号）就会把真实的 @ 提及一起挡掉。
///
/// 为什么在循环里判而不是写进正则：Dart 的 RegExp 不支持 lookbehind，
/// `(?<=...)` 直接编不过，只能取前置码元自己判。
///
/// 只收**左侧**语境——「`@小明，`」这种右边界不用管，正则本身已经在标点处停下。
const Set<int> _emailLocalUnits = <int>{
  0x21, // !
  0x23, // #
  0x24, // $
  0x25, // %
  0x26, // &
  0x27, // '
  0x2A, // *
  0x2B, // +
  0x2D, // -
  0x2E, // .
  0x2F, // /
  0x3D, // =
  0x3F, // ?
  0x5E, // ^
  0x5F, // _
  0x60, // `
  0x7B, // {
  0x7C, // |
  0x7D, // }
  0x7E, // ~
};

/// 从文本抽「被提及的人」。
///
/// - [text]：episode 的标题与正文（同一段文本只抽一次，跨段去重由调用方负责）。
/// - [episodeId]：当前 episode 的 ID，写进 `first_seen`（`04` §4.6.6）。
/// - [mentionedAt]：提及时刻，写进 `last_seen`。
abstract final class PersonMentionExtractor {
  /// 抽取结果按出现顺序返回，同名只出现一次。
  static List<PersonDraft> extract({
    required String text,
    String? episodeId,
    DateTime? mentionedAt,
  }) {
    if (text.trim().isEmpty) return const <PersonDraft>[];
    final List<PersonDraft> out = <PersonDraft>[];
    final Set<String> seen = <String>{};

    // 已被更长的词或 @ 提及占用的字符区间。没有它，「给妈妈打电话」会同时
    // 抽出「妈妈」和「妈」——两个名字进人物表就是两行，而现实里只有一个人。
    final List<int> claimedStart = <int>[];
    final List<int> claimedEnd = <int>[];

    bool covered(int start, int end) {
      for (int i = 0; i < claimedStart.length; i++) {
        if (start >= claimedStart[i] && end <= claimedEnd[i]) return true;
      }
      return false;
    }

    void claim(int start, int end) {
      claimedStart.add(start);
      claimedEnd.add(end);
    }

    /// 记一个名字并返回是否真的记下（调用方据此决定要不要占用字符区间）。
    ///
    /// 拒绝表排在 seen 之前：被拒的名字既不算「已抽到」，也不许占位——
    /// 否则同一个名字后面真正合法的提及会被 seen 挡掉，等于一次误抽连累一段文本。
    bool add(String name, String relation) {
      final String trimmed = name.trim();
      if (trimmed.isEmpty) return false;
      if (kGenericMentionDeny.contains(trimmed.toLowerCase())) return false;
      if (seen.contains(trimmed)) return false;
      if (out.length >= kMaxMentionsPerText) return false;
      seen.add(trimmed);
      out.add(
        PersonDraft(
          name: trimmed,
          relation: relation,
          mentionedAt: mentionedAt,
          firstSeenEpisodeId: episodeId,
        ),
      );
      return true;
    }

    // 规则 1：显式 @ 提及。关系取词表，词表没有就落 other（`04` §4.6.1 的闭集末位）。
    for (final RegExpMatch match in _atMention.allMatches(text)) {
      // `@` 必须位于行首或边界字符之后。reader@example.invalid 里的 `@`
      // 前面紧挨着字母，那是邮箱地址，不是用户写下的提及标记。
      if (match.start > 0 && !_isBoundary(text.codeUnitAt(match.start - 1))) {
        continue;
      }
      final String name = match.group(1) ?? '';
      final bool added = add(name, kPersonRelationTerms[name] ?? 'other');
      // 被拒的名字不占位：它所属的那段文本还归后面的规则二使用。
      if (added) claim(match.start, match.end);
    }

    // 规则 2：关系词表命中。**长词优先**（先试「妈妈」再试「妈」），
    // 且落在更长词已占区间里的出现一律跳过，避免同一个称谓抽出两层。
    final List<String> terms = kPersonRelationTerms.keys.toList()
      ..sort((String a, String b) => b.length.compareTo(a.length));
    for (final String term in terms) {
      int scan = 0;
      bool any = false;
      while (true) {
        final int at = text.indexOf(term, scan);
        if (at < 0) break;
        if (!covered(at, at + term.length)) any = true;
        claim(at, at + term.length);
        scan = at + 1;
      }
      // 词表分支同样过拒绝表：词表里今天没有泛称，但闸放在 add 里，
      // 以后谁把「领导」加回词表也不会再把无主记录灌进人物表。
      if (any) add(term, kPersonRelationTerms[term]!);
    }

    return out;
  }

  /// 该码元是否算「`@` 之前的边界」（行首另行判断）。
  ///
  /// 判据只有一条：**这个 `@` 会不会是邮箱地址的一部分**。邮箱本地部分由 ASCII
  /// 字母、数字与 [`_emailLocalUnits`] 里那些符号组成，所以只要前一个码元落在这个
  /// 集合里，`@` 就是邮箱里的 `@`（reader@example.invalid 由此挡下）。
  ///
  /// 其余一律算边界——包括汉字、全角标点与英文逗号冒号。中文里「和@张伟 说」这种
  /// 连写是常态，用户确实在 @ 人；把非邮箱字符都当边界，才不至于为了躲邮箱把
  /// 真实提及一起杀掉。
  static bool _isBoundary(int unit) {
    if (unit < 0x80) {
      final bool asciiAlnum =
          (unit >= 0x30 && unit <= 0x39) ||
          (unit >= 0x41 && unit <= 0x5A) ||
          (unit >= 0x61 && unit <= 0x7A);
      if (asciiAlnum) return false;
    }
    return !_emailLocalUnits.contains(unit);
  }
}
