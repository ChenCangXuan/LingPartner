part of 'conversation_memory_extractor.dart';

const int _maxExtractValidationAttempts = 3;

const String _conversationExtractSystemPrompt =
    '你是对话长期记忆候选抽取器。只输出 JSON 数组，不要任何解释或 markdown 代码块。\n'
    '每个元素形如：{"type":"episode|impression_relation|belief|work_context|environment_fact|action_experience",'
    '"summary":"一句简短摘要","body":"详细事实或判断正文","seqs":[消息seq数字],'
    '"confidence":0.7,"salience":0.6,"counterparty":"可选对象名","verified_single_source":false}\n'
    '规则：\n'
    '1. 只抽取输入对话中明确出现或可核实的长期事实、稳定偏好与真实工作上下文，不得编造。\n'
    '2. 每条必须引用输入 messages 中真实存在的 seq 数组。\n'
    '3. type 必须严格属于上述六类 L3 之一，不得产出 self_narrative 或 portrait。\n'
    '4. 当条目来自用户明确当面陈述的长期事实/个人约束或经核实的客观环境与工作事实时，设置 "verified_single_source": true（明确陈述 confidence >= 0.85；单次模糊推测保持 false 且 confidence <= 0.7）。\n'
    '5. 严禁把单次软件故障排查、临时报错（如 401/界面缺陷/权限报错）、一次性任务分工指令或工具不可用吐槽抽取为长期 belief、environment_fact 或 work_context。';

String _buildExtractionRetryPrompt(int attempt, List<String> issues) {
  final StringBuffer buffer = StringBuffer()
    ..writeln('第 $attempt 次记忆抽取未通过校验，请逐条修正以下问题后重新输出完整 JSON 数组：');
  for (int i = 0; i < issues.length; i++) {
    buffer.writeln('${i + 1}. ${issues[i]}');
  }
  buffer.write('只输出修正后的合法 JSON 数组。');
  return buffer.toString();
}

class _ExtractParseOutcome {
  const _ExtractParseOutcome({required this.items, required this.issues});

  final List<_ExtractedItem> items;
  final List<String> issues;
}

class _ExtractedItem {
  const _ExtractedItem({
    required this.type,
    required this.summary,
    required this.body,
    required this.seqs,
    required this.confidence,
    required this.salience,
    required this.counterparty,
    this.verifiedSingleSource = false,
  });

  final MemoryType type;
  final String summary;
  final String body;
  final List<int> seqs;
  final double confidence;
  final double salience;
  final String counterparty;
  final bool verifiedSingleSource;
}

_ExtractParseOutcome _parseAndValidateExtractionResponse(
  String raw, {
  required Set<int> validSeqs,
}) {
  String text = raw.trim();
  if (text.startsWith('```')) {
    final int firstNl = text.indexOf('\n');
    final int lastFence = text.lastIndexOf('```');
    if (firstNl > 0 && lastFence > firstNl) {
      text = text.substring(firstNl + 1, lastFence).trim();
    }
  }
  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const _ExtractParseOutcome(
      items: <_ExtractedItem>[],
      issues: <String>['输出不是合法 JSON 数组，请只输出 JSON 数组'],
    );
  }
  if (decoded is! List) {
    return const _ExtractParseOutcome(
      items: <_ExtractedItem>[],
      issues: <String>['根节点必须是 JSON 数组 [...]'],
    );
  }

  final List<_ExtractedItem> out = <_ExtractedItem>[];
  final List<String> issues = <String>[];
  for (int i = 0; i < decoded.length; i++) {
    final int idx = i + 1;
    final Object? entry = decoded[i];
    if (entry is! Map) {
      issues.add('第 $idx 条必须是 JSON 对象');
      continue;
    }
    final MemoryType? type = MemoryType.tryParse(entry['type']);
    if (type == null || !type.isL3) {
      issues.add('第 $idx 条 type "${entry['type']}" 必须属于六类 L3 之一');
    }
    final Object? rawSummary = entry['summary'];
    final String summaryText = rawSummary is String ? rawSummary.trim() : '';
    if (summaryText.isEmpty) {
      issues.add('第 $idx 条 summary 不能为空');
    } else if (summaryText.runes.length > MemoryLimits.maxSummaryLength) {
      issues.add(
        '第 $idx 条 summary 超过 ${MemoryLimits.maxSummaryLength} 字上限（当前 ${summaryText.runes.length} 字）',
      );
    }
    final Object? rawBody = entry['body'];
    final String body = (rawBody is String && rawBody.trim().isNotEmpty)
        ? rawBody.trim()
        : summaryText;
    if (body.isEmpty) {
      issues.add('第 $idx 条 body 不能为空');
    }

    final List<int> seqs = <int>[];
    final Object? rawSeqs = entry['seqs'];
    if (rawSeqs != null) {
      if (rawSeqs is! List) {
        issues.add('第 $idx 条 seqs 必须是整数数组');
      } else {
        for (final Object? s in rawSeqs) {
          if (s is! int || (validSeqs.isNotEmpty && !validSeqs.contains(s))) {
            issues.add('第 $idx 条 seqs 包含无效或清单外序号 "$s"');
          } else {
            seqs.add(s);
          }
        }
      }
    }

    double confidence = 0.7;
    final Object? confRaw = entry['confidence'];
    if (confRaw != null) {
      if (confRaw is! num) {
        issues.add('第 $idx 条 confidence 必须是 0.0–1.0 数字');
      } else {
        final double v = confRaw.toDouble();
        if (v.isNaN || v < 0.0 || v > 1.0) {
          issues.add('第 $idx 条 confidence 超出 0.0–1.0 范围（当前 $v）');
        } else {
          confidence = v;
        }
      }
    }

    double salience = 0.5;
    final Object? salRaw = entry['salience'];
    if (salRaw != null) {
      if (salRaw is! num) {
        issues.add('第 $idx 条 salience 必须是 0.0–1.0 数字');
      } else {
        final double v = salRaw.toDouble();
        if (v.isNaN || v < 0.0 || v > 1.0) {
          issues.add('第 $idx 条 salience 超出 0.0–1.0 范围（当前 $v）');
        } else {
          salience = v;
        }
      }
    }

    final Object? cpRaw = entry['counterparty'];
    final String counterparty = (cpRaw is String && cpRaw.trim().isNotEmpty)
        ? cpRaw.trim()
        : 'user';
    final bool verifiedSingleSource =
        entry['verifiedSingleSource'] == true ||
        entry['verified_single_source'] == true;
    if (type != null &&
        type.isL3 &&
        summaryText.isNotEmpty &&
        summaryText.runes.length <= MemoryLimits.maxSummaryLength &&
        body.isNotEmpty) {
      out.add(
        _ExtractedItem(
          type: type,
          summary: summaryText,
          body: body,
          seqs: seqs,
          confidence: confidence,
          salience: salience,
          counterparty: counterparty,
          verifiedSingleSource: verifiedSingleSource,
        ),
      );
    }
  }
  return _ExtractParseOutcome(
    items: issues.isEmpty ? out : const <_ExtractedItem>[],
    issues: List<String>.unmodifiable(issues),
  );
}
