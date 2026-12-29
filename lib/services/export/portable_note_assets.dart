part of 'portable_note_exporter.dart';

/// 笔记从一个扁平的编号资料包导入时，资料库保留的是原名，网页引用的却是
/// 包内名。只复用已选资料与同一组连续编号，绝不从网页打开路径、扫描目录
/// 或拉取外链。显式 relativePath、已有原名和正文中的稳定身份优先。
Future<({Map<String, String> names, List<String> missing})> _numberedAssets(
  _NoteLinks links,
  Map<String, PortableNoteAttachment> sources,
  Map<String, ({int size, String hash})> verified,
  Map<String, Uint8List> recovered,
  Map<String, String> recoveredPaths,
) async {
  final names = <String, String>{};
  final missing = <String>[];
  final byNumber = <int, String>{};
  final paired = <String>{};
  final captions = <String, String>{};
  final numbered = RegExp(r'^assets/(\d{2,})[-_][^/]+\.[a-zA-Z0-9]+$');
  bool conflict = false;
  void offer(String path, {bool companion = false}) {
    if (!_validAssetPath(path, 'assets')) return;
    final m = numbered.firstMatch(path);
    if (m == null) return;
    final n = int.tryParse(m[1]!);
    if (n == null || n < 1) return;
    if (companion) paired.add(path);
    if (byNumber.putIfAbsent(n, () => path) != path) conflict = true;
  }

  for (final path in links.assetPaths) {
    offer(path);
  }
  const maxHtmlBytes = 2 * 1024 * 1024;
  for (final file in sources.values) {
    final info = verified[file.id];
    if (info == null ||
        info.size > maxHtmlBytes ||
        (file.mediaType != 'text/html' &&
            _mediaType(file.originalName) != 'text/html') ||
        (file.relativePath.isNotEmpty &&
            p.posix.dirname(file.relativePath) != 'assets')) {
      continue;
    }
    final digest = file.expectedSha256.toLowerCase();
    try {
      final bytes =
          (_isDigest(digest) ? recovered[digest] : null) ??
          await File(
                (_isDigest(digest) ? recoveredPaths[digest] : null) ??
                    file.path,
              )
              .openRead(0, info.size)
              .fold<BytesBuilder>(
                BytesBuilder(copy: false),
                (builder, chunk) => builder..add(chunk),
              )
              .then<Uint8List>((b) => b.takeBytes());
      if (sha256.convert(bytes).toString() != info.hash) continue;
      final html = utf8.decode(bytes, allowMalformed: true);
      for (final token in _NoteLinks._tag.allMatches(html)) {
        for (final attr in _NoteLinks._attr.allMatches(token[0]!)) {
          if (!const {
            'src',
            'href',
            'poster',
          }.contains(attr[1]!.toLowerCase())) {
            continue;
          }
          final raw = _NoteLinks._attributeValue(attr)
              .trim()
              .split(RegExp('[?#]'))
              .first;
          final name = _NoteLinks._decode(raw)
              .replaceFirst(RegExp(r'^\./'), '');
          if (name.contains('/') || name.contains(r'\')) continue;
          offer('assets/$name', companion: true);
          if (attr[1]!.toLowerCase() == 'href' &&
              paired.contains('assets/$name')) {
            final caption = RegExp(
              r'([^<]{1,100})</a\s*>',
              caseSensitive: false,
            ).matchAsPrefix(html, token.end)?[1]?.trim();
            if (caption != null && caption.isNotEmpty) {
              captions['assets/$name'] = caption;
            }
          }
        }
      }
    } on FileSystemException {
      // 写包时还会校验实际复制的文件，期间失去的原件不能被替换。
      continue;
    }
  }
  if (paired.isEmpty) return (names: names, missing: missing);

  // 有明确正文引用时按首次出现去重；只有篇末资料时沿用入库次序。
  // 一旦组内缺号、重号、格式错位或与已绑定文件名冲突，就不推定任何别名。
  final order = <String>{
    for (final key in links.labels.keys)
      if (sources.containsKey(key)) key,
    ...sources.keys,
  }.toList();
  final ordered = byNumber.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final existing = <String, String?>{};
  for (final item in sources.values) {
    final name = item.relativePath.isNotEmpty
        ? item.relativePath
        : 'assets/${p.windows.basename(item.originalName)}';
    existing[name] = existing.containsKey(name) ? null : item.id;
  }
  final complete =
      ordered.length >= 2 &&
      ordered.length <= order.length &&
      ordered.first.key == 1 &&
      ordered.last.key == ordered.length;
  if (!conflict && complete) {
    // 网页可能先于其引用的图片插入。选定的整组必须能按编号逐项对应。
    bool matches(List<String> ids) => ordered.every((pair) {
      final id = ids[pair.key - 1];
      final source = sources[id]!;
      return (!existing.containsKey(pair.value) ||
              existing[pair.value] == id) &&
          (source.relativePath.isEmpty || source.relativePath == pair.value) &&
          p.windows.extension(source.originalName).toLowerCase() ==
              p.posix.extension(pair.value).toLowerCase();
    });
    final ids = matches(order) ? order : sources.keys.toList();
    if (matches(ids)) {
      for (final pair in ordered) {
        names[ids[pair.key - 1]] = pair.value;
      }
      // 同名文件若可用正文标签和网页锚文本一一核实，允许正文以不同的顺序介绍它们。
      // 核对时忽略“手机端”与“手机”这类设备称谓差异，不对标题做模糊猜测。
      String normalize(String s) =>
          s.replaceAll(RegExp(r'\s+|(?<=手机|电脑|平板|桌面|移动)端'), '');
      final explicit = <String, String>{};
      for (final pair in ordered) {
        final caption = captions[pair.value];
        final file = sources[ids[pair.key - 1]]!;
        if (caption == null || file.relativePath.isNotEmpty) continue;
        final candidates = names.keys.where(
          (id) =>
              sources[id]!.relativePath.isEmpty &&
              sources[id]!.originalName == file.originalName &&
              normalize(links.labels[id] ?? sources[id]!.label) ==
                  normalize(caption),
        );
        if (candidates.length == 1) explicit[candidates.single] = pair.value;
      }
      if (explicit.isNotEmpty &&
          explicit.keys
              .map((id) => names[id])
              .toSet()
              .containsAll(explicit.values)) {
        names.addAll(explicit);
      }
    }
  }
  for (final path in paired) {
    if (!names.containsValue(path) &&
        existing[path] == null &&
        !links.assetPaths.contains(path)) {
      missing.add('网页配套文件 · ${p.posix.basename(path)}');
    }
  }
  return (names: names, missing: missing);
}
