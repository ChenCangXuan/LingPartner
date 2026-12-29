import 'dart:convert';

import '../../core/diagnostics/diagnostic_event.dart';
import 'partner_link_base.dart';

/// 诊断专用传输的严格结构化载荷。字段与取值均为闭集，不接受任意文本或
/// 业务字段；整包编码后须不超过 64 KiB。
final class PartnerDiagnosticsPayload {
  PartnerDiagnosticsPayload._(this.canonical);

  static const maxBytes = DiagnosticPart.maxBytes;
  static const maxEvents = DiagnosticPart.maxEvents;
  static final RegExp validId = RegExp(r'^[0-9a-f]{32}$');

  /// 由严格白名单字段重建的规范 JSON，保留事件顺序。
  final String canonical;

  /// 校验并重建原始 JSON。重复键、未知键、非整数字段、越界时间或超长包一律拒绝。
  static PartnerDiagnosticsPayload parse(String raw, {required String id}) {
    if (!validId.hasMatch(id)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.invalidFrame, '诊断编号格式有误。');
    }
    final bytes = utf8.encode(raw);
    if (bytes.isEmpty || bytes.length > maxBytes) partnerLinkInvalid();
    final Object? decoded;
    try {
      decoded = decodePartnerLinkJson(raw, maxBytes: maxBytes);
    } on FormatException {
      partnerLinkInvalid();
    }
    final String canonical;
    try {
      canonical = DiagnosticPart.parse(decoded, id: id).encode();
    } on FormatException {
      partnerLinkInvalid();
    }
    if (utf8.encode(canonical).length > maxBytes) partnerLinkInvalid();
    return PartnerDiagnosticsPayload._(canonical);
  }
}
