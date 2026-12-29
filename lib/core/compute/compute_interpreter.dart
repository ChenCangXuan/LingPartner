/// compute 的词法、语法树与解析器（契约 `02` §2.2.2B T6）。
///
/// **语言不是 Dart**。形态是「Dart 形状的表达式 + 多步脚本」：字面量、变量绑定、
/// 算术/比较/逻辑、`if/else`、`for ... in`、`while`、`fn`、`return`、下标与成员访问、
/// 字符串拼接。契约要的是「执行一段 Dart 表达式或脚本」的**能力形状**，不是 Dart 的
/// 全部语义——真接 Dart 求值要么带 IO 面要么带编译链，与「纯计算，无 IO、无网络、
/// 无文件」直接冲突。子集形状见 [kComputeLanguageGuide]（它随 T6 的 spec 进上下文）。
///
/// 解析阶段也承担沙箱的第一道闸：源体量、黑名单（先剥注释与字符串内容再扫，
/// 避免把草稿正文里的文件构造调用当成真调用）、括号深度。真正的执行闸在
/// `compute_eval.dart` 的求值循环里。
library;

import 'compute_sandbox.dart';

// ---------------------------------------------------------------------------
// 语言说明
// ---------------------------------------------------------------------------

/// 给模型看的语言形状说明（与解析器实现同源，改语法必须改这里）。
const String kComputeLanguageGuide = '语言形状：数字/字符串/布尔/null/列表/映射字面量；'
    'let x = e 声明，x = e 赋值；'
    '运算符 + - * / % == != < <= > >= && || ! 与三元 a ? b : c；'
    'if (c) { } else { }；for x in 列表|映射|字符串 { }；while c { }；break；continue；'
    'fn name(a, b) { return a + b; } 与匿名 fn(a) { ... }；'
    '下标 list[0]（支持负数）与 map["键"]，成员访问 map.键 / list.length / s.length；'
    '列表与映射是引用值（push 就地改），其余值不可变。';

// ---------------------------------------------------------------------------
// 词法
// ---------------------------------------------------------------------------

enum _Tk { number, string, ident, keyword, symbol, end }

final class _Token {
  const _Token(this.kind, this.text, this.value, this.line, this.column);

  final _Tk kind;

  /// 原文（符号/关键字/标识符）或字符串字面量的**解码值**。
  final String text;

  /// 数字字面量的值；其余为 null。
  final num? value;
  final int line;
  final int column;

  bool get isEnd => kind == _Tk.end;

  bool get isSymbol => kind == _Tk.symbol;

  bool get isKeyword => kind == _Tk.keyword;

  /// 符号或关键字的文本匹配。
  bool matches(String s) =>
      (kind == _Tk.symbol || kind == _Tk.keyword) && text == s;

  String get describe {
    switch (kind) {
      case _Tk.number:
        return '数字 $text';
      case _Tk.string:
        return '字符串';
      case _Tk.ident:
        return '标识符 $text';
      case _Tk.keyword:
        return '关键字 $text';
      case _Tk.symbol:
        return '符号 $text';
      case _Tk.end:
        return '脚本结尾';
    }
  }
}

const Set<String> _kKeywords = <String>{
  'let',
  'if',
  'else',
  'for',
  'in',
  'while',
  'break',
  'continue',
  'return',
  'fn',
  'true',
  'false',
  'null',
};

/// 双字符符号优先于单字符（`<=` 不能拆成 `<` 和 `=`）。
const Set<String> _kTwoCharSymbols = <String>{
  '==',
  '!=',
  '<=',
  '>=',
  '&&',
  '||',
};

const Set<String> _kOneCharSymbols = <String>{
  '+', '-', '*', '/', '%', '(', ')', '{', '}', '[', ']', ',', '.', ';', '=',
  '<', '>', '!', ':', '?',
};

/// 词法分析。语法问题以 [_SyntaxFailure] 抛出（含位置），由 [parseComputeScript] 转码。
List<_Token> _tokenize(String source) {
  final List<_Token> out = <_Token>[];
  int i = 0;
  int line = 1;
  int lineStart = 0;
  final int n = source.length;

  Never bad(String why, int atLine, int atColumn) =>
      throw _SyntaxFailure('$why@L$atLine:C$atColumn');

  while (i < n) {
    final int ch = source.codeUnitAt(i);
    final int column = i - lineStart + 1;

    if (ch == 0x0A) {
      i++;
      line++;
      lineStart = i;
      continue;
    }
    if (ch == 0x20 || ch == 0x09 || ch == 0x0D) {
      i++;
      continue;
    }
    // 行注释
    if (ch == 0x2F && i + 1 < n && source.codeUnitAt(i + 1) == 0x2F) {
      while (i < n && source.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }
    // 块注释（换行要数，否则行号错位）
    if (ch == 0x2F && i + 1 < n && source.codeUnitAt(i + 1) == 0x2A) {
      i += 2;
      while (i < n) {
        if (source.codeUnitAt(i) == 0x0A) {
          line++;
          lineStart = i + 1;
        }
        if (source.codeUnitAt(i) == 0x2A &&
            i + 1 < n &&
            source.codeUnitAt(i + 1) == 0x2F) {
          i += 2;
          break;
        }
        i++;
      }
      continue;
    }
    // 数字
    if (_isDigit(ch)) {
      final int start = i;
      bool isDouble = false;
      while (i < n && _isDigit(source.codeUnitAt(i))) {
        i++;
      }
      if (i + 1 < n &&
          source.codeUnitAt(i) == 0x2E &&
          _isDigit(source.codeUnitAt(i + 1))) {
        isDouble = true;
        i++;
        while (i < n && _isDigit(source.codeUnitAt(i))) {
          i++;
        }
      }
      if (i < n && (source.codeUnitAt(i) == 0x65 || source.codeUnitAt(i) == 0x45)) {
        isDouble = true;
        i++;
        if (i < n &&
            (source.codeUnitAt(i) == 0x2B || source.codeUnitAt(i) == 0x2D)) {
          i++;
        }
        while (i < n && _isDigit(source.codeUnitAt(i))) {
          i++;
        }
      }
      final String text = source.substring(start, i);
      final num value = isDouble ? double.parse(text) : int.parse(text);
      out.add(_Token(_Tk.number, text, value, line, column));
      continue;
    }
    // 字符串
    if (ch == 0x27 || ch == 0x22) {
      final int quote = ch;
      final int startLine = line;
      final int startColumn = column;
      i++;
      final StringBuffer buf = StringBuffer();
      bool closed = false;
      while (i < n) {
        final int c = source.codeUnitAt(i);
        if (c == 0x0A) {
          bad('未闭合字符串', startLine, startColumn);
        }
        if (c == 0x5C && i + 1 < n) {
          final int esc = source.codeUnitAt(i + 1);
          switch (esc) {
            case 0x6E:
              buf.write('\n');
            case 0x74:
              buf.write('\t');
            case 0x72:
              buf.write('\r');
            default:
              buf.writeCharCode(esc);
          }
          i += 2;
          continue;
        }
        if (c == quote) {
          i++;
          closed = true;
          break;
        }
        buf.writeCharCode(c);
        i++;
      }
      if (!closed) bad('未闭合字符串', startLine, startColumn);
      out.add(_Token(_Tk.string, buf.toString(), null, startLine, startColumn));
      continue;
    }
    // 标识符 / 关键字
    if (_isIdentStart(ch)) {
      final int start = i;
      while (i < n && _isIdentPart(source.codeUnitAt(i))) {
        i++;
      }
      final String text = source.substring(start, i);
      out.add(
        _Token(
          _kKeywords.contains(text) ? _Tk.keyword : _Tk.ident,
          text,
          null,
          line,
          column,
        ),
      );
      continue;
    }
    // 符号
    if (i + 1 < n) {
      final String two = source.substring(i, i + 2);
      if (_kTwoCharSymbols.contains(two)) {
        out.add(_Token(_Tk.symbol, two, null, line, column));
        i += 2;
        continue;
      }
    }
    final String one = source[i];
    if (_kOneCharSymbols.contains(one)) {
      out.add(_Token(_Tk.symbol, one, null, line, column));
      i++;
      continue;
    }
    bad('无法识别的字符「$one」', line, column);
  }
  out.add(_Token(_Tk.end, '', null, line, n - lineStart + 1));
  return out;
}

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

bool _isIdentStart(int c) =>
    (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F;

bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c);

/// 语法/沙箱的内部抛出物（解析阶段专用，公开面只见到稳定码）。
final class _SyntaxFailure implements Exception {
  const _SyntaxFailure(this.where);
  final String where;
}

// ---------------------------------------------------------------------------
// AST
// ---------------------------------------------------------------------------

/// 表达式节点。`line` 只为草稿定位，不参与求值语义。
sealed class ComputeExpr {
  const ComputeExpr(this.line);
  final int line;
}

final class NumE extends ComputeExpr {
  const NumE(super.line, this.value);
  final num value;
}

final class StrE extends ComputeExpr {
  const StrE(super.line, this.value);
  final String value;
}

final class BoolE extends ComputeExpr {
  const BoolE(super.line, this.value);
  final bool value;
}

final class NullE extends ComputeExpr {
  const NullE(super.line);
}

final class ListE extends ComputeExpr {
  const ListE(super.line, this.items);
  final List<ComputeExpr> items;
}

final class MapE extends ComputeExpr {
  const MapE(super.line, this.keys, this.values);
  final List<ComputeExpr> keys;
  final List<ComputeExpr> values;
}

final class VarE extends ComputeExpr {
  const VarE(super.line, this.name);
  final String name;
}

final class IndexE extends ComputeExpr {
  const IndexE(super.line, this.target, this.index);
  final ComputeExpr target;
  final ComputeExpr index;
}

final class PropE extends ComputeExpr {
  const PropE(super.line, this.target, this.name);
  final ComputeExpr target;
  final String name;
}

final class CallE extends ComputeExpr {
  const CallE(super.line, this.callee, this.args, this.calleeName);
  final ComputeExpr callee;
  final List<ComputeExpr> args;

  /// 被调名字的静态形式（`sum(...)` 是 `sum`，`f(...)` 是 `f`，其余为 `<表达式>`）。
  final String calleeName;
}

final class BinE extends ComputeExpr {
  const BinE(super.line, this.op, this.left, this.right);
  final String op;
  final ComputeExpr left;
  final ComputeExpr right;
}

final class UnaryE extends ComputeExpr {
  const UnaryE(super.line, this.op, this.operand);
  final String op;
  final ComputeExpr operand;
}

final class CondE extends ComputeExpr {
  const CondE(super.line, this.test, this.thenBranch, this.elseBranch);
  final ComputeExpr test;
  final ComputeExpr thenBranch;
  final ComputeExpr elseBranch;
}

final class FnE extends ComputeExpr {
  const FnE(super.line, this.name, this.params, this.body);
  final String? name;
  final List<String> params;
  final ComputeBlock body;
}

/// 语句节点。
sealed class ComputeStmt {
  const ComputeStmt(this.line);
  final int line;
}

final class ExprS extends ComputeStmt {
  const ExprS(super.line, this.expr);
  final ComputeExpr expr;
}

final class LetS extends ComputeStmt {
  const LetS(super.line, this.name, this.value);
  final String name;
  final ComputeExpr value;
}

final class SetS extends ComputeStmt {
  const SetS(super.line, this.target, this.value);

  /// 赋值目标：[VarE] / [IndexE] / [PropE]。
  final ComputeExpr target;
  final ComputeExpr value;
}

final class IfS extends ComputeStmt {
  const IfS(super.line, this.test, this.thenBranch, this.elseBranch);
  final ComputeExpr test;
  final ComputeStmt thenBranch;
  final ComputeStmt? elseBranch;
}

final class ForInS extends ComputeStmt {
  const ForInS(super.line, this.varName, this.iterable, this.body);
  final String varName;
  final ComputeExpr iterable;
  final ComputeStmt body;
}

final class WhileS extends ComputeStmt {
  const WhileS(super.line, this.test, this.body);
  final ComputeExpr test;
  final ComputeStmt body;
}

final class ComputeBlock extends ComputeStmt {
  const ComputeBlock(super.line, this.statements);
  final List<ComputeStmt> statements;
}

final class BreakS extends ComputeStmt {
  const BreakS(super.line);
}

final class ContinueS extends ComputeStmt {
  const ContinueS(super.line);
}

final class ReturnS extends ComputeStmt {
  const ReturnS(super.line, this.value);
  final ComputeExpr? value;
}

final class FnS extends ComputeStmt {
  const FnS(super.line, this.declaration);
  final FnE declaration;
}

/// 一个脚本。
final class ComputeScript {
  const ComputeScript(this.block, this.identifiers, this.maxParenDepth);

  final ComputeBlock block;

  /// 词法得到的全部标识符名（黑名单第二道闸的输入）。
  final List<String> identifiers;

  /// 括号嵌套深度（解析期守卫，防深度炸弹）。
  final int maxParenDepth;
}

// ---------------------------------------------------------------------------
// 解析
// ---------------------------------------------------------------------------

/// 顶层入口：源文本 → [ComputeScript]。
///
/// 三道闸都在里面上：源体量、剥壳后的源文本黑名单、词法。
/// 标识符黑名单在词法之后判（`File` 不带括号也要拦——它是名字，不是调用形状）。
ComputeScript parseComputeScript(String source) {
  if (source.trim().isEmpty) {
    throw const ComputeAbort(ComputeErrorCodes.emptyScript);
  }
  if (source.length > kComputeMaxSourceChars) {
    throw const ComputeAbort(ComputeErrorCodes.scriptTooLarge);
  }
  final String? denial = findComputeSourceDenial(stripComputeNonCode(source));
  if (denial != null) throw ComputeAbort(denial);

  final List<_Token> tokens;
  try {
    tokens = _tokenize(source);
  } on _SyntaxFailure catch (failure) {
    throw ComputeAbort('${ComputeErrorCodes.syntaxError}:${failure.where}');
  }
  final String? identDenial = findComputeIdentifierDenial(
    tokens
        .where((_Token t) => t.kind == _Tk.ident || t.kind == _Tk.keyword)
        .map((_Token t) => t.text),
  );
  if (identDenial != null) throw ComputeAbort(identDenial);

  final _Parser parser = _Parser(tokens);
  try {
    return parser.parseProgram();
  } on _SyntaxFailure catch (failure) {
    throw ComputeAbort('${ComputeErrorCodes.syntaxError}:${failure.where}');
  }
}

final class _Parser {
  _Parser(this.tokens);

  final List<_Token> tokens;
  int _pos = 0;
  int _depth = 0;
  int _maxDepth = 0;

  _Token get _peek => tokens[_pos];

  _Token _next() => tokens[_pos++];

  bool _at(String s) => _peek.matches(s);

  void _expect(String s) {
    if (!_at(s)) _fail('期望 $s，实到 ${_peek.describe}');
    _next();
  }

  Never _fail(String why) => throw _SyntaxFailure('$why@L${_peek.line}');

  /// 进入一层括号：深度直接计入 `maxParenDepth`，超 [kComputeMaxParenDepth] 拒。
  void _enter() {
    _depth++;
    if (_depth > _maxDepth) _maxDepth = _depth;
    if (_depth > kComputeMaxParenDepth) _fail('嵌套过深（>$kComputeMaxParenDepth）');
  }

  void _leave() => _depth--;

  ComputeScript parseProgram() {
    final List<ComputeStmt> statements = <ComputeStmt>[];
    while (!_peek.isEnd) {
      if (_skipStraySemicolons()) continue;
      statements.add(_statement());
    }
    return ComputeScript(
      ComputeBlock(1, statements),
      _identifiers(),
      _maxDepth,
    );
  }

  /// 消费语句之间的裸分号。
  ///
  /// `if (...) { }` / `for x in xs { }` 这类**块结尾语句**后面跟一个分号是无辜的
  /// 写法（模型普遍写 `}; x`），不吞掉它会把整脚本判成语法错误。
  /// 有内容时返回 false，调用方继续解析语句。
  bool _skipStraySemicolons() {
    if (!_at(';')) return false;
    while (_at(';')) {
      _next();
    }
    return true;
  }

  /// 语句位置的 `{` 是块还是映射字面量。
  ///
  /// 歧义只能靠前瞻解：脚本最后一个语句写成 `{"day": "2026-11-04"}` 是常见形态
  /// （直接返回一个映射），若按块解析就会在键后的冒号处报「无法开始的符号 :」。
  /// 判据：深度 0 上先见到 `:` 且先前没见过 `?`（三元）→ 映射；
  /// 先见到 `;`、或块里根本没有顶层冒号 → 块。
  bool _blockIsMapLiteral() {
    int i = _pos + 1;
    int depth = 0;
    bool sawTernary = false;
    while (i < tokens.length) {
      final _Token t = tokens[i];
      if (t.isEnd) return false;
      if (t.isSymbol) {
        switch (t.text) {
          case '(':
          case '[':
            depth++;
          case ')':
          case ']':
            depth--;
          case '{':
            depth++;
          case '}':
            if (depth == 0) return false;
            depth--;
          case ';':
            if (depth == 0) return false;
          case '?':
            if (depth == 0) sawTernary = true;
          case ':':
            if (depth == 0 && !sawTernary) return true;
          default:
            break;
        }
      }
      i++;
    }
    return false;
  }

  List<String> _identifiers() => <String>[
        for (final _Token t in tokens)
          if (t.kind == _Tk.ident || t.kind == _Tk.keyword) t.text,
      ];

  // ---- 语句 ----

  ComputeStmt _statement() {
    final _Token t = _peek;
    if (t.matches('let')) return _letStatement();
    if (t.matches('if')) return _ifStatement();
    if (t.matches('for')) return _forStatement();
    if (t.matches('while')) return _whileStatement();
    if (t.matches('break')) {
      _next();
      _optionalSemicolon();
      return BreakS(t.line);
    }
    if (t.matches('continue')) {
      _next();
      _optionalSemicolon();
      return ContinueS(t.line);
    }
    if (t.matches('return')) {
      _next();
      final ComputeExpr? value = (_at(';') || _at('}') || _peek.isEnd)
          ? null
          : _expression();
      _optionalSemicolon();
      return ReturnS(t.line, value);
    }
    if (t.matches('fn')) {
      final FnE fn = _fnExpression(declaredName: true);
      if (fn.name == null) _fail('函数声明需要名字（匿名 fn 请写成 let f = fn(...)）');
      _optionalSemicolon();
      return FnS(t.line, fn);
    }
    if (_at('{') && !_blockIsMapLiteral()) {
      _next();
      _enter();
      final List<ComputeStmt> inner = <ComputeStmt>[];
      while (!_at('}') && !_peek.isEnd) {
        if (_skipStraySemicolons()) continue;
        inner.add(_statement());
      }
      _expect('}');
      _leave();
      return ComputeBlock(t.line, inner);
    }
    // 表达式语句或赋值
    final ComputeExpr expr = _expression();
    if (_at('=')) {
      _next();
      final ComputeExpr value = _expression();
      _optionalSemicolon();
      if (expr is! VarE && expr is! IndexE && expr is! PropE) {
        _fail('赋值目标必须是变量、下标或成员（实到 ${expr.runtimeType}）');
      }
      return SetS(expr.line, expr, value);
    }
    _optionalSemicolon();
    return ExprS(expr.line, expr);
  }

  void _optionalSemicolon() {
    if (_at(';')) _next();
  }

  ComputeStmt _letStatement() {
    final _Token t = _next(); // let
    final _Token name = _next();
    if (name.kind != _Tk.ident) _fail('let 后面要跟变量名，实到 ${name.describe}');
    _expect('=');
    final ComputeExpr value = _expression();
    _optionalSemicolon();
    return LetS(t.line, name.text, value);
  }

  ComputeStmt _ifStatement() {
    final _Token t = _next(); // if
    final ComputeExpr test = _parenthesizedExpression();
    final ComputeStmt thenBranch = _statement();
    ComputeStmt? elseBranch;
    if (_at('else')) {
      _next();
      elseBranch = _statement();
    }
    return IfS(t.line, test, thenBranch, elseBranch);
  }

  ComputeStmt _forStatement() {
    final _Token t = _next(); // for
    bool paren = false;
    if (_at('(')) {
      _next();
      _enter();
      paren = true;
    }
    final _Token name = _next();
    if (name.kind != _Tk.ident) _fail('for 后面要跟循环变量名，实到 ${name.describe}');
    if (!_at('in')) _fail('for 需要 in（形如 for x in items），实到 ${_peek.describe}');
    _next();
    final ComputeExpr iterable = paren
        ? _expressionUntilCloseParen()
        : _expression();
    if (paren) {
      _expect(')');
      _leave();
    }
    final ComputeStmt body = _statement();
    return ForInS(t.line, name.text, iterable, body);
  }

  ComputeExpr _expressionUntilCloseParen() {
    final ComputeExpr expr = _expression();
    return expr;
  }

  ComputeStmt _whileStatement() {
    final _Token t = _next(); // while
    final ComputeExpr test = _parenthesizedExpression();
    final ComputeStmt body = _statement();
    return WhileS(t.line, test, body);
  }

  ComputeExpr _parenthesizedExpression() {
    if (_at('(')) {
      _next();
      _enter();
      final ComputeExpr expr = _expression();
      _expect(')');
      _leave();
      return expr;
    }
    return _expression();
  }

  FnE _fnExpression({bool declaredName = false}) {
    final _Token t = _next(); // fn
    String? name;
    if (declaredName && _peek.kind == _Tk.ident) {
      name = _next().text;
    }
    _expect('(');
    _enter();
    final List<String> params = <String>[];
    while (!_at(')')) {
      final _Token p = _next();
      if (p.kind != _Tk.ident) _fail('形参必须是名字，实到 ${p.describe}');
      params.add(p.text);
      if (_at(',')) _next();
    }
    _expect(')');
    _leave();
    if (!_at('{')) _fail('函数体必须是 { } 块');
    final ComputeStmt body = _statement();
    return FnE(
      t.line,
      name,
      params,
      body is ComputeBlock ? body : ComputeBlock(body.line, <ComputeStmt>[body]),
    );
  }

  // ---- 表达式（优先级由低到高，同级左结合）----

  ComputeExpr _expression() => _ternary();

  ComputeExpr _ternary() {
    final ComputeExpr test = _or();
    if (_at('?')) {
      _next();
      final ComputeExpr thenBranch = _ternary();
      _expect(':');
      final ComputeExpr elseBranch = _ternary();
      return CondE(test.line, test, thenBranch, elseBranch);
    }
    return test;
  }

  ComputeExpr _binaryLevel(List<String> ops, ComputeExpr Function() higher) {
    ComputeExpr left = higher();
    while (true) {
      final String? op = _matchAny(ops);
      if (op == null) return left;
      final ComputeExpr right = higher();
      left = BinE(left.line, op, left, right);
    }
  }

  /// 当前符号在 [ops] 里就消费并返回，否则返回 null。
  String? _matchAny(List<String> ops) {
    if (!_peek.isSymbol) return null;
    return ops.contains(_peek.text) ? _next().text : null;
  }

  ComputeExpr _or() => _binaryLevel(<String>['||'], _and);

  ComputeExpr _and() => _binaryLevel(<String>['&&'], _equality);

  ComputeExpr _equality() => _binaryLevel(<String>['==', '!='], _compare);

  ComputeExpr _compare() =>
      _binaryLevel(<String>['<', '<=', '>', '>='], _additive);

  ComputeExpr _additive() => _binaryLevel(<String>['+', '-'], _multiplicative);

  ComputeExpr _multiplicative() => _binaryLevel(<String>['*', '/', '%'], _unary);

  ComputeExpr _unary() {
    if (_at('!') || _at('-')) {
      final _Token t = _next();
      return UnaryE(t.line, t.text, _unary());
    }
    if (_at('+')) {
      // 正号无副作用，直接跳过（模型偶尔写 `+3`）。
      _next();
      return _unary();
    }
    return _postfix();
  }

  ComputeExpr _postfix() {
    ComputeExpr expr = _primary();
    while (true) {
      if (_at('(')) {
        final _Token t = _next();
        _enter();
        final List<ComputeExpr> args = <ComputeExpr>[];
        while (!_at(')')) {
          args.add(_expression());
          if (_at(',')) _next();
        }
        _expect(')');
        _leave();
        expr = CallE(t.line, expr, args, _staticName(expr));
      } else if (_at('[')) {
        final _Token t = _next();
        _enter();
        final ComputeExpr index = _expression();
        _expect(']');
        _leave();
        expr = IndexE(t.line, expr, index);
      } else if (_at('.')) {
        final _Token t = _next();
        final _Token name = _next();
        if (name.kind != _Tk.ident) _fail('成员访问需要名字，实到 ${name.describe}');
        expr = PropE(t.line, expr, name.text);
      } else {
        return expr;
      }
    }
  }

  String _staticName(ComputeExpr expr) {
    if (expr is VarE) return expr.name;
    if (expr is PropE) return expr.name;
    return '<表达式>';
  }

  ComputeExpr _primary() {
    final _Token t = _peek;
    switch (t.kind) {
      case _Tk.number:
        _next();
        return NumE(t.line, t.value!);
      case _Tk.string:
        _next();
        return StrE(t.line, t.text);
      case _Tk.keyword:
        switch (t.text) {
          case 'true':
            _next();
            return BoolE(t.line, true);
          case 'false':
            _next();
            return BoolE(t.line, false);
          case 'null':
            _next();
            return NullE(t.line);
          case 'fn':
            return _fnExpression();
          default:
            _fail('这里不能出现关键字 ${t.text}');
        }
      case _Tk.ident:
        _next();
        return VarE(t.line, t.text);
      case _Tk.symbol:
        if (t.text == '(') {
          _next();
          _enter();
          final ComputeExpr expr = _expression();
          _expect(')');
          _leave();
          return expr;
        }
        if (t.text == '[') {
          _next();
          _enter();
          final List<ComputeExpr> items = <ComputeExpr>[];
          while (!_at(']')) {
            items.add(_expression());
            if (_at(',')) _next();
          }
          _expect(']');
          _leave();
          return ListE(t.line, items);
        }
        if (t.text == '{') {
          _next();
          _enter();
          final List<ComputeExpr> keys = <ComputeExpr>[];
          final List<ComputeExpr> values = <ComputeExpr>[];
          while (!_at('}')) {
            keys.add(_expression());
            _expect(':');
            values.add(_expression());
            if (_at(',')) _next();
          }
          _expect('}');
          _leave();
          return MapE(t.line, keys, values);
        }
        _fail('无法开始的符号 ${t.text}');
      case _Tk.end:
        _fail('脚本在表达式中间结束');
    }
  }
}

/// 解析期的嵌套深度上限。
const int kComputeMaxParenDepth = 60;
