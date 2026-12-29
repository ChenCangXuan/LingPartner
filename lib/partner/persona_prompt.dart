/// persona 提示词解析（契约 `03` §3.9.3；G16）。
///
/// **这条规则防的是一类具体事故：形象与人格错配。**
/// 旧工程出过「大肥鱼的形象配墨理的人格」——技术上两边都"加载成功"，
/// 用户看到的是另一个人。所以解析器必须做三件事：
/// 1. 只认 `assets/prompts_src/partner/persona/<personaKey>.yaml` 一处真源；
/// 2. 校验 YAML 的 `module` / `prompt_type` / `persona_key` 三者自洽；
/// 3. 输出**确定性**（同一资产两次解析字节相同），供 §3.5.5 的快照冻结使用。
library;

import 'package:yaml/yaml.dart';

/// 一份解析后的 persona 提示词（L0 锚点）。
class PersonaPrompt {
  const PersonaPrompt({
    required this.personaKey,
    required this.module,
    required this.content,
  });

  /// 人格 key。**必须与文件名一致**（§3.9.3 的解析纪律）。
  final String personaKey;

  /// YAML 的 `module` 字段，形如 `partner/persona/dafeiyu`。
  final String module;

  /// 正文（`content` 字段，已 trim 尾部换行）。
  final String content;

  /// 正文的 code point 数（§3.5.4 的计数单位）。
  int get charCount => content.runes.length;

  /// 解析结果的稳定指纹（用于「快照对应哪一版资产」）。
  String get fingerprint => '$module#$personaKey#$charCount';
}

/// 解析失败的稳定原因码（供 UI 与日志；不含文件正文）。
enum PersonaParseFailure {
  /// 文件不存在。
  missing,

  /// YAML 解析失败（语法错误）。
  malformed,

  /// 缺 `content`。
  noContent,

  /// `module` 与 personaKey 不匹配。
  moduleMismatch,

  /// `prompt_type` 不是 `system_prompt`。
  wrongPromptType,

  /// `persona_key` 与文件名不匹配。
  keyMismatch,
}

/// 解析结果：成功或带原因的失败。**不用异常**：解析失败是预期分支
/// （资产可能缺失、可能有语法错），调用方要按 fail-closed 降级而不是崩。
class PersonaParseResult {
  const PersonaParseResult.success(PersonaPrompt this.prompt)
    : failure = null;

  const PersonaParseResult.failure(PersonaParseFailure this.failure)
    : prompt = null;

  final PersonaPrompt? prompt;
  final PersonaParseFailure? failure;

  bool get ok => prompt != null;

  String get code => failure?.name ?? 'ok';
}

/// persona 提示词解析器。
abstract final class PersonaPromptParser {
  /// 资产路径的唯一拼法（§3.9.3）。
  static String assetPathFor(String personaKey) =>
      'assets/prompts_src/partner/persona/$personaKey.yaml';

  /// 从资产根解析一个 persona。
  ///
  /// [readAsset] 注入读取函数：生产传 `rootBundle.loadString`，
  /// 测试传内存映射——这样「解析规则」与「平台通道」解耦。
  static Future<PersonaParseResult> parse({
    required String personaKey,
    required Future<String?> Function(String path) readAsset,
  }) async {
    final String? raw = await readAsset(assetPathFor(personaKey));
    if (raw == null || raw.isEmpty) {
      return const PersonaParseResult.failure(PersonaParseFailure.missing);
    }
    return parseYaml(personaKey: personaKey, raw: raw);
  }

  /// 同步解析（便于测试与快照路径）。
  static PersonaParseResult parseYaml({
    required String personaKey,
    required String raw,
  }) {
    Object? doc;
    try {
      doc = loadYaml(raw);
    } catch (_) {
      return const PersonaParseResult.failure(PersonaParseFailure.malformed);
    }
    if (doc is! Map) {
      return const PersonaParseResult.failure(PersonaParseFailure.malformed);
    }

    final Object? module = doc['module'];
    final Object? promptType = doc['prompt_type'];
    final Object? declaredKey = doc['persona_key'];
    final Object? content = doc['content'];

    if (content is! String || content.trim().isEmpty) {
      return const PersonaParseResult.failure(PersonaParseFailure.noContent);
    }
    if (promptType != 'system_prompt') {
      return const PersonaParseResult.failure(
        PersonaParseFailure.wrongPromptType,
      );
    }
    // `module` 必须精确等于 partner/persona/<key>。
    // 这是「形象与人格错配」的第一道拦截：module 写的是别人，
    // 说明这份资产不是给这个 key 用的。
    final String expectedModule = 'partner/persona/$personaKey';
    if (module != expectedModule) {
      return const PersonaParseResult.failure(
        PersonaParseFailure.moduleMismatch,
      );
    }
    // `persona_key` 若声明了就必须与文件名一致（未声明为兼容旧资产）。
    if (declaredKey != null && declaredKey != personaKey) {
      return const PersonaParseResult.failure(PersonaParseFailure.keyMismatch);
    }

    return PersonaParseResult.success(
      PersonaPrompt(
        personaKey: personaKey,
        module: expectedModule,
        content: _trimTrailing(content),
      ),
    );
  }

  static String _trimTrailing(String text) {
    int end = text.length;
    while (end > 0) {
      final String ch = text[end - 1];
      if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
        end--;
      } else {
        break;
      }
    }
    return text.substring(0, end);
  }
}
