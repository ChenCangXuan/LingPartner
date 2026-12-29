/// 基于 `re_highlight` 的分块语法高亮器。
///
/// 配色全部派生自 `PartnerTokenColors` 语义令牌，自动适配全站浅/深主题与调色板；
/// 超长代码按块缓存（LRU 64 块，单块上限 20,000 字符），兼顾跨行语法准确度与滚动帧率。
///
/// ## 为什么放在 `lib/widgets/` 而不是远控预览目录
///
/// 对话正文的代码块与远控文档预览的代码块要用同一套着色，而前者在
/// `lib/widgets/common/rich_markdown/`。把着色器留在 `lib/features/remote_workbench/`
/// 会让共享件反过来依赖 features 层，方向是错的；因此着色器下沉到这里，
/// 远控侧改为 re-export，既有调用点路径不变。
library;

import 'package:flutter/material.dart';
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cmake.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/csharp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/diff.dart';
import 'package:re_highlight/languages/dockerfile.dart';
import 'package:re_highlight/languages/dos.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/gradle.dart';
import 'package:re_highlight/languages/graphql.dart';
import 'package:re_highlight/languages/groovy.dart';
import 'package:re_highlight/languages/ini.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/lua.dart';
import 'package:re_highlight/languages/makefile.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/nginx.dart';
import 'package:re_highlight/languages/perl.dart';
import 'package:re_highlight/languages/php.dart';
import 'package:re_highlight/languages/powershell.dart';
import 'package:re_highlight/languages/properties.dart';
import 'package:re_highlight/languages/protobuf.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/r.dart';
import 'package:re_highlight/languages/ruby.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/scala.dart';
import 'package:re_highlight/languages/scss.dart';
import 'package:re_highlight/languages/shell.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:re_highlight/re_highlight.dart';

import '../../../core/theme/partner_token_colors.dart';

const int _kMaxChunkChars = 20000;
const int _kMaxCacheEntries = 64;

final Highlight _kHighlighter = Highlight()
  ..registerLanguages(<String, Mode>{
    'bash': langBash,
    'c': langC,
    'cmake': langCmake,
    'cpp': langCpp,
    'csharp': langCsharp,
    'css': langCss,
    'dart': langDart,
    'diff': langDiff,
    'dockerfile': langDockerfile,
    'dos': langDos,
    'go': langGo,
    'gradle': langGradle,
    'graphql': langGraphql,
    'groovy': langGroovy,
    'ini': langIni,
    'java': langJava,
    'javascript': langJavascript,
    'json': langJson,
    'kotlin': langKotlin,
    'lua': langLua,
    'makefile': langMakefile,
    'markdown': langMarkdown,
    'nginx': langNginx,
    'perl': langPerl,
    'php': langPhp,
    'powershell': langPowershell,
    'properties': langProperties,
    'protobuf': langProtobuf,
    'python': langPython,
    'r': langR,
    'ruby': langRuby,
    'rust': langRust,
    'scala': langScala,
    'scss': langScss,
    'shell': langShell,
    'sql': langSql,
    'swift': langSwift,
    'typescript': langTypescript,
    'xml': langXml,
    'yaml': langYaml,
  });

const Map<String, String> _kLanguageAliases = <String, String>{
  'js': 'javascript',
  'jsx': 'javascript',
  'mjs': 'javascript',
  'cjs': 'javascript',
  'ts': 'typescript',
  'tsx': 'typescript',
  'py': 'python',
  'sh': 'bash',
  'zsh': 'bash',
  'console': 'shell',
  'yml': 'yaml',
  'toml': 'ini',
  'cfg': 'ini',
  'conf': 'ini',
  'env': 'properties',
  'html': 'xml',
  'htm': 'xml',
  'xhtml': 'xml',
  'svg': 'xml',
  'plist': 'xml',
  'h': 'c',
  'cc': 'cpp',
  'cxx': 'cpp',
  'hpp': 'cpp',
  'c++': 'cpp',
  'cs': 'csharp',
  'rs': 'rust',
  'kt': 'kotlin',
  'kts': 'kotlin',
  'md': 'markdown',
  'mdx': 'markdown',
  'patch': 'diff',
  'rb': 'ruby',
  'ps1': 'powershell',
  'pwsh': 'powershell',
  'bat': 'dos',
  'cmd': 'dos',
  'gql': 'graphql',
  'proto': 'protobuf',
  'jsonl': 'json',
  'jsonc': 'json',
  'json5': 'json',
  'less': 'scss',
  'docker': 'dockerfile',
  'make': 'makefile',
};

final Map<(String, String, int, int, int, int, int, int), TextSpan>
_kChunkSpanCache =
    <(String, String, int, int, int, int, int, int), TextSpan>{};

/// 将语言标识或扩展名归一为 `re_highlight` 支持的语言名；不支持时返回 `null`。
String? normalizeHighlightLanguage(String? language) {
  if (language == null) return null;
  final String lower = language.trim().toLowerCase();
  if (lower.isEmpty) return null;
  final String resolved = _kLanguageAliases[lower] ?? lower;
  return _kHighlighter.listLanguages().contains(resolved) ? resolved : null;
}

/// 按文件路径推断 `re_highlight` 高亮语言名；未知返回 `null`。
String? previewLanguageForPath(String path) {
  final String normalized = path.replaceAll('\\', '/');
  final int slash = normalized.lastIndexOf('/');
  final String name = slash < 0 ? normalized : normalized.substring(slash + 1);
  final String lowerName = name.toLowerCase();
  if (lowerName == 'dockerfile') return 'dockerfile';
  if (lowerName == 'makefile') return 'makefile';
  final int dot = lowerName.lastIndexOf('.');
  if (dot <= 0 || dot >= lowerName.length - 1) return null;
  return normalizeHighlightLanguage(lowerName.substring(dot + 1));
}

/// 从 `PartnerTokenColors` 派生 `re_highlight` 主题样式表（零硬编码色值）。
Map<String, TextStyle> buildPartnerHighlightTheme(PartnerTokenColors tokens) {
  final TextStyle keyword = TextStyle(
    color: tokens.primaryText,
    fontWeight: FontWeight.w600,
  );
  final TextStyle stringStyle = TextStyle(color: tokens.statusSuccess);
  final TextStyle numberStyle = TextStyle(color: tokens.statusWarning);
  final TextStyle commentStyle = TextStyle(
    color: tokens.textTertiary,
    fontStyle: FontStyle.italic,
  );
  final TextStyle infoStyle = TextStyle(color: tokens.statusInfo);
  final TextStyle errorStyle = TextStyle(color: tokens.statusError);
  return <String, TextStyle>{
    'root': TextStyle(color: tokens.textPrimary),
    'keyword': keyword,
    'built_in': keyword,
    'selector-tag': keyword,
    'meta-keyword': keyword,
    'string': stringStyle,
    'attr': stringStyle,
    'attribute': stringStyle,
    'addition': stringStyle,
    'template-tag': stringStyle,
    'template-variable': stringStyle,
    'number': numberStyle,
    'literal': numberStyle,
    'symbol': numberStyle,
    'bullet': numberStyle,
    'variable': numberStyle,
    'type': infoStyle,
    'class': infoStyle,
    'title': infoStyle,
    'title.class': infoStyle,
    'title.function': infoStyle,
    'section': infoStyle,
    'name': infoStyle,
    'tag': infoStyle,
    'comment': commentStyle,
    'quote': commentStyle,
    'doctag': commentStyle,
    'meta': commentStyle,
    'deletion': errorStyle,
    'regexp': errorStyle,
  };
}

/// 使用 `re_highlight` 对代码片段做分块语法高亮；语言未知或超单块上限时返回 `null`。
TextSpan? tryHighlightWithReHighlight(
  String source, {
  required String? language,
  required PartnerTokenColors tokens,
  required TextStyle baseStyle,
}) {
  final String? lang = normalizeHighlightLanguage(language);
  if (lang == null || source.isEmpty || source.length > _kMaxChunkChars) {
    return null;
  }
  final (String, String, int, int, int, int, int, int) cacheKey = (
    source,
    lang,
    tokens.textPrimary.toARGB32(),
    tokens.primaryText.toARGB32(),
    tokens.statusSuccess.toARGB32(),
    tokens.statusWarning.toARGB32(),
    tokens.statusInfo.toARGB32(),
    tokens.textTertiary.toARGB32(),
  );
  final TextSpan? cached = _kChunkSpanCache.remove(cacheKey);
  if (cached != null) {
    _kChunkSpanCache[cacheKey] = cached;
    return cached;
  }
  try {
    final HighlightResult result = _kHighlighter.highlight(
      code: source,
      language: lang,
    );
    final TextSpanRenderer renderer = TextSpanRenderer(
      baseStyle,
      buildPartnerHighlightTheme(tokens),
    );
    result.render(renderer);
    final TextSpan? span = renderer.span;
    if (span == null) return null;
    _kChunkSpanCache[cacheKey] = span;
    if (_kChunkSpanCache.length > _kMaxCacheEntries) {
      _kChunkSpanCache.remove(_kChunkSpanCache.keys.first);
    }
    return span;
  } on Object {
    return null;
  }
}

/// 语法高亮：已知语言优先经 `re_highlight` 真实语法树着色，未知语言或超大单块回退轻量纯 Dart 着色。
///
/// 回退那一路保证「任何围栏都不会因为语言没登记而变成一片死板的单色」：
/// 注释、字符串、数字、关键字四种基本色由令牌派生，深浅主题自动跟随。
TextSpan buildHighlightedCodeSpan(
  String source, {
  required PartnerTokenColors tokens,
  required TextStyle baseStyle,
  String? language,
}) {
  final TextSpan? highlighted = tryHighlightWithReHighlight(
    source,
    language: language,
    tokens: tokens,
    baseStyle: baseStyle,
  );
  if (highlighted != null) return highlighted;

  final Color commentColor = tokens.textTertiary;
  final Color keywordColor = tokens.primaryText;
  final Color stringColor = tokens.statusSuccess;
  final Color numberColor = tokens.statusWarning;

  final RegExp tokenRe = RegExp(
    r'(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/|<!--[\s\S]*?-->|'
    r'"(?:\\.|[^"\\])*"|'
    r"'(?:\\.|[^'\\])*'|"
    r'\b(?:import|export|library|part|class|enum|mixin|extension|typedef|void|final|const|var|late|async|await|return|if|else|for|while|switch|case|default|try|catch|finally|throw|true|false|null|function|let|from|def|async|struct|impl|pub|fn|match|package|fun|val|object|SELECT|FROM|WHERE|INSERT|UPDATE|DELETE)\b|'
    r'\b\d+(?:\.\d+)?\b)',
  );

  final List<InlineSpan> spans = <InlineSpan>[];
  int cursor = 0;
  for (final RegExpMatch m in tokenRe.allMatches(source)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: source.substring(cursor, m.start)));
    }
    final String lexeme = m.group(0)!;
    final Color color;
    if (lexeme.startsWith('//') ||
        lexeme.startsWith('#') ||
        lexeme.startsWith('/*') ||
        lexeme.startsWith('<!--')) {
      color = commentColor;
    } else if (lexeme.startsWith('"') || lexeme.startsWith("'")) {
      color = stringColor;
    } else if (RegExp(r'^\d').hasMatch(lexeme)) {
      color = numberColor;
    } else {
      color = keywordColor;
    }
    spans.add(
      TextSpan(
        text: lexeme,
        style: TextStyle(color: color),
      ),
    );
    cursor = m.end;
  }
  if (cursor < source.length) {
    spans.add(TextSpan(text: source.substring(cursor)));
  }
  return TextSpan(style: baseStyle, children: spans);
}
