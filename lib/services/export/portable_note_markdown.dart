part of 'portable_note_exporter.dart';

/// 所有路径只参与本篇原件的查表。正文、HTML 和文件名均不能提供读盘权限。
class _NoteLinks {
  _NoteLinks(
    this.body,
    this.sources, {
    Map<String, String> aliases = const {},
  }) {
    for (final source in sources.values) {
      if (source.path.isNotEmpty) {
        _index(_normalizeLocal(source.path), source.id);
        final stem = p.windows.basenameWithoutExtension(source.path);
        if (_isDigest(stem)) _index('sha:${stem.toLowerCase()}', source.id);
      }
      if (_isDigest(source.expectedSha256)) {
        _index('sha:${source.expectedSha256.toLowerCase()}', source.id);
      }
      final name = p.windows.basename(source.originalName);
      if (name.isNotEmpty) {
        for (final prefix in ['', 'assets/', '附件/']) {
          _index('$prefix$name', source.id);
        }
      }
    }
    for (final source in sources.values) {
      if (source.relativePath.isNotEmpty) {
        _targets[source.relativePath] = source.id;
      }
    }
    _targets.addAll(aliases);
    _scan();
  }

  final String body;
  final Map<String, PortableNoteAttachment> sources;
  final _targets = <String, String?>{};
  final labels = <String, String>{};
  final assetPaths = <String>{};
  final _links =
      <
        ({
          int start,
          int end,
          String id,
          String label,
          String marker,
          String suffix,
          bool explicit,
        })
      >[];

  void _index(String key, String id) {
    _targets[key] = !_targets.containsKey(key) || _targets[key] == id
        ? id
        : null;
  }

  static String _decode(String target) {
    try {
      if (!target.contains('%')) return target;
      final encoded = target.replaceAllMapped(
        RegExp(r'[^\x00-\x7f]+'),
        (m) => Uri.encodeComponent(m[0]!),
      );
      return Uri.decodeComponent(encoded);
    } on FormatException {
      return target;
    } on ArgumentError {
      return target;
    }
  }

  static String _normalizeLocal(String target) => target
      .replaceAll(r'\', '/')
      .replaceFirst(RegExp(r'^file://', caseSensitive: false), '')
      .replaceFirst(RegExp(r'^/(?=[A-Za-z]:/)'), '');

  static final _attachment = RegExp(r'^attachment://', caseSensitive: false);
  static final _private = RegExp(
    r'(?:content:|file:/|attachment:|\b[a-z]:[\\/]|\\\\|/(?:data|storage|sdcard|home|Users|private|var|tmp)/)',
    caseSensitive: false,
  );
  static final _protocol = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:');
  static final _local = RegExp(
    r'^(?:/|[a-z]:/|content:|file:|attachment:|~\/|\.\.\/)',
    caseSensitive: false,
  );

  String? _resolve(String raw) {
    if (_attachment.hasMatch(raw)) {
      return _decode(raw.substring('attachment://'.length));
    }
    final path = _normalizeLocal(_decode(raw))
        .replaceFirst(RegExp(r'^\./'), '');
    if (path.startsWith('assets/')) assetPaths.add(path);
    if (_targets.containsKey(path)) return _targets[path] ?? '\x00$path';
    if (_local.hasMatch(path) || _local.hasMatch(raw)) {
      final stem = p.posix.basenameWithoutExtension(path).toLowerCase();
      return (_isDigest(stem) ? _targets['sha:$stem'] : null) ?? '\x00$path';
    }
    if (path.startsWith('assets/') ||
        path.startsWith('附件/') ||
        (path.isNotEmpty &&
            !path.startsWith('#') &&
            !_protocol.hasMatch(path) &&
            p.posix.extension(path).isNotEmpty)) {
      return '\x00$path';
    }
    return null;
  }

  static final _fence = RegExp(r'^ {0,3}(\x60{3,}|~{3,})(.*)$');
  static final _token = RegExp(
    r'\\[!\\\[]|(\x60+)|(!?)\[((?:\\.|[^\[\]\\]|\[[^\[\]]*\])*)\]\('
    r'|^ {0,3}\[([^\[\]\r\n]+)\]:[ \t]*(?:\r?\n[ \t]*)?([^\r\n]+)'
    r'''|<([a-z][\w:-]*\b(?:[^<>"']|"[^"]*"|'[^']*')*)>'''
    r'|<([^<>\r\n]+)>'
    r'''|((?:\b(?:content://|file:/+|attachment://|[a-z]:[\\/]))[^\s<>"'\x60，。；\]\[)]+)''',
    multiLine: true,
    caseSensitive: false,
  );
  static final _title = RegExp(r'''\s+(?:"[^"]*"|'[^']*'|\([^()]*\))\s*$''');
  static final _attr = RegExp(
    r'''(?:^|\s)([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''',
    caseSensitive: false,
  );
  static final _tagName = RegExp(
    r'^[a-z][\w-]*(?=\s|/|$)',
    caseSensitive: false,
  );
  static final _tag = RegExp(
    r'''<(?:img|a|source|link|video|audio|script)\b(?:[^<>"']|"[^"]*"|'[^']*')*>''',
    caseSensitive: false,
  );

  static String _attributeValue(Match m) => (m[2] ?? m[3] ?? m[4] ?? '')
      .replaceAll('&amp;', '&')
      .replaceAll('&colon;', ':')
      .replaceAllMapped(RegExp(r'&#(x[0-9a-f]+|\d+);', caseSensitive: false), (
        m,
      ) {
        final code = m[1]!.toLowerCase();
        final n = code.startsWith('x')
            ? int.tryParse(code.substring(1), radix: 16)
            : int.tryParse(code);
        return n != null && n > 0 && n <= 0x10ffff
            ? String.fromCharCode(n)
            : '';
      });

  void _scan() {
    String? fence;
    var offset = 0;
    var start = 0;
    for (final row in body.split('\n')) {
      final marker = _fence.firstMatch(row.trimRight());
      if (marker != null) {
        if (fence == null) {
          _scanText(start, offset);
          fence = marker[1];
        } else if (marker[1]!.startsWith(fence) && marker[2]!.trim().isEmpty) {
          start = offset + row.length + 1;
          fence = null;
        }
      }
      offset += row.length + 1;
    }
    if (fence == null && start < body.length) _scanText(start, body.length);
  }

  void _scanText(int from, int until) {
    final text = body.substring(from, until);
    int next = 0;
    while (next < text.length) {
      final token = _token.allMatches(text, next).firstOrNull;
      if (token == null) break;
      next = token.end;
      final start = from + token.start;
      final end = from + token.end;
      final ticks = token[1];
      if (ticks != null) {
        final close = text.indexOf(ticks, token.end);
        if (close >= 0) next = close + ticks.length;
      } else if (token[2] != null) {
        final close = _closeParen(text, token.end);
        if (close < 0) continue;
        final target = text.substring(token.end, close);
        // 外层网络链接不能遮住内嵌的本机图片。
        if (token[3]!.contains('](')) {
          final inner = token[3]!;
          final offset = start + token[2]!.length + 1;
          _scanText(offset, offset + inner.length);
          _add(from + token.end, from + close, '资料', 'nested', target);
        } else {
          _add(start, from + close + 1, token[3]!, token[2]!, target);
        }
        next = close + 1;
      } else if (token[4] != null) {
        _add(start, end, token[4]!, ':', token[5]!);
      } else if (token[6] != null || token[7] != null) {
        final inner = token[6] ?? token[7]!;
        if (RegExp(r'^/[a-zA-Z][\w:-]*\s*$').hasMatch(inner)) continue;
        if (_tagName.hasMatch(inner) && !_protocol.hasMatch(inner)) {
          _scanTag(start, end, inner);
        } else if (_local.hasMatch(_normalizeLocal(_decode(inner))) ||
            _attachment.hasMatch(inner) ||
            inner.startsWith('assets/')) {
          _add(start, end, '', 'auto', inner);
        }
      } else if (token[8] != null) {
        _add(start, end, '', 'auto', token[8]!);
      }
    }
  }

  void _scanTag(int start, int end, String inner) {
    final tag = _tagName.firstMatch(inner)![0]!.toLowerCase();
    final attrs = _attr
        .allMatches(inner.replaceFirst(RegExp(r'/\s*$'), ''))
        .toList();
    final hasCandidates = attrs.any(
      (a) => const {'srcset', 'data-src'}.contains(a[1]!.toLowerCase()),
    );
    var alt = '';
    for (final a in attrs) {
      if (a[1]!.toLowerCase() == 'alt') alt = _attributeValue(a);
    }
    final image = tag == 'img';
    final main = image ? 'src' : 'href';
    for (final attr in attrs) {
      final name = attr[1]!.toLowerCase();
      final value = _attributeValue(attr);
      if (!hasCandidates &&
          (image || tag == 'a') &&
          name == main &&
          _add(start, end, alt, image ? 'img' : 'a', value)) {
        return;
      }
    }
    // 其它标签及候选图地址逐个处理，保留外部网址与非路径属性。
    for (final attr in attrs) {
      final name = attr[1]!.toLowerCase();
      final value = attr[2] ?? attr[3] ?? attr[4]!;
      final offset =
          start +
          1 +
          attr.start +
          attr[0]!.indexOf(value, attr[0]!.indexOf('=') + 1);
      if (name == 'srcset') {
        for (final item in RegExp(r'(?:^|,)\s*([^\s,]+)').allMatches(value)) {
          final raw = item[1]!;
          _add(
            offset + item.end - raw.length,
            offset + item.end,
            alt,
            'attr',
            raw,
          );
        }
      } else if (const {
        'href',
        'src',
        'poster',
        'data',
        'xlink:href',
        'data-src',
        'action',
      }.contains(name)) {
        _add(offset, offset + value.length, alt, 'attr', _attributeValue(attr));
      } else if (_private.hasMatch(_decode(_attributeValue(attr)))) {
        _add(
          offset,
          offset + value.length,
          '',
          'attr',
          'file:/${_attributeValue(attr)}',
        );
      }
    }
  }

  bool _add(
    int start,
    int end,
    String label,
    String marker,
    String destination,
  ) {
    final raw = destination.trim();
    final suffix = _title.firstMatch(raw)?[0] ?? '';
    var target = raw.substring(0, raw.length - suffix.length);
    if (target.startsWith('<') && target.endsWith('>')) {
      target = target.substring(1, target.length - 1);
    }
    target = target.replaceAll(r'\(', '(').replaceAll(r'\)', ')').trim();
    if (target.startsWith('#')) return false;
    final index = target.indexOf('#');
    final fragment = index < 0 ? '' : target.substring(index);
    final id = _resolve(index < 0 ? target : target.substring(0, index));
    if (id == null) {
      // 网址本身可保留，但显示文字里也可能嵌有自动链接。
      if ((marker == '' || marker == '!') && _private.hasMatch(label)) {
        final offset = start + marker.length + 1;
        _scanText(offset, offset + label.length);
      }
      return false;
    }
    if (_private.hasMatch(_decode(label)) ||
        label.contains(RegExp(r'<[^>]+>'))) {
      label = '资料';
    }
    final display = label.replaceAll(r'\[', '[').replaceAll(r'\]', ']').trim();
    if ((labels[id] ?? '').isEmpty) {
      labels[id] = marker == ':'
          ? sources[id]?._title ?? display
          : display.isNotEmpty
          ? display
          : sources[id]?._title ?? (marker == 'img' ? '图片' : '资料');
    }
    _links.add((
      start: start,
      end: end,
      id: id,
      label: label,
      marker: marker,
      suffix: _private.hasMatch(_decode('$fragment$suffix'))
          ? ''
          : suffix.isEmpty
          ? fragment
          : '$fragment ${suffix.trim()}',
      explicit: _attachment.hasMatch(target),
    ));
    return true;
  }

  static int _closeParen(String text, int start) {
    var level = 1;
    String? quote;
    for (int i = start; i < text.length; i++) {
      final char = text[i];
      if (char == r'\') {
        i++;
        continue;
      }
      if (quote != null) {
        if (char == quote) quote = null;
        continue;
      }
      if (char == '<' && text.substring(start, i).trim().isEmpty) {
        quote = '>';
        continue;
      }
      if ((char == '"' || char == "'") &&
          i > start &&
          text[i - 1].trim().isEmpty) {
        quote = char;
        continue;
      }
      if (char == '(') {
        level++;
      } else if (char == ')' && --level == 0) {
        return i;
      }
    }
    return -1;
  }

  String rewrite(
    Map<String, NoteShareMaterial> materials, {
    required bool legacyShare,
  }) {
    final out = StringBuffer();
    int offset = 0;
    for (final link in _links) {
      out.write(body.substring(offset, link.start));
      final item = materials[link.id];
      final label = link.label.isNotEmpty
          ? link.label
          : _escapeLabel(sources[link.id]?._title ?? labels[link.id] ?? '资料');
      final path = item == null ? '' : _linkPath(item.entryName, legacyShare);
      final htmlPath = const HtmlEscape(HtmlEscapeMode.attribute)
          .convert('$path${link.suffix}');
      final gone = '$label（未随包导出）';
      switch (link.marker) {
        case 'img':
          out.write(
            item == null
                ? _escapeLabel(gone)
                : '<img src="$htmlPath" alt="${const HtmlEscape(HtmlEscapeMode.attribute).convert(label)}">',
          );
        case 'a':
          out.write(item == null ? '<a>（未随包导出）' : '<a href="$htmlPath">');
        case 'attr':
          out.write(item == null ? '#missing' : htmlPath);
        case 'nested':
          out.write(item == null ? '#missing' : '$path${link.suffix}');
        case ':':
          out.write(
            item == null ? gone : '[${link.label}]: $path${link.suffix}',
          );
        default:
          final marker = link.marker == 'auto' ? '' : link.marker;
          out.write(
            item == null ? gone : '$marker[$label]($path${link.suffix})',
          );
      }
      offset = link.end;
    }
    out.write(body.substring(offset));
    return out.toString();
  }
}

String _linkPath(String name, bool legacy) {
  final path = name
      .replaceAll('%', '%25')
      .replaceAll('(', '%28')
      .replaceAll(')', '%29')
      .replaceAll('#', '%23')
      .replaceAll('[', '%5B')
      .replaceAll(']', '%5D');
  return legacy ? path : path.replaceAll(' ', '%20');
}

String _escapeLabel(String raw) => raw
    .replaceAll(RegExp(r'[\r\n]+'), ' ')
    .replaceAll(r'\', r'\\')
    .replaceAll('[', r'\[')
    .replaceAll(']', r'\]');

String _renderNote({
  required String title,
  required String body,
  required Iterable<NoteShareMaterial> tail,
  required List<String> missing,
  required bool missingByChoice,
  required bool legacyShare,
}) {
  final out = StringBuffer();
  if (!RegExp(r'^\s*#\s', multiLine: true).hasMatch(body)) {
    out.writeln('# ${title.trim().isEmpty ? '未命名笔记' : title.trim()}');
    out.writeln();
  }
  out.write(body);
  if (!body.endsWith('\n')) out.writeln();
  if (tail.isNotEmpty) {
    out.writeln('\n---\n\n## 资料\n');
    for (final item in tail) {
      final label = _escapeLabel(
        item.title.trim().isEmpty
            ? p.posix.basename(item.entryName)
            : item.title,
      );
      final path = _linkPath(item.entryName, legacyShare);
      final type = item.mediaType.isEmpty
          ? _mediaType(item.entryName)
          : item.mediaType;
      if (type.startsWith('image/')) {
        out.writeln('![$label]($path)\n');
      } else {
        out.writeln('- [$label]($path)');
      }
    }
  }
  if (missing.isNotEmpty) {
    out.writeln('\n## 未随包导出\n');
    out.writeln(missingByChoice ? '这些资料按你的选择没有随包导出：\n' : '以下资料缺少可核实的原件：\n');
    for (final label in missing) {
      out.writeln('- ${_escapeLabel(label)}');
    }
  }
  return out.toString();
}
