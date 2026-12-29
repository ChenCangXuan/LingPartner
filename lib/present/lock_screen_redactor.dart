/// 锁屏快照脱敏（契约 `07` §7.8.5 PR2）。
///
/// **契约原文**：
/// > PR2 | occurrence 快照写入时必须已脱敏（redaction 前置，`08` 章）；
/// >       锁屏侧**不做二次判断** | 单测：含敏感字段的输入经快照生成后断言不含
///
/// 「**redaction 前置**」这四个字是关键：脱敏发生在**写入侧**（Dart），
/// 而不是显示侧（Kotlin）。理由三条：
///
/// 1. **锁屏侧不该有判断能力**。如果锁屏要自己判断「这段是不是敏感」，
///    它就得知道敏感词表——那等于把一份策略复制到第二个地方，
///    两处必然漂移（§3.10.2「禁止维护第二份手写清单」的同一道理）。
/// 2. **落盘位置也安全**。快照是持久化的（`partner_wakes` 一类载体），
///    脱敏前置意味着**磁盘上也没有原文**。事后脱敏做不到这一点。
/// 3. **审计可控**。写一次脱敏一次，脱敏规则改动只影响新写入的快照，
///    不会让历史数据在下次显示时突然变样。
///
/// **本文件只做「锁屏可展示性」这一层**：把不该出现在锁屏上的字段替换成占位。
/// 更完整的脱敏（PII、凭据、路径）归 `08` 章观察域，那时会扩展 [SensitiveRules]。
library;

/// 脱敏后的锁屏展示文本。
class RedactedText {
  const RedactedText({
    required this.text,
    required this.wasRedacted,
    this.reason,
  });

  /// 可直接上屏的文本。
  final String text;

  /// 是否发生过替换（供审计：锁屏上出现多少条「已脱敏」）。
  final bool wasRedacted;

  /// 触发替换的类别（不含原文，可安全记日志）。
  final String? reason;
}

/// 敏感模式表。
///
/// **这是唯一真源**：锁屏侧不另存一份。新增规则只改这里。
abstract final class SensitiveRules {
  /// 每条规则：`(类别, 正则, 替换成)`。
  ///
  /// 顺序即优先级——**先匹配的先生效**，因为有些模式会互相包含
  /// （邮箱里含 `@`，路径里含 `/`）。
  static final List<(String, RegExp, String)> patterns =
      <(String, RegExp, String)>[
        // **URL 必须排在最前**：凭据规则会把 `?token=x` 替换掉，
        // 那之后 URL 结构就断了，URL 规则再也匹配不到。
        // 顺序即优先级，这一点写在 [SensitiveRules.patterns] 的注释里。
        // URL（可能含 token 或内网地址）。
        (
          'url',
          RegExp(r'https?://\S+'),
          '[链接已隐藏]',
        ),
        // 凭据类：token / key / password 后面跟值。
        (
          'credential',
          // **不用 `(?i)` 内联标志**：Dart 的 `valid_regexps` 按 ECMAScript 语法
          // 校验，内联标志在那里非法（运行时其实是支持的）。
          // 用 `caseSensitive: false` 参数表达大小写不敏感。
          // **边界表达要小心**：`(?:[^A-Za-z]|$)` 会把 `=` 吃掉，
          // 导致后面的 `[:=]` 匹配不到——首版就是这样，`token=abc` 完全没被隐藏。
          // 正确做法：用「前面不是字母」做左边界，`[:=]` 直接紧跟关键字，
          // 右边不设边界（值一直吃到空白或行尾）。
          RegExp(
            r'(?:^|[^A-Za-z])(token|api[_-]?key|secret|password|passwd|pwd)\s*[:=]\s*\S+',
            caseSensitive: false,
          ),
          '[凭据已隐藏]',
        ),
        // 邮箱。
        (
          'email',
          RegExp(r'[\w.+-]+@[\w-]+\.[\w.-]+'),
          '[邮箱已隐藏]',
        ),
        // 中文口语里的凭据表述（2026-11-08 补，审计 A8-01 的实测反例）。
        //
        // **为什么英文规则不够**：上一条 `credential` 只认 `token=xxx`
        // `password: xxx` 这种「关键字 + 分隔符 + 值」的形态。而真实用户
        // 用中文写任务标题时是「密码是 abc123」「口令：hunter2」——
        // 关键字后面跟的是「是」「为」「：」，不是 `=`。
        //
        // 这不是过度设计：审计 A8-01 举的例子就是「任务名叫『密码是
        // abc123』就会明文出现在锁屏上」。只修接线不修规则，那条缺陷仍在。
        (
          'credential-zh',
          RegExp(
            r'(密码|口令|密钥|秘钥|验证码|身份证|银行卡)\s*(?:是|为|:|：|=)\s*\S+',
          ),
          '[凭据已隐藏]',
        ),
        // 长数字串（手机号、卡号、身份证）。
        (
          'number',
          RegExp(r'\b\d{7,}\b'),
          '[号码已隐藏]',
        ),
        // 文件路径（暴露设备结构）。
        //
        // 用「两段以上的分隔路径」这个更朴素的判据，不写嵌套字符类：
        // 之前那版 `(?:[A-Za-z]:\\|/)(?:[^\s/\\]+[/\\]){2,}` 在 Dart 的
        // `valid_regexps` 下被判非法——嵌套转义太容易写错，而路径匹配
        // 不需要那么精确（多隐藏一点无妨，少隐藏才危险）。
        (
          'path',
          RegExp('[A-Za-z]:[\\\\/][^\\s]*[\\\\/][^\\s]*|[\\\\/][^\\s/]+[\\\\/][^\\s/]+[\\\\/]'),
          '[路径已隐藏]',
        ),
      ];

  /// 单个字段的长度上限。
  ///
  /// 锁屏是「一眼扫过」的表面，超过这个长度必然被截断——
  /// **不如在写入时就截断**，让「锁屏上看到的是全部」这件事为真。
  static const int maxLockScreenChars = 80;
}

/// 锁屏快照脱敏器。
abstract final class LockScreenRedactor {
  /// 私人/私密范围笔记在锁屏与群摘要里的通用占位。
  static const String privateNotePlaceholder = '一条私人记录';

  static const RedactedText _privateNoteText = RedactedText(
    text: privateNotePlaceholder,
    wasRedacted: true,
    reason: 'private-note',
  );

  /// 脱敏一段准备进 occurrence 快照的文本。
  ///
  /// 返回的 [RedactedText.text] **可以直接上锁屏**——不需要锁屏侧再判断。
  static RedactedText redact(String input, {bool isPrivateNote = false}) {
    if (isPrivateNote) return _privateNoteText;
    String out = input;
    String? firstReason;

    for (final (String kind, RegExp pattern, String replacement)
        in SensitiveRules.patterns) {
      if (pattern.hasMatch(out)) {
        firstReason ??= kind;
        out = out.replaceAll(pattern, replacement);
      }
    }

    // 换行压成空格：锁屏是单行/双行展示，换行会把布局撑破。
    out = out.replaceAll(RegExp(r'\s+'), ' ').trim();

    // 超长截断（保留省略号，让用户知道还有内容）。
    if (out.length > SensitiveRules.maxLockScreenChars) {
      out = '${out.substring(0, SensitiveRules.maxLockScreenChars - 1)}…';
      firstReason ??= 'too-long';
    }

    return RedactedText(
      text: out,
      wasRedacted: firstReason != null,
      reason: firstReason,
    );
  }

  /// 脱敏一个 occurrence 快照的标题与正文。
  static ({RedactedText title, RedactedText body}) redactOccurrence({
    required String title,
    required String body,
    bool isPrivateNote = false,
  }) {
    if (isPrivateNote) {
      return (title: _privateNoteText, body: _privateNoteText);
    }
    return (title: redact(title), body: redact(body));
  }

  /// 私人范围笔记的标题脱敏：直接替换为通用占位。
  static RedactedText redactNoteTitle({
    required String title,
    required bool isPrivateNote,
  }) => redact(title, isPrivateNote: isPrivateNote);

  /// 私人范围笔记的正文/标题一起脱敏。
  static ({RedactedText title, RedactedText body}) redactNoteOccurrence({
    required String title,
    required String body,
    required bool isPrivateNote,
  }) =>
      redactOccurrence(title: title, body: body, isPrivateNote: isPrivateNote);

  /// 群讨论摘要行：私人笔记只输出通用占位，不回显标题或正文。
  static String redactGroupSummary({
    required String title,
    required String body,
    required bool isPrivateNote,
  }) {
    if (isPrivateNote) return privateNotePlaceholder;
    final ({RedactedText title, RedactedText body}) redacted = redactOccurrence(
      title: title,
      body: body,
    );
    if (redacted.title.text.isEmpty) return redacted.body.text;
    if (redacted.body.text.isEmpty) return redacted.title.text;
    return '${redacted.title.text}：${redacted.body.text}';
  }
}
