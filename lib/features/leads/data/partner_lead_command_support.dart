/// 负责人名册命令的入参整理与回执结构。
///
/// 拆出来只为控制单文件行数，行为与拆分前一致：命令编号、清单、选填项、
/// 比较与指纹的判据都不变。
part of 'partner_lead_registry.dart';

bool _matches(Lead lead, String needle) {
  final Iterable<String> fields = <String>[
    lead.name,
    lead.mandate,
    lead.exclusions,
    ...lead.workspaceRefs,
    ...lead.skillRefs,
    if (lead.defaultEngine != null) lead.defaultEngine!,
  ];
  return fields.any((String value) => value.toLowerCase().contains(needle));
}

bool _validAction(String actionId) {
  final String value = actionId.trim();
  return value.isNotEmpty && value.length <= 200;
}

List<String> _cleanList(List<String> values) {
  final Set<String> seen = <String>{};
  final List<String> result = <String>[];
  for (final String raw in values) {
    final String value = raw.trim();
    if (value.isEmpty || value.length > 240 || !seen.add(value)) continue;
    result.add(value);
    if (result.length == 32) break;
  }
  return result;
}

String? _cleanOptional(String? value) {
  final String trimmed = (value ?? '').trim();
  if (trimmed.isEmpty) return null;
  return trimmed.length > 80 ? trimmed.substring(0, 80) : trimmed;
}

bool _sameList(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (int index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

String _fingerprint(List<Object?> parts) {
  return sha256.convert(utf8.encode(jsonEncode(parts))).toString();
}

final class _Receipt {
  const _Receipt(this.fingerprint, this.resultJson);

  final String fingerprint;
  final String resultJson;
}
