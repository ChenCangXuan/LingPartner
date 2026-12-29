/// compute 的求值器与沙箱执行闸（契约 `02` §2.2.2B T6「沙箱」行）。
///
/// 四条执行纪律都落在这个文件里，缺一不可：
/// 1. **时间与步数双阈值**：每步计数，每 [ComputeSandboxLimits.timeCheckStride] 步
///    读一次 `Stopwatch`；任一越界抛 [ComputeAbort]。同步计算只能这样杀——
///    外层 `Future.timeout` 只会让调用方先返回，计算本身继续跑，不会真的停。
/// 2. **草稿与执行同源**：变量赋值、循环迭代、语句级调用在执行到的那一刻写草稿，
///    不做事后重建（RW-27 判据「返回体含完整草稿」要的是真实轨迹）。
/// 3. **递归深度硬上限**：用户 `fn` 递归不设限会栈溢出，而 `StackOverflowError`
///    会逃到注册表变成 `tool_error:`——那是未知故障的兜底，不该是沙箱的正常出口。
/// 4. **控制流信号不外泄**：`break` / `continue` / `return` 是私有异常类型，
///    只在本文件的循环与函数边界消费；越界使用转稳定码，不冒到外层。
library;

import 'compute_interpreter.dart';
import 'compute_sandbox.dart';
import 'compute_values.dart';

/// 循环草稿的逐条记录条数上限（超出的迭代只给一行汇总）。
///
/// 定这个数是因为 RW-27 的判据是「草稿含中间步骤、循环迭代记录」，
/// 不是「把每次迭代抄一遍」——两万次迭代的原文既挤爆草稿上限，
/// 也淹没真正有用的赋值轨迹。
const int kComputeLoopDraftHead = 12;

/// 用户 `fn` 产生的闭包值。
final class ComputeClosure implements ComputeCallableValue {
  const ComputeClosure(this.name, this.params, this.body, this.captured);

  final String name;
  final List<String> params;
  final ComputeBlock body;
  final ComputeScope captured;

  @override
  String get callableName => name;
}

/// 词法作用域链。
final class ComputeScope {
  ComputeScope([this.parent]);

  final ComputeScope? parent;
  final Map<String, Object?> values = <String, Object?>{};

  bool hasLocal(String name) => values.containsKey(name);

  ComputeScope? _ownerOf(String name) {
    ComputeScope? node = this;
    while (node != null) {
      if (node.values.containsKey(name)) return node;
      node = node.parent;
    }
    return null;
  }

  bool has(String name) => _ownerOf(name) != null;

  Object? lookup(String name) => _ownerOf(name)?.values[name];

  void declare(String name, Object? value) => values[name] = value;

  /// 赋值只允许命中已有声明；返回 false 表示变量未声明（调用方报稳定码）。
  bool assign(String name, Object? value) {
    final ComputeScope? owner = _ownerOf(name);
    if (owner == null) return false;
    owner.values[name] = value;
    return true;
  }
}

/// 控制流信号（私有；只在本文件的循环 / 函数边界消费）。
final class _BreakSignal implements Exception {
  const _BreakSignal();
}

final class _ContinueSignal implements Exception {
  const _ContinueSignal();
}

final class _ReturnSignal implements Exception {
  const _ReturnSignal(this.value);
  final Object? value;
}

/// 一次求值的结果。
final class ComputeRunResult {
  const ComputeRunResult({
    required this.value,
    required this.steps,
    required this.draft,
    required this.draftTruncated,
    required this.elapsed,
    this.abortCode,
  });

  /// 脚本值：顶层最后一条表达式语句，或顶层 `return`。
  final Object? value;

  /// 实际消耗的求值步数（进 payload，让模型知道这趟算了多少）。
  final int steps;

  /// 执行轨迹草稿。
  final List<String> draft;

  /// 草稿是否因上限被截断（结果不受它影响，但模型该知道自己看到的是片段）。
  final bool draftTruncated;

  final Duration elapsed;

  /// 中止码：沙箱越界、脚本出错、控制流越界时非 null（成功为 null）。
  ///
  /// **为什么不抛出**：中止那一刻已写出的草稿对模型极有价值——它要看到
  /// 「死在第几行、当时变量是什么」才能改脚本。抛出去就只剩一个错误码，草稿全丢。
  final String? abortCode;

  bool get ok => abortCode == null;
}

/// 求值器。
final class ComputeEvaluator implements ComputeSink {
  ComputeEvaluator({
    this.limits = ComputeSandboxLimits.defaults,
    Map<String, ComputeBuiltin> builtins = const <String, ComputeBuiltin>{},
    Map<String, Object?> vars = const <String, Object?>{},
  }) : _builtins = builtins {
    for (final MapEntry<String, Object?> entry in vars.entries) {
      globals.declare(entry.key, entry.value);
    }
  }

  @override
  final ComputeSandboxLimits limits;

  final Map<String, ComputeBuiltin> _builtins;
  final ComputeScope globals = ComputeScope();
  final List<String> _draft = <String>[];
  final Stopwatch _watch = Stopwatch();

  int _steps = 0;
  int _sinceTimeCheck = 0;
  int _depth = 0;
  bool _draftFull = false;
  Object? _lastValue;

  /// 入口：解析 + 求值。
  ///
  /// 沙箱越界与脚本错误**不抛出**——它们进 [ComputeRunResult.abortCode]，
  /// 已写出的草稿原样保留。只有解释器自身的 bug（不该发生的类型错误）才抛出去。
  ComputeRunResult run(String source) {
    _watch.start();
    Object? result;
    String? abort;
    try {
      final ComputeScript script = parseComputeScript(source);
      try {
        _execBlock(script.block, globals);
        result = _lastValue;
      } on _ReturnSignal catch (signal) {
        result = signal.value;
      }
    } on _BreakSignal {
      abort = 'compute_usage:break_outside_loop';
    } on _ContinueSignal {
      abort = 'compute_usage:continue_outside_loop';
    } on ComputeAbort catch (failure) {
      abort = failure.code;
    }
    _watch.stop();
    return ComputeRunResult(
      value: result,
      steps: _steps,
      draft: List<String>.unmodifiable(_draft),
      draftTruncated: _draftFull,
      elapsed: _watch.elapsed,
      abortCode: abort,
    );
  }

  // ---- ComputeSink：预置函数库能碰到的全部能力 ----

  @override
  void note(String text) {
    if (_draftFull) return;
    if (_draft.length >= limits.maxDraftEntries) {
      _draftFull = true;
      _draft.add('…（草稿达上限 ${limits.maxDraftEntries} 条，后续未记）');
      return;
    }
    _draft.add(text.length > 400 ? '${text.substring(0, 400)}…' : text);
  }

  @override
  void guardCollection(int length) {
    if (length > limits.maxCollectionLength) {
      throw const ComputeAbort(ComputeErrorCodes.limitCollection);
    }
  }

  @override
  void guardString(int length) {
    if (length > limits.maxStringLength) {
      throw const ComputeAbort(ComputeErrorCodes.limitString);
    }
  }

  @override
  void burn(int steps) {
    for (int i = 0; i < steps; i++) {
      _tick();
    }
  }

  @override
  Object? apply(Object? callable, List<Object?> args) {
    if (callable is ComputeBuiltin) return callable.fn(this, args);
    if (callable is ComputeClosure) {
      return _invokeClosure(callable, args, callable.name, 0);
    }
    throw const ComputeAbort('${ComputeErrorCodes.typeError}:高阶函数的参数不是函数');
  }

  // ---- 闸 ----

  void _tick() {
    _steps++;
    if (_steps > limits.maxSteps) {
      throw const ComputeAbort(ComputeErrorCodes.limitSteps);
    }
    _sinceTimeCheck++;
    if (_sinceTimeCheck >= limits.timeCheckStride) {
      _sinceTimeCheck = 0;
      if (_watch.elapsed > limits.wallClock) {
        throw const ComputeAbort(ComputeErrorCodes.limitTimeout);
      }
    }
  }

  void _noteStatement(String text, int line) => note('L$line $text');

  // ---- 语句 ----

  void _execBlock(ComputeBlock block, ComputeScope outer) {
    final ComputeScope scope = ComputeScope(outer);
    for (final ComputeStmt stmt in block.statements) {
      _exec(stmt, scope);
    }
  }

  void _exec(ComputeStmt stmt, ComputeScope scope) {
    _tick();
    switch (stmt) {
      case ExprS(:final ComputeExpr expr):
        if (expr is CallE) {
          _lastValue = _evalCall(expr, scope, record: true);
        } else {
          _lastValue = _eval(expr, scope);
        }
      case LetS(:final String name, :final ComputeExpr value, :final int line):
        if (scope.hasLocal(name)) {
          throw ComputeAbort(
            '${ComputeErrorCodes.duplicateDeclaration}:$name(L$line)',
          );
        }
        final Object? v = _eval(value, scope);
        scope.declare(name, v);
        _noteStatement('let $name = ${_brief(v)}', line);
      case FnS(:final FnE declaration, :final int line):
        final ComputeClosure closure = _closureOf(declaration, scope);
        scope.declare(declaration.name!, closure);
        _noteStatement(
          'fn ${declaration.name}(${declaration.params.join(', ')})',
          line,
        );
      case SetS(:final ComputeExpr target, :final ComputeExpr value,
          :final int line):
        final Object? v = _eval(value, scope);
        _assign(target, v, scope);
        _noteStatement('${_targetText(target)} = ${_brief(v)}', line);
        _lastValue = v;
      case IfS(:final ComputeExpr test, :final ComputeStmt thenBranch,
          :final ComputeStmt? elseBranch):
        if (computeTruthy(_eval(test, scope))) {
          _execScoped(thenBranch, scope);
        } else if (elseBranch != null) {
          _execScoped(elseBranch, scope);
        }
      case final ForInS loop:
        _execFor(loop, scope);
      case final WhileS loop:
        _execWhile(loop, scope);
      case final ComputeBlock block:
        _execBlock(block, scope);
      case BreakS():
        throw const _BreakSignal();
      case ContinueS():
        throw const _ContinueSignal();
      case ReturnS(:final ComputeExpr? value):
        throw _ReturnSignal(value == null ? null : _eval(value, scope));
    }
  }

  /// `if` / `for` 的直接子语句若不是块，也要有自己的作用域（否则 `let` 落进外层）。
  void _execScoped(ComputeStmt stmt, ComputeScope scope) {
    if (stmt is ComputeBlock) {
      _execBlock(stmt, scope);
    } else {
      _exec(stmt, ComputeScope(scope));
    }
  }

  ComputeClosure _closureOf(FnE declaration, ComputeScope scope) =>
      ComputeClosure(
        declaration.name ?? '<匿名 fn>',
        declaration.params,
        declaration.body,
        scope,
      );

  void _execFor(ForInS stmt, ComputeScope scope) {
    final Object? iterable = _eval(stmt.iterable, scope);
    final List<Object?> items = _iterate(iterable, stmt.line);
    guardCollection(items.length);
    int iterations = 0;
    bool brokeOut = false;
    for (final Object? item in items) {
      _tick();
      iterations++;
      if (iterations > limits.maxLoopIterations) {
        throw const ComputeAbort(ComputeErrorCodes.limitIterations);
      }
      if (iterations <= kComputeLoopDraftHead) {
        _noteStatement(
          'for #$iterations ${stmt.varName} = ${_brief(item)}',
          stmt.line,
        );
      }
      final ComputeScope inner = ComputeScope(scope)
        ..declare(stmt.varName, item);
      try {
        _execScoped(stmt.body, inner);
      } on _BreakSignal {
        brokeOut = true;
        break;
      } on _ContinueSignal {
        continue;
      }
    }
    if (iterations > kComputeLoopDraftHead) {
      _noteStatement(
        'for 共迭代 $iterations 次'
        '${brokeOut ? '（break 提前结束）' : ''}，前 $kComputeLoopDraftHead 次已逐条记录',
        stmt.line,
      );
    }
  }

  void _execWhile(WhileS stmt, ComputeScope scope) {
    int iterations = 0;
    while (true) {
      _tick();
      if (!computeTruthy(_eval(stmt.test, scope))) break;
      iterations++;
      if (iterations > limits.maxLoopIterations) {
        throw const ComputeAbort(ComputeErrorCodes.limitIterations);
      }
      if (iterations <= kComputeLoopDraftHead) {
        _noteStatement('while #$iterations ${_loopState(scope)}', stmt.line);
      } else if (iterations == kComputeLoopDraftHead + 1) {
        _noteStatement(
          'while 已过 $kComputeLoopDraftHead 次迭代，后续不再逐条记录',
          stmt.line,
        );
      }
      final ComputeScope inner = ComputeScope(scope);
      try {
        _execScoped(stmt.body, inner);
      } on _BreakSignal {
        break;
      } on _ContinueSignal {
        continue;
      }
    }
    _noteStatement('while 共迭代 $iterations 次', stmt.line);
  }

  /// while 的迭代摘要：取本层作用域最后一个变量（计数型死循环里它就是那个计数器）。
  String _loopState(ComputeScope scope) {
    if (scope.values.isEmpty) return '';
    final MapEntry<String, Object?> last = scope.values.entries.last;
    return '${last.key} = ${_brief(last.value)}';
  }

  /// 迭代展开：列表逐项、映射按插入序的键、字符串逐字符。
  List<Object?> _iterate(Object? value, int line) {
    if (value is List<Object?>) return value;
    if (value is Map<Object?, Object?>) {
      guardCollection(value.length);
      return value.keys.toList(growable: false);
    }
    if (value is String) {
      guardCollection(value.length);
      return <Object?>[for (final int r in value.runes) String.fromCharCode(r)];
    }
    if (value == null) return const <Object?>[];
    throw ComputeAbort(
      '${ComputeErrorCodes.typeError}:L$line 不可迭代 ${value.runtimeType}',
    );
  }

  // ---- 赋值 ----

  void _assign(ComputeExpr node, Object? value, ComputeScope scope) {
    switch (node) {
      case VarE(:final String name, :final int line):
        if (!scope.has(name)) {
          throw ComputeAbort(
            '${ComputeErrorCodes.unknownVariable}:$name'
            '(L$line 未声明，先写 let $name = …)',
          );
        }
        scope.assign(name, value);
      case IndexE(:final ComputeExpr target, :final ComputeExpr index,
          :final int line):
        _writeIndex(
          _eval(target, scope),
          _eval(index, scope),
          value,
          line,
        );
      case PropE(:final ComputeExpr target, :final String name, :final int line):
        final Object? container = _eval(target, scope);
        if (container is Map<Object?, Object?>) {
          if (!container.containsKey(name)) guardCollection(container.length + 1);
          container[name] = value;
          return;
        }
        throw ComputeAbort(
          '${ComputeErrorCodes.readOnlyValue}:L$line 只有映射支持 .键 赋值',
        );
      default:
        throw ComputeAbort(
          '${ComputeErrorCodes.readOnlyValue}:L${node.line} 该表达式不能作赋值目标',
        );
    }
  }

  void _writeIndex(Object? container, Object? index, Object? value, int line) {
    if (container is List<Object?>) {
      final int length = container.length;
      if (index is! num) {
        throw ComputeAbort('${ComputeErrorCodes.typeError}:L$line 列表下标必须是数字');
      }
      final int raw = index.toInt();
      final int at = raw < 0 ? raw + length : raw;
      if (at == length) {
        guardCollection(length + 1);
        container.add(value);
        return;
      }
      if (at < 0 || at >= length) {
        throw ComputeAbort(
          '${ComputeErrorCodes.badArgument}:L$line 下标 $raw 越界（长度 $length）',
        );
      }
      container[at] = value;
      return;
    }
    if (container is Map<Object?, Object?>) {
      if (!container.containsKey(index)) guardCollection(container.length + 1);
      container[index] = value;
      return;
    }
    if (container == null) {
      throw ComputeAbort('${ComputeErrorCodes.readOnlyValue}:L$line 不能给 null 写下标');
    }
    throw ComputeAbort(
      '${ComputeErrorCodes.readOnlyValue}:L$line ${container.runtimeType} 不支持下标赋值',
    );
  }

  String _targetText(ComputeExpr node) {
    if (node is VarE) return node.name;
    if (node is IndexE) {
      return '${_targetText(node.target)}[${_constText(node.index)}]';
    }
    if (node is PropE) return '${_targetText(node.target)}.${node.name}';
    return '<表达式>';
  }

  /// 赋值摘要里的下标只做字面量还原，不求值（求值会重复计步并可能改状态）。
  String _constText(ComputeExpr expr) {
    if (expr is NumE) return computeText(expr.value);
    if (expr is StrE) return expr.value;
    if (expr is VarE) return expr.name;
    return '…';
  }

  // ---- 表达式 ----

  Object? _eval(ComputeExpr expr, ComputeScope scope) {
    _tick();
    switch (expr) {
      case NumE(:final num value):
        return value;
      case StrE(:final String value):
        guardString(value.length);
        return value;
      case BoolE(:final bool value):
        return value;
      case NullE():
        return null;
      case VarE(:final String name, :final int line):
        if (!scope.has(name)) {
          throw ComputeAbort('${ComputeErrorCodes.unknownVariable}:$name(L$line)');
        }
        return scope.lookup(name);
      case ListE(:final List<ComputeExpr> items):
        guardCollection(items.length);
        return <Object?>[for (final ComputeExpr e in items) _eval(e, scope)];
      case MapE(:final List<ComputeExpr> keys, :final List<ComputeExpr> values):
        guardCollection(keys.length);
        final Map<Object?, Object?> out = <Object?, Object?>{};
        for (int i = 0; i < keys.length; i++) {
          out[_eval(keys[i], scope)] = _eval(values[i], scope);
        }
        return out;
      case CondE(:final ComputeExpr test):
        return computeTruthy(_eval(test, scope))
            ? _eval(expr.thenBranch, scope)
            : _eval(expr.elseBranch, scope);
      case UnaryE(:final String op, :final ComputeExpr operand):
        final Object? v = _eval(operand, scope);
        if (op == '!') return !computeTruthy(v);
        return -computeAsNum(v, '一元 $op');
      case final BinE binary:
        return _evalBinary(binary, scope);
      case IndexE(:final ComputeExpr target, :final ComputeExpr index,
          :final int line):
        return _readIndex(_eval(target, scope), _eval(index, scope), line);
      case PropE(:final ComputeExpr target, :final String name, :final int line):
        return _readProp(_eval(target, scope), name, line);
      case final CallE call:
        return _evalCall(call, scope, record: false);
      case final FnE fn:
        return _closureOf(fn, scope);
    }
  }

  Object? _evalBinary(BinE expr, ComputeScope scope) {
    // 短路先于右侧求值：`xs != null && xs.length > 0` 必须不炸。
    if (expr.op == '&&') {
      if (!computeTruthy(_eval(expr.left, scope))) return false;
      return computeTruthy(_eval(expr.right, scope));
    }
    if (expr.op == '||') {
      final Object? left = _eval(expr.left, scope);
      return computeTruthy(left) ? left : _eval(expr.right, scope);
    }
    final Object? a = _eval(expr.left, scope);
    final Object? b = _eval(expr.right, scope);
    return _applyBinary(expr.op, a, b, expr.line);
  }

  Object? _applyBinary(String op, Object? a, Object? b, int line) {
    switch (op) {
      case '==':
        return computeEquals(a, b);
      case '!=':
        return !computeEquals(a, b);
      case '+':
        return _add(a, b, line);
      case '-':
        return computeAsNum(a, '减法左') - computeAsNum(b, '减法右');
      case '*':
        return computeAsNum(a, '乘法左') * computeAsNum(b, '乘法右');
      case '/':
        final num divisor = computeAsNum(b, '除数');
        if (divisor == 0) {
          throw ComputeAbort('${ComputeErrorCodes.badArgument}:L$line 除数为 0');
        }
        return computeDivNums(computeAsNum(a, '被除数'), divisor);
      case '%':
        final num divisor = computeAsNum(b, '模数');
        if (divisor == 0) {
          throw ComputeAbort('${ComputeErrorCodes.badArgument}:L$line 模数为 0');
        }
        return computeAsNum(a, '被模数') % divisor;
      case '<':
        return _compare(op, a, b, line) < 0;
      case '<=':
        return _compare(op, a, b, line) <= 0;
      case '>':
        return _compare(op, a, b, line) > 0;
      case '>=':
        return _compare(op, a, b, line) >= 0;
      default:
        throw ComputeAbort('${ComputeErrorCodes.typeError}:L$line 未知运算符 $op');
    }
  }

  Object? _add(Object? a, Object? b, int line) {
    if (a is String || b is String) {
      final String out = computeText(a) + computeText(b);
      guardString(out.length);
      return out;
    }
    if (a is List<Object?> && b is List<Object?>) {
      guardCollection(a.length + b.length);
      return <Object?>[...a, ...b];
    }
    if (a is num && b is num) return a + b;
    throw ComputeAbort(
      '${ComputeErrorCodes.typeError}:L$line + 不支持 '
      '${a.runtimeType} 与 ${b.runtimeType}',
    );
  }

  int _compare(String op, Object? a, Object? b, int line) {
    if (a is num && b is num) return a.compareTo(b);
    if (a is String && b is String) return a.compareTo(b);
    final String why = (a == null || b == null)
        ? '$op 的一侧是 null'
        : '$op 不支持 ${a.runtimeType} 与 ${b.runtimeType}';
    throw ComputeAbort('${ComputeErrorCodes.typeError}:L$line $why');
  }

  Object? _readIndex(Object? container, Object? index, int line) {
    if (container == null) return null;
    if (container is List<Object?>) {
      final int? at = computeNormalizeIndex(index, container.length, 'L$line 下标');
      return at == null ? null : container[at];
    }
    if (container is Map<Object?, Object?>) return container[index];
    if (container is String) {
      final int? at = computeNormalizeIndex(index, container.length, 'L$line 下标');
      if (at == null) return null;
      return String.fromCharCode(container.runes.elementAt(at));
    }
    throw ComputeAbort(
      '${ComputeErrorCodes.typeError}:L$line ${container.runtimeType} 不支持下标',
    );
  }

  Object? _readProp(Object? target, String name, int line) {
    if (target is Map<Object?, Object?>) return target[name];
    if (target is List<Object?>) {
      switch (name) {
        case 'length':
          return target.length;
        case 'first':
          return target.isEmpty ? null : target.first;
        case 'last':
          return target.isEmpty ? null : target.last;
      }
    }
    if (target is String && name == 'length') return target.length;
    if (target == null) {
      throw ComputeAbort('${ComputeErrorCodes.typeError}:L$line 读 null.$name');
    }
    throw ComputeAbort(
      '${ComputeErrorCodes.typeError}:L$line ${target.runtimeType} 没有成员 $name',
    );
  }

  Object? _evalCall(CallE expr, ComputeScope scope, {required bool record}) {
    final ComputeExpr callee = expr.callee;
    // 按名字调用：先查作用域里的用户定义（模型可覆盖同名库函数），再查预置库。
    if (callee is VarE && !scope.has(callee.name)) {
      final ComputeBuiltin? builtin = _builtins[callee.name];
      if (builtin == null) {
        throw ComputeAbort(
          '${ComputeErrorCodes.unknownFunction}:${callee.name}(L${expr.line})',
        );
      }
      final String? arity = checkComputeArity(builtin, expr.args.length);
      if (arity != null) throw ComputeAbort(arity);
      final List<Object?> args = _evalArgs(expr.args, scope);
      final Object? result = builtin.fn(this, args);
      if (record) {
        note(
          'L${expr.line} ${callee.name}(${args.map(_brief).join(', ')}) '
              '-> ${_brief(result)}',
        );
      }
      return result;
    }
    final Object? fnValue = _eval(callee, scope);
    final List<Object?> args = _evalArgs(expr.args, scope);
    final Object? result = _invoke(fnValue, args, expr.calleeName, expr.line);
    if (record && callee is VarE) {
      note(
        'L${expr.line} ${callee.name}(${args.map(_brief).join(', ')}) '
            '-> ${_brief(result)}',
      );
    }
    return result;
  }

  List<Object?> _evalArgs(List<ComputeExpr> args, ComputeScope scope) {
    guardCollection(args.length);
    return <Object?>[for (final ComputeExpr arg in args) _eval(arg, scope)];
  }

  Object? _invoke(Object? fnValue, List<Object?> args, String name, int line) {
    if (fnValue is ComputeBuiltin) {
      final String? arity = checkComputeArity(fnValue, args.length);
      if (arity != null) throw ComputeAbort(arity);
      return fnValue.fn(this, args);
    }
    if (fnValue is! ComputeClosure) {
      throw ComputeAbort('${ComputeErrorCodes.typeError}:L$line $name 不可调用');
    }
    return _invokeClosure(fnValue, args, name, line);
  }

  /// 调用闭包：作用域链取**定义处**（闭包语义），不是调用处。
  Object? _invokeClosure(
    ComputeClosure closure,
    List<Object?> args,
    String name,
    int line,
  ) {
    if (args.length != closure.params.length) {
      throw ComputeAbort(
        '${ComputeErrorCodes.wrongArity}:$name'
        '(形参 ${closure.params.length} 个，实到 ${args.length} 个@L$line)',
      );
    }
    _depth++;
    if (_depth > limits.maxCallDepth) {
      _depth--;
      throw const ComputeAbort(ComputeErrorCodes.limitCallDepth);
    }
    final ComputeScope inner = ComputeScope(closure.captured);
    for (int i = 0; i < closure.params.length; i++) {
      inner.declare(closure.params[i], args[i]);
    }
    try {
      _execBlock(closure.body, inner);
      return null;
    } on _ReturnSignal catch (signal) {
      return signal.value;
    } finally {
      _depth--;
    }
  }

  // ---- 草稿渲染 ----

  /// 一句话值摘要（草稿用）。渲染失败不升级为脚本失败——草稿是辅助信息。
  String _brief(Object? value) {
    try {
      final String text = computeText(value);
      return text.length > 120 ? '${text.substring(0, 120)}…' : text;
    } on ComputeAbort {
      return '<超量>';
    } catch (_) {
      return '<不可渲染>';
    }
  }
}

/// 顶层入口：解析 + 求值一个脚本。
///
/// [vars] 注入的变量对脚本可见（`now` 就从这里进来——解释器自己从不读时钟）。
ComputeRunResult runComputeScript(
  String source, {
  Map<String, Object?> vars = const <String, Object?>{},
  Map<String, ComputeBuiltin> builtins = const <String, ComputeBuiltin>{},
  ComputeSandboxLimits limits = ComputeSandboxLimits.defaults,
}) =>
    ComputeEvaluator(
      limits: limits,
      builtins: builtins,
      vars: vars,
    ).run(source);
