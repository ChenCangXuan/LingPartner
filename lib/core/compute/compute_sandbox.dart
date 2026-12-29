/// compute 沙箱的边界件（契约 `02` §2.2.2B T6「沙箱」行；验收 RW-27）。
///
/// 这个文件只做三件事，不含解释器本体：
/// 1. **黑名单**：脚本源里不允许出现的能力标识（文件、socket、进程、HTTP、isolate、import）。
/// 2. **限额**：步数、墙钟时间、循环迭代、集合长度、字符串长度、嵌套深度、输出体量、
///    调用深度。解释器在求值循环里主动检查这些阈值。
/// 3. **确定性序列化**：把求值结果渲染成文本，供草稿与体量判定共用一套口径。
///
/// 为什么超时不用 `Future.timeout`：同步计算跑在同一个微任务里，`Future.timeout`
/// 只会让**外层**先返回，计算本身继续占用 CPU 并且结果不可控（它不会真的停）。
/// 所以时间阈值必须由解释器自己在步计数间隙用 `Stopwatch` 检查后抛
/// [ComputeAbort]（RW-27 的判据「死循环在超时上限内被杀」指的是这个）。
library;

/// 求值中止。
///
/// **唯一携带稳定错误码的中止类型**：`code` 是给模型看的字符串（形如
/// `compute_limit:steps`），不含脚本正文、不含路径。解释器内部与 `ComputeTool`
/// 都捕获它并转成 [ToolResult.fail]，绝不让它冒到注册表外面
/// （注册表会把任何逃逸异常压成 `tool_error:<类型名>`，那是给未知故障用的兜底，
/// 不该是沙箱的正常出口）。
final class ComputeAbort implements Exception {
  const ComputeAbort(this.code);

  /// 稳定错误码。
  final String code;

  @override
  String toString() => 'ComputeAbort($code)';
}

/// 沙箱限额。
///
/// 数值取意的原则：**正常排期脚本远远碰不到，恶意/失控脚本一定碰到**。
/// 一次 RW-26 量级的装箱（约 20 条任务 × 30 天 × 3 段）实测约 2 万步，
/// 20 万步留了十倍余量；而 `while true {}` 在毫秒级就到顶。
final class ComputeSandboxLimits {
  const ComputeSandboxLimits({
    this.maxSteps = 200000,
    this.maxLoopIterations = 20000,
    this.maxCallDepth = 120,
    this.maxCollectionLength = 4000,
    this.maxMapEntries = 4000,
    this.maxStringLength = 20000,
    this.maxNestingDepth = 12,
    this.maxOutputChars = 60000,
    this.maxDraftEntries = 400,
    this.wallClock = const Duration(milliseconds: 1500),
    this.timeCheckStride = 512,
  });

  /// 求值步上限（每个表达式节点与每条语句各计一步）。
  final int maxSteps;

  /// 单个循环体的迭代上限（防 `for x in range(1000000)`）。
  final int maxLoopIterations;

  /// 用户函数递归深度上限（防栈溢出——栈溢出会逃出沙箱成 `tool_error`）。
  final int maxCallDepth;

  /// 列表长度上限。
  final int maxCollectionLength;

  /// 映射键数上限。
  final int maxMapEntries;

  /// 字符串长度上限（拼接与 `join` 都受它管，内存上限主要靠这条）。
  final int maxStringLength;

  /// 结果嵌套深度上限。
  final int maxNestingDepth;

  /// 结果渲染后的字符上限（结果体量上限）。
  final int maxOutputChars;

  /// 草稿条数上限；超出只截断草稿，不影响结果。
  final int maxDraftEntries;

  /// 墙钟上限。
  final Duration wallClock;

  /// 每多少步检查一次时间（检查本身也要钱，取 2 的幂）。
  final int timeCheckStride;

  static const ComputeSandboxLimits defaults = ComputeSandboxLimits();
}

/// compute 的稳定错误码表。
///
/// 码串是**契约面**：模型按它决定下一步（改脚本还是派 Worker），测试按它断言。
/// 改任何一个码都要同时改测试。
abstract final class ComputeErrorCodes {
  // ---- 黑名单 ----
  static const String deniedFile = 'compute_denied:file_ctor';
  static const String deniedSocket = 'compute_denied:socket_ctor';
  static const String deniedProcessRun = 'compute_denied:process_run';
  static const String deniedProcessStart = 'compute_denied:process_start';
  static const String deniedHttpClient = 'compute_denied:http_client';
  static const String deniedIsolateSpawn = 'compute_denied:isolate_spawn';
  static const String deniedImport = 'compute_denied:import_stmt';

  // ---- 限额 ----
  static const String limitSteps = 'compute_limit:steps';
  static const String limitTimeout = 'compute_limit:timeout';
  static const String limitIterations = 'compute_limit:loop_iterations';
  static const String limitCallDepth = 'compute_limit:call_depth';
  static const String limitCollection = 'compute_limit:collection_length';
  static const String limitString = 'compute_limit:string_length';
  static const String limitDepth = 'compute_limit:depth';
  static const String limitOutput = 'compute_limit:output_size';

  // ---- 用法错误（模型的脚本有问题）----
  static const String emptyScript = 'compute_usage:empty_script';
  static const String scriptTooLarge = 'compute_usage:script_too_large';
  static const String syntaxError = 'compute_usage:syntax_error';
  static const String unknownVariable = 'compute_usage:unknown_variable';
  static const String unknownFunction = 'compute_usage:unknown_function';
  static const String duplicateDeclaration = 'compute_usage:duplicate_variable';
  static const String readOnlyValue = 'compute_usage:read_only_value';
  static const String wrongArity = 'compute_usage:wrong_arity';
  static const String typeError = 'compute_usage:type_error';
  static const String badArgument = 'compute_usage:bad_argument';
  static const String missingSource = 'compute_usage:missing_source';
  static const String cycleResult = 'compute_usage:cyclic_result';

  /// 全部码串（测试用它断言「码表不漂移」）。
  static const List<String> all = <String>[
    deniedFile,
    deniedSocket,
    deniedProcessRun,
    deniedProcessStart,
    deniedHttpClient,
    deniedIsolateSpawn,
    deniedImport,
    limitSteps,
    limitTimeout,
    limitIterations,
    limitCallDepth,
    limitCollection,
    limitString,
    limitDepth,
    limitOutput,
    emptyScript,
    scriptTooLarge,
    syntaxError,
    unknownVariable,
    unknownFunction,
    duplicateDeclaration,
    readOnlyValue,
    wrongArity,
    typeError,
    badArgument,
    missingSource,
    cycleResult,
  ];
}

// --- 沙箱黑名单常量（RW-25 允许的唯一位置，区间的起止注释是扫描测试的判据）---
///
/// 下面两个表**只声明，不调用**。RW-25 的反向断言允许这些串出现在本区间内，
/// 出现在工具面源码（`lib/router/tools/`）里即失败；本区间是唯一允许的位置。
abstract final class ComputeDenylist {
  /// 源文本级黑名单（作用于剥掉注释与字符串字面量之后的脚本源）。
  ///
  /// 键是待匹配的原文片段，值是对应的稳定错误码。
  static const Map<String, String> sourceTokens = <String, String>{
    'File(': ComputeErrorCodes.deniedFile,
    'Socket(': ComputeErrorCodes.deniedSocket,
    'Process.run(': ComputeErrorCodes.deniedProcessRun,
    'Process.start(': ComputeErrorCodes.deniedProcessStart,
    'HttpClient': ComputeErrorCodes.deniedHttpClient,
    'Isolate.spawn': ComputeErrorCodes.deniedIsolateSpawn,
  };

  /// 标识符级黑名单：作为变量名或函数名出现即拒（比源文本级更宽，覆盖没带括号的写法）。
  static const Map<String, String> identifierTokens = <String, String>{
    'File': ComputeErrorCodes.deniedFile,
    'Socket': ComputeErrorCodes.deniedSocket,
    'Process': ComputeErrorCodes.deniedProcessRun,
    'HttpClient': ComputeErrorCodes.deniedHttpClient,
    'Isolate': ComputeErrorCodes.deniedIsolateSpawn,
    'Directory': ComputeErrorCodes.deniedFile,
    'Platform': ComputeErrorCodes.deniedProcessRun,
    'import': ComputeErrorCodes.deniedImport,
  };
}
// --- 黑名单常量区间结束 ---

/// 脚本源上限（字符）。超限直接拒，不进入词法分析。
const int kComputeMaxSourceChars = 20000;

/// 剥掉注释与字符串内容，得到「只有代码形状」的文本。
///
/// 为什么要剥：模型完全可能在草稿字符串里写「请用文件构造调用去读文件」，
/// 那是**数据**，
/// 不是能力调用。把字符串内容与注释从黑名单扫描里排除，才能既不放过真调用、
/// 又不误杀正常文本。
///
/// 词法器负责真正的字面量解析；这里只需要**不数错引号**，所以按字符扫一遍：
/// - `//` 到行尾：整段丢弃（保留换行，行号才对得上）；
/// - `/* */`：丢弃（保留换行）；
/// - 单/双引号字符串：内容换成空格，保留定界符与转义。
String stripComputeNonCode(String source) {
  final StringBuffer out = StringBuffer();
  int i = 0;
  final int n = source.length;
  while (i < n) {
    final int ch = source.codeUnitAt(i);
    final int next = i + 1 < n ? source.codeUnitAt(i + 1) : 0;
    // 行注释
    if (ch == 0x2F && next == 0x2F) {
      while (i < n && source.codeUnitAt(i) != 0x0A) {
        i++;
      }
      continue;
    }
    // 块注释
    if (ch == 0x2F && next == 0x2A) {
      i += 2;
      while (i < n) {
        if (source.codeUnitAt(i) == 0x0A) {
          out.write('\n');
          i++;
          continue;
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
    // 字符串字面量
    if (ch == 0x27 || ch == 0x22) {
      final int quote = ch;
      out.writeQuote(quote);
      i++;
      while (i < n) {
        final int c = source.codeUnitAt(i);
        if (c == 0x5C && i + 1 < n) {
          // 转义：反斜杠保留，后一位换成空格（内容不外泄）
          out.write('\\');
          i += 2;
          continue;
        }
        if (c == quote) {
          out.writeQuote(quote);
          i++;
          break;
        }
        if (c == 0x0A) {
          // 未闭合的字符串：把换行原样留下，交给词法器报错
          out.write('\n');
          i++;
          continue;
        }
        out.write(' ');
        i++;
      }
      continue;
    }
    out.writeCharCode(ch);
    i++;
  }
  return out.toString();
}

extension on StringBuffer {
  void writeQuote(int quote) => writeCharCode(quote);
}

/// 源文本级黑名单扫描。命中返回对应稳定码，干净返回 null。
String? findComputeSourceDenial(String codeOnlySource) {
  for (final MapEntry<String, String> entry
      in ComputeDenylist.sourceTokens.entries) {
    if (codeOnlySource.contains(entry.key)) return entry.value;
  }
  return null;
}

/// 标识符级黑名单扫描（词法之后跑，成本与词法同级）。
String? findComputeIdentifierDenial(Iterable<String> identifiers) {
  for (final String name in identifiers) {
    final String? code = ComputeDenylist.identifierTokens[name];
    if (code != null) return code;
  }
  return null;
}

// ---------------------------------------------------------------------------
// 确定性渲染
// ---------------------------------------------------------------------------

/// 渲染结果的累加器（深度、条目数、字符数三重上限一起判）。
final class _RenderBudget {
  _RenderBudget(this.maxChars, this.maxEntries);

  final int maxChars;
  final int maxEntries;
  int chars = 0;
  int entries = 0;

  void add(int count) {
    chars += count;
    if (chars > maxChars) throw const ComputeAbort(ComputeErrorCodes.limitOutput);
  }

  void addEntry() {
    entries++;
    if (entries > maxEntries) {
      throw const ComputeAbort(ComputeErrorCodes.limitCollection);
    }
  }
}

/// 把值渲染成**确定性**文本（RW-27 的「返回体含完整草稿」与体量判定共用）。
///
/// 确定性说明：
/// - 映射按**插入顺序**输出（Dart 的 `Map` 字面量就是插入序，解释器不会重排），
///   不排序——排序会让「同一个脚本两次输出不同键序」变成不可观察，反而掩盖问题；
/// - 浮点用 Dart 的 `toString()`，同一平台同一值必然同串；
/// - 函数值渲染成 `<fn>`，不可编码为 JSON，由 [computeValueToJson] 统一处理。
///
/// 超限抛 [ComputeAbort]（深度 / 体量 / 集合长度三个码）。
String renderComputeValue(
  Object? value, {
  int maxDepth = 12,
  int maxChars = 60000,
  int maxEntries = 20000,
  int? maxLength,
}) {
  final _RenderBudget budget = _RenderBudget(maxChars, maxEntries);
  final StringBuffer buf = StringBuffer();
  _render(value, 0, maxDepth, budget, buf, forceString: false);
  final String text = buf.toString();
  if (maxLength != null && text.length > maxLength) {
    throw const ComputeAbort(ComputeErrorCodes.limitString);
  }
  return text;
}

void _render(
  Object? value,
  int depth,
  int maxDepth,
  _RenderBudget budget,
  StringBuffer out, {
  required bool forceString,
}) {
  if (depth > maxDepth) throw const ComputeAbort(ComputeErrorCodes.limitDepth);
  if (value == null) {
    out.write('null');
    budget.add(4);
    return;
  }
  if (value is bool) {
    out.write(value ? 'true' : 'false');
    budget.add(value ? 4 : 5);
    return;
  }
  if (value is num) {
    final String s = value.toString();
    out.write(s);
    budget.add(s.length);
    return;
  }
  if (value is String) {
    if (value.length > budget.maxChars) {
      throw const ComputeAbort(ComputeErrorCodes.limitOutput);
    }
    out.write(_quoteString(value, quote: forceString || depth > 0 ? '""' : ''));
    budget.add(value.length + 2);
    return;
  }
  if (value is ComputeCallableValue) {
    out.write('<fn>');
    budget.add(4);
    return;
  }
  if (value is DateTime) {
    // 解释器不产 DateTime（日期一律 ISO 串），这里只为防御性可渲染。
    final String s = value.toUtc().toIso8601String();
    out.write('"$s"');
    budget.add(s.length + 2);
    return;
  }
  if (value is List<Object?>) {
    out.write('[');
    budget.add(2);
    bool first = true;
    for (final Object? item in value) {
      if (!first) {
        out.write(', ');
        budget.add(2);
      }
      first = false;
      budget.addEntry();
      _render(item, depth + 1, maxDepth, budget, out, forceString: true);
    }
    out.write(']');
    budget.add(1);
    return;
  }
  if (value is Map<Object?, Object?>) {
    out.write('{');
    budget.add(2);
    bool first = true;
    for (final MapEntry<Object?, Object?> entry in value.entries) {
      if (!first) {
        out.write(', ');
        budget.add(2);
      }
      first = false;
      budget.addEntry();
      _renderKey(entry.key, budget, out);
      out.write(': ');
      budget.add(2);
      _render(entry.value, depth + 1, maxDepth, budget, out, forceString: true);
    }
    out.write('}');
    budget.add(1);
    return;
  }
  // 未知类型：渲染类型名，不渲染正文（正文可能含路径或异常串，`09` 证据纪律）。
  final String s = '<${value.runtimeType}>';
  out.write(s);
  budget.add(s.length);
}

void _renderKey(Object? key, _RenderBudget budget, StringBuffer out) {
  if (key is String) {
    out.write(_quoteString(key, quote: '"'));
    budget.add(key.length + 2);
    return;
  }
  final String s = key.toString();
  out.write(s);
  budget.add(s.length);
}

String _quoteString(String value, {required String quote}) {
  if (quote.isEmpty) return value;
  final StringBuffer out = StringBuffer(quote);
  for (final int rune in value.runes) {
    switch (rune) {
      case 0x22:
        out.write(r'\"');
      case 0x5C:
        out.write(r'\\');
      case 0x0A:
        out.write(r'\n');
      case 0x0D:
        out.write(r'\r');
      case 0x09:
        out.write(r'\t');
      default:
        out.writeCharCode(rune);
    }
  }
  out.write(quote);
  return out.toString();
}

/// 把值中的**函数**换成 `<fn>` 文本，得到可进 payload 的 JSON 安全结构。
///
/// 深度 / 条目 / 体量三重上限在这一步一并判（payload 必须能被注册表编码，
/// 所以这一步不是可选美化）。循环引用报 [ComputeErrorCodes] cycleResult，
/// 而不是让 JSON 编码炸开。
Object? computeValueToJson(
  Object? value, {
  int maxDepth = 12,
  int maxChars = 60000,
  int maxEntries = 20000,
}) {
  final Set<Object> path = <Object>{};
  return _toJson(value, 0, maxDepth, _RenderBudget(maxChars, maxEntries), path);
}

Object? _toJson(
  Object? value,
  int depth,
  int maxDepth,
  _RenderBudget budget,
  Set<Object> path,
) {
  if (depth > maxDepth) throw const ComputeAbort(ComputeErrorCodes.limitDepth);
  if (value == null || value is bool || value is num || value is String) {
    // 字符串是 payload 体量的主要来源：不计它就等于没有结果体量上限。
    if (value is String) budget.add(value.length);
    return value;
  }
  if (value is ComputeCallableValue) {
    return '<fn>';
  }
  if (path.contains(value)) {
    throw const ComputeAbort(ComputeErrorCodes.cycleResult);
  }
  path.add(value);
  try {
    if (value is List<Object?>) {
      final List<Object?> out = <Object?>[];
      for (final Object? item in value) {
        budget.addEntry();
        out.add(_toJson(item, depth + 1, maxDepth, budget, path));
      }
      return out;
    }
    if (value is Map<Object?, Object?>) {
      final Map<String, Object?> out = <String, Object?>{};
      for (final MapEntry<Object?, Object?> entry in value.entries) {
        budget.addEntry();
        final String key = entry.key is String
            ? entry.key as String
            : entry.key.toString();
        out[key] = _toJson(entry.value, depth + 1, maxDepth, budget, path);
      }
      return out;
    }
  } finally {
    path.remove(value);
  }
  throw const ComputeAbort(ComputeErrorCodes.typeError);
}

/// 标记接口：值本身可被调用（内置函数或用户 `fn` 闭包）。
///
/// 渲染器与 JSON 收敛器靠它把函数值压成 `<fn>`——函数值不能进 payload，
/// 但「脚本返回了一个函数」这种模型错误要给可读的输出，而不是类型名。
abstract interface class ComputeCallableValue {
  /// 可调用体的名字（用于错误消息与草稿）。
  String get callableName;
}

/// 库函数能碰到的沙箱资源。
///
/// **为什么用接口而不是把解释器对象传进去**：预置函数要能往草稿里写轨迹
/// （装箱被淘汰的候选、迭代记录），也要能申请「这个返回值长度是否超限」，
/// 但它不该拿到求值器本身（否则一个库函数就能构造表达式递归求值，
/// 限额与黑名单全绕开了）。这个接口只暴露这两件事。
abstract interface class ComputeSink {
  /// 当前生效的限额。
  ComputeSandboxLimits get limits;

  /// 追加一条草稿（超上限由实现侧截断，调用方不必判）。
  void note(String text);

  /// 集合长度守卫：超限抛 [ComputeAbort]（码 `compute_limit:collection_length`）。
  void guardCollection(int length);

  /// 字符串长度守卫：超限抛 [ComputeAbort]（码 `compute_limit:string_length`）。
  void guardString(int length);

  /// 消耗一段求值预算（库函数内部的循环必须记账，否则装箱循环不计步）。
  void burn(int steps);

  /// 调用脚本传进来的函数值（`map(xs, fn)` 一类高阶库函数需要）。
  ///
  /// 这是库函数唯一能「执行代码」的通道，而它只能执行**脚本自己声明的闭包**：
  /// 步数、迭代上限、调用深度、递归防护全部仍由求值器计账，库函数拿不到求值器本身。
  Object? apply(Object? callable, List<Object?> args);
}

/// 一个内置库函数。
final class ComputeBuiltin {
  const ComputeBuiltin({
    required this.name,
    required this.minArgs,
    this.maxArgs,
    required this.arityDoc,
    required this.fn,
  });

  final String name;

  /// 必填参数个数。
  final int minArgs;

  /// 参数个数上限；null 表示变长。
  final int? maxArgs;

  /// 一句话签名说明（进函数清单，也进 arity 错误消息）。
  final String arityDoc;

  final Object? Function(ComputeSink sink, List<Object?> args) fn;
}

/// 参数个数校验。返回 null 表示通过，否则返回给模型的错误消息码串。
String? checkComputeArity(ComputeBuiltin builtin, int actual) {
  if (actual < builtin.minArgs ||
      (builtin.maxArgs != null && actual > builtin.maxArgs!)) {
    return '${ComputeErrorCodes.wrongArity}:${builtin.name}'
        '(期望 ${builtin.arityDoc}，实到 $actual 参数)';
  }
  return null;
}
