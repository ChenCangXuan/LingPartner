import '../../remote/partner_link/partner_desktop_chat_protocol.dart';
import '../../remote/partner_link/partner_note_creation.dart';
import '../../services/export/portable_note_exporter.dart'
    show PortableNoteAttachment;
import '../local_rpc_types.dart';

final _noteBodyControl = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

bool _validBody(String body, {required bool allowEmpty}) =>
    (allowEmpty || body.trim().isNotEmpty) &&
    body.length <= 32768 &&
    !_noteBodyControl.hasMatch(body);

String _fallbackNoteLabel(String raw, {required bool image}) {
  final normalized = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.isEmpty) return image ? '图片' : '附件';
  final value = String.fromCharCodes(normalized.runes.take(255));
  return value.isEmpty ? (image ? '图片' : '附件') : value;
}

String? displayNoteReferences(
  String body, {
  Map<String, String> names = const {},
  required bool allowEmpty,
}) {
  try {
    final output = StringBuffer();
    var at = 0;
    for (final reference in PortableNoteAttachment.inlineReferences(body)) {
      if (reference.start < at ||
          reference.end < reference.start ||
          reference.end > body.length) {
        return null;
      }
      output.write(body.substring(at, reference.start));
      final name =
          names[reference.id] ??
          _fallbackNoteLabel(reference.label, image: reference.image);
      output.write(reference.image ? '〔图片：$name〕' : '〔附件：$name〕');
      at = reference.end;
    }
    output.write(body.substring(at));
    final display = output.toString();
    if (!_validBody(display, allowEmpty: allowEmpty) ||
        partnerNoteHasInternalReference(display)) {
      return null;
    }
    return display;
  } on Object {
    return null;
  }
}

String? desktopNoteDisplayBody(RpcValues plan, Object? rawBody) {
  if (rawBody is! String) return null;
  final display = rawBody.replaceAll('\f', '\n');
  final names = <String, String>{};
  final raw = plan['materials'];
  if (raw is List) {
    for (final value in raw) {
      if (value is! RpcValues) continue;
      final id = value['id'];
      final name = value['name'];
      if (id is String &&
          PartnerDesktopChatProtocol.validId(id) &&
          PartnerNoteMaterial.validName(name)) {
        names[id] = name as String;
      }
    }
  }
  return displayNoteReferences(display, names: names, allowEmpty: true);
}

/// 对话、历史和配对预览显示原件名称。保留存储正文原样用于校验和离线导出。
RpcValues displayDesktopPlan(RpcValues plan) {
  if (plan['kind'] != 'note') return plan;
  final body = desktopNoteDisplayBody(plan, plan['body']);
  if (body == null) throw const FormatException();
  return {...plan, 'body': body};
}
