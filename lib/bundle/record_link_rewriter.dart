/// 记录正文里文件链接的双向重写（契约 `10` §10.2.3 的 `inline_md`）。
///
/// ## 这个文件补的是什么
///
/// 记录正文（`records_v2.content`）是 Markdown 自由文本，里面的图片/附件链接
/// 指向**本机私有路径**（`/data/user/0/.../file_library/<sha>.png`）。
/// 这种链接有两个问题：
///
/// 1. **跨设备必失效**：另一台设备的路径完全不同；
/// 2. **导出包里读不到**：接收方按那个路径找不到任何东西。
///
/// 所以导出时必须把链接改写成**包内相对路径**（`文件/files/<id>-<名>`），
/// 导入时再改回**本机落盘路径**。契约 P3 的原文是
/// 「`storagePath` 与 `inline_md` 重写后链接有效」——不重写就是死链。
///
/// ## 重写规则（双向同一套，只换映射表）
///
/// 只认 Markdown 的两种链接形态：
///
/// - 图片：`![alt](path)` 与 `![alt](path "title")`
/// - 链接：`[text](path)` 与 `[text](path "title")`
///
/// **只改「目标恰好等于某个已知路径」的那些**。理由：正文里可能有外链
/// （`https://…`）或用户手写的相对路径，那些不该被碰。精确匹配比正则
/// 猜路径安全得多。
///
/// ## 为什么不做 URL 编码/解码
///
/// 本工程的落盘名是 `sha256` + 扩展名（纯 ASCII），包内名是
/// `<id>-<安全名>`（`SafeName` 已过滤）。两边都不含需要转义的字符，
/// 做编解码反而会引入「编了没解」的不对称缺陷。
library;

/// 一条路径映射（`from` → `to`，双向各用一次）。
class LinkRewrite {
  const LinkRewrite({required this.from, required this.to});

  final String from;
  final String to;
}

/// 重写结果。
class LinkRewriteResult {
  const LinkRewriteResult({required this.text, required this.rewritten});

  final String text;

  /// 实际改写了几处。**0 不是失败**——正文里可能本来就没有指向文件的链接。
  final int rewritten;

  @override
  String toString() => 'rewritten=$rewritten';
}

abstract final class RecordLinkRewriter {
  /// Markdown 图片：`![alt](target)` 或 `![alt](target "title")`。
  ///
  /// 分组：1=alt，2=target，3=可选的 title（含引号）。
  static final RegExp _image = RegExp(
    r'!\[([^\]]*)\]\(\s*([^)\s]+)\s*((?:"[^"]*"|\x27[^\x27]*\x27)?)\s*\)',
  );

  /// Markdown 链接：`[text](target)` 或 `[text](target "title")`。
  ///
  /// **必须先跑图片再跑链接**，否则 `![a](p)` 会被链接规则先吃掉 `[a](p)`，
  /// 留下一个孤立的 `!`。
  static final RegExp _link = RegExp(
    r'\[([^\]]+)\]\(\s*([^)\s]+)\s*((?:"[^"]*"|\x27[^\x27]*\x27)?)\s*\)',
  );

  /// 按 [mappings] 重写正文。
  ///
  /// [mappings] 里 `from` 是**要匹配的原文**，`to` 是**替换成的目标**。
  /// 同一份正文可以同时包含「本机路径」与「包内路径」两种写法
  /// （导入后再导出就会这样），所以调用方应把两个方向都传进来。
  static LinkRewriteResult rewrite(
    String text,
    List<LinkRewrite> mappings,
  ) {
    if (text.isEmpty || mappings.isEmpty) {
      return LinkRewriteResult(text: text, rewritten: 0);
    }
    // 精确匹配表：原文 → 目标。**最长优先**，避免短路径是长路径前缀时被先替换。
    final Map<String, String> table = <String, String>{};
    for (final LinkRewrite m in mappings) {
      if (m.from.isEmpty || m.from == m.to) continue;
      table[m.from] = m.to;
    }
    if (table.isEmpty) {
      return LinkRewriteResult(text: text, rewritten: 0);
    }

    int count = 0;

    String replaceTarget(String target) {
      final String? mapped = table[target];
      if (mapped == null) return target;
      count += 1;
      return mapped;
    }

    // 图片先行（见 `_link` 的注释）。
    String out = text.replaceAllMapped(_image, (Match m) {
      final String target = replaceTarget(m.group(2)!);
      return '![${m.group(1)}]($target${m.group(3)!.isEmpty ? '' : ' ${m.group(3)}'})';
    });

    // 链接随后。此时图片已被改写，`![...]` 里的 target 不再是 `from`，
    // 所以不会重复计数。
    out = out.replaceAllMapped(_link, (Match m) {
      final String target = replaceTarget(m.group(2)!);
      return '[${m.group(1)}]($target${m.group(3)!.isEmpty ? '' : ' ${m.group(3)}'})';
    });

    return LinkRewriteResult(text: out, rewritten: count);
  }

  /// 从正文里抽出所有链接目标（诊断与判据用）。
  ///
  /// 返回顺序是「图片在前、链接在后」，与重写顺序一致。
  static List<String> targetsOf(String text) {
    // **先摘掉图片再跑链接规则**：`![a](p)` 同时能被 `_link` 匹配到
    // （`[a](p)` 是它的子串），不摘就会把同一个 target 数两次。
    // 这与 `rewrite` 里「图片先行」的顺序是同一件事的两面。
    final List<String> out = <String>[
      for (final RegExpMatch m in _image.allMatches(text)) m.group(2)!,
    ];
    final String withoutImages = text.replaceAllMapped(
      _image,
      (Match m) => m.group(1)!.isEmpty ? '' : '${m.group(1)}',
    );
    for (final RegExpMatch m in _link.allMatches(withoutImages)) {
      out.add(m.group(2)!);
    }
    return out;
  }
}
