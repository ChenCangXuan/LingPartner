import 'material_collection_request.dart' show MaterialCollectionCandidate;

/// 仅用来检查用户明确要求的插入动作是否遗漏，永远不能用来授予收藏或写入权限。
Set<int> explicitlyInsertedSlots(
  String input,
  List<MaterialCollectionCandidate> files,
) {
  if (files.isEmpty ||
      input.length > 2048 ||
      RegExp(r'[「」“”"？?\x60]|例如|假设|取消|改为|改成|算了').hasMatch(input)) {
    return const {};
  }
  final required = <int>{};
  for (final clause
      in input.replaceAll(RegExp(r'\s+'), '').split(RegExp(r'[，,；;。\n]'))) {
    if (RegExp(r'别|不要|不必|不用|不放|不插|无需|资料库|收藏').hasMatch(clause) ||
        !RegExp(r'插入|插[到在进]|放[在至入进到]|附[至到在上]|嵌入|插图').hasMatch(clause)) {
      continue;
    }
    final count = RegExp(r'(?:这|两者中)?([两二三四234])份(?:文件|附件|资料)')
        .firstMatch(clause);
    const numbers = {'两': 2, '二': 2, '三': 3, '四': 4, '2': 2, '3': 3, '4': 4};
    if (RegExp(r'全部附件|所有附件|全部文件|所有文件').hasMatch(clause) ||
        (count != null && numbers[count[1]] == files.length)) {
      required.addAll(List.generate(files.length, (i) => i + 1));
      continue;
    }
    for (final (i, f) in files.indexed) {
      if (clause.contains(f.name.replaceAll(RegExp(r'\s+'), ''))) {
        required.add(i + 1);
      }
    }
    final images = [
      for (final (i, f) in files.indexed)
        if (f.isImage) i + 1,
    ];
    final tables = [
      for (final (i, f) in files.indexed)
        if (RegExp(
          r'\.(?:xlsx|csv|tsv)$',
          caseSensitive: false,
        ).hasMatch(f.name))
          i + 1,
    ];
    if (images.length == 1 && RegExp(r'照片|图片|原图|插图|把图|图放').hasMatch(clause)) {
      required.add(images.single);
    }
    if (tables.length == 1 && RegExp(r'表格|预算表|工作簿|把表|表放|和表').hasMatch(clause)) {
      required.add(tables.single);
    }
  }
  return Set.unmodifiable(required);
}
