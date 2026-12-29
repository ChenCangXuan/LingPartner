/// 首条消息的组成（支柱四第 1 条：原生 DSH 模型去重，外部 ACP 桥接通道保留轻量兜底）。
///
/// 从 `assignment_service.dart` 拆出：那个文件撞上了行数棘轮上限（只降不升），
/// 而这段是「首条消息怎么拼」的纯函数，不依赖端口、不依赖数据库，拆走零风险。
/// 旧导入路径不变——`assignment_service.dart` 仍 `export` 本文件。
library;

abstract final class FirstMessageComposer {
  static final RegExp _externalBridgeRx = RegExp(
    r'(?:^|[/:])(antigravity|claude-code|codex-cli|codex-acp|dsh-agy-link|agy-link|agy|acp|external-acp)(?:$|[/:])|agy-link|external-acp',
  );

  /// 识别外部 ACP 桥接模型（与宿主 `progress_nudge.mjs::EXTERNAL_BRIDGE_PROVIDERS` 对称）。
  static bool isExternalAcpBridgeModel(String? modelId) {
    final String normalized = (modelId ?? '').trim().toLowerCase();
    return normalized.isNotEmpty && _externalBridgeRx.hasMatch(normalized);
  }

  static String compose({
    required String? instructions,
    required String reportContract,
    String? modelId,
    bool? includeReportContract,
  }) {
    final String body = (instructions ?? '').trim();
    final bool shouldAppend =
        includeReportContract ?? isExternalAcpBridgeModel(modelId);
    if (!shouldAppend) return body.isNotEmpty ? body : reportContract;
    if (body.isEmpty) return reportContract;
    return '$body\n\n---\n\n$reportContract';
  }

  static String withUploadedAttachments({
    required String? instructions,
    required List<({String name, String path, int bytes})> uploaded,
  }) {
    if (uploaded.isEmpty) return instructions ?? '';
    final StringBuffer buffer = StringBuffer();
    final String body = (instructions ?? '').trim();
    if (body.isNotEmpty) {
      buffer.writeln(body);
      buffer.writeln();
    }
    buffer.writeln('[已上传工作区附件]');
    for (final ({String name, String path, int bytes}) file in uploaded) {
      buffer.writeln('- ${file.name} -> ${file.path} (${file.bytes} bytes)');
    }
    return buffer.toString().trim();
  }
}
