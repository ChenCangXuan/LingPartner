/// 通知拦截规则的真源（契约 `06` §6.3.4；`01` 对外接口表的 `InterceptRuleStore`）。
///
/// ## 为什么规则引擎在 Dart 而不在 Kotlin
///
/// 规则由**模型**维护（`notification_rule_create` 等四个工具），执行由**程序**做。
/// 两边必须看同一份规则、用同一个正则引擎——Dart 侧编译、Dart 侧匹配，
/// Kotlin 只负责把「收到一条通知」这件事问过来（`filterNotification`）。
/// 把规则搬进 Kotlin 意味着两套正则方言（PCRE vs ECMAScript）和两处状态，
/// 而它们的分歧只在**某条规则突然不生效**时才被发现。
///
/// ## 正则安全（§6.3.4 六条硬约束）
///
/// 1. 长度 ≤ 200；
/// 2. 禁嵌套量词与回溯型分支（`(a+)+`、`(a|a)*` 这类能把匹配时间炸成指数的形状）；
/// 3. 编译超过 50ms 拒绝入库；
/// 4. 单条匹配超过 50ms 自动禁用并带 `disabledReason: 'slow-regex'`；
/// 5. 规则总数 ≤ 50（超了 `rule_capacity`）；
/// 6. 引擎固定 `RegExp(unicode: false, multiLine: false)`——**不开 unicode**
///    是为了让 `\\d`/`\\w` 的语义与模型脑子里的一致；不开 multiLine 是为了让
///    `^`/`$` 只认整串，避免一条 `^.*$` 把多行正文全吃掉。
///
/// 第 2 条是**形状检查**而不是完备判定（判定任意正则的回溯复杂度是停机问题级别的），
/// 所以第 4 条必须有：形状检查漏掉的，运行期用计时兜住。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 规则动作。闭集四项（§6.3.4）。
enum RuleAction {
  /// 折叠：通知进汇总，不在通知栏逐条显示。
  fold('fold'),

  /// 高亮：照常显示，但标记出来。
  highlight('highlight'),

  /// 丢弃：撤回。
  drop('drop'),

  /// 放行：显式豁免（优先级高于其它规则，用来给某类通知开口子）。
  allow('allow');

  const RuleAction(this.wire);

  final String wire;

  static RuleAction? tryParse(Object? value) {
    if (value is! String) return null;
    for (final RuleAction action in values) {
      if (action.wire == value) return action;
    }
    return null;
  }
}

/// 一条拦截规则。
class InterceptRule {
  const InterceptRule({
    required this.ruleId,
    required this.pattern,
    required this.action,
    this.appFilter,
    this.priority = 50,
    this.enabled = true,
    this.revision = 1,
    this.disabledReason,
    this.createdAt,
    this.compiledMs = 0,
    this.hits = 0,
    this.falsePositives = 0,
    this.source = sourceRegex,
  });

  /// 规则来源的闭集值（契约 08 §8.6.2「两段并列、各标来源」）。
  ///
  /// **为什么是显式字段而不是靠猜**：正则段与手动段在规则页并列展示，
  /// 界面必须知道一条规则从哪来；从 pattern 文字反推是猜测——
  /// 同一串正则既可能被模型写、也可能被人手敲。历史数据没有这个字段，
  /// 解析时按 [sourceRegex] 回落（那时只有 notification_rule_create
  /// 一个写入口，来源必然是模型）。
  static const String sourceRegex = 'regex';

  /// 人工添加（规则页手写正则的入口）。
  static const String sourceManual = 'manual';

  /// 是否是认识的来源值。非法值一律回落 [sourceRegex]，不抛。
  static bool isKnownSource(String value) =>
      value == sourceRegex || value == sourceManual;

  final String ruleId;
  final String pattern;
  final RuleAction action;

  /// 只对某个包名生效。null 表示全部应用。
  final String? appFilter;

  /// 0–100，大的先判。
  final int priority;

  final bool enabled;

  /// 每次写入 +1，删除要带 `expectedRevision`（乐观锁）。
  final int revision;

  /// 非空即「被自动停用」，取值见 §6.3.4（当前只有 `slow-regex`）。
  final String? disabledReason;

  final String? createdAt;

  /// 入库时的编译耗时（毫秒，三位小数）。
  final double compiledMs;

  final int hits;
  final int falsePositives;

  /// 规则来源：闭集 [sourceRegex] / [sourceManual]，缺省 [sourceRegex]。
  ///
  /// [tryParse] 对缺字段与非法值都回落 [sourceRegex]，因此历史数据
  /// （该字段出现之前写入的）照旧可读，不需要迁移。
  final String source;

  bool get usable => enabled && disabledReason == null;

  InterceptRule copyWith({
    RuleAction? action,
    String? appFilter,
    int? priority,
    bool? enabled,
    int? revision,
    String? disabledReason,
    bool clearDisabledReason = false,
    int? hits,
    int? falsePositives,
    String? source,
  }) => InterceptRule(
    ruleId: ruleId,
    pattern: pattern,
    action: action ?? this.action,
    appFilter: appFilter ?? this.appFilter,
    priority: priority ?? this.priority,
    enabled: enabled ?? this.enabled,
    revision: revision ?? this.revision,
    disabledReason: clearDisabledReason ? null : (disabledReason ?? this.disabledReason),
    createdAt: createdAt,
    compiledMs: compiledMs,
    hits: hits ?? this.hits,
    falsePositives: falsePositives ?? this.falsePositives,
    // **来源必须透传**：recordHit 与 disable 都走 copyWith，
    // 漏这一行会让每次计数把手工规则悄悄抹回 regex。
    source: source ?? this.source,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'ruleId': ruleId,
    'pattern': pattern,
    'action': action.wire,
    if (appFilter != null) 'appFilter': appFilter,
    'priority': priority,
    'enabled': enabled,
    'revision': revision,
    if (disabledReason != null) 'disabledReason': disabledReason,
    if (createdAt != null) 'createdAt': createdAt,
    'compiledMs': compiledMs,
    'hits': hits,
    'falsePositives': falsePositives,
    'source': source,
  };

  static InterceptRule? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['ruleId'];
    final Object? pattern = raw['pattern'];
    final RuleAction? action = RuleAction.tryParse(raw['action']);
    if (id is! String || id.isEmpty || pattern is! String || action == null) {
      return null;
    }
    final Object? appFilter = raw['appFilter'];
    // 缺字段（历史数据）与非法值同样回落 [sourceRegex]：解析宁宽松不抛，
    // 否则一条旧规则会让整张表回读失败（PrefsInterceptRuleStore 逐条 tryParse）。
    final Object? sourceRaw = raw['source'];
    final String source = sourceRaw is String && isKnownSource(sourceRaw)
        ? sourceRaw
        : sourceRegex;
    return InterceptRule(
      ruleId: id,
      pattern: pattern,
      action: action,
      appFilter: appFilter is String && appFilter.isNotEmpty ? appFilter : null,
      priority: raw['priority'] is int ? raw['priority']! as int : 50,
      enabled: raw['enabled'] != false,
      revision: raw['revision'] is int ? raw['revision']! as int : 1,
      disabledReason: raw['disabledReason'] is String ? raw['disabledReason']! as String : null,
      createdAt: raw['createdAt'] is String ? raw['createdAt']! as String : null,
      compiledMs: raw['compiledMs'] is num ? (raw['compiledMs']! as num).toDouble() : 0,
      hits: raw['hits'] is int ? raw['hits']! as int : 0,
      falsePositives:
          raw['falsePositives'] is int ? raw['falsePositives']! as int : 0,
      source: source,
    );
  }
}

/// 命中统计（`01` 对外接口表的 `InterceptStats`）。
class InterceptStats {
  const InterceptStats({
    required this.totalRules,
    required this.enabledRules,
    required this.hits,
    required this.falsePositives,
    required this.byRule,
  });

  final int totalRules;
  final int enabledRules;
  final int hits;
  final int falsePositives;
  final Map<String, int> byRule;

  Map<String, Object?> toJson() => <String, Object?>{
    'totalRules': totalRules,
    'enabledRules': enabledRules,
    'hits': hits,
    'falsePositives': falsePositives,
    'byRule': byRule,
  };
}

/// 规则存储（契约 `01` 对外接口表四个成员 + 写入口）。
///
/// 读三个成员照 `01` 的形状；写入是四个 `rule_*` 工具唯一能碰的地方，
/// 所以单列 `save` / `remove` / `recordHit`。
abstract class InterceptRuleStore {
  /// 全部规则（含停用），按 priority 降序、同优先级按 ruleId 升序。
  List<InterceptRule> list();

  InterceptStats stats();

  Future<void> reportFalsePositive(String ruleId, String notificationKey);

  /// 落库（新建或覆盖同 id）。**规则总数上限由调用方在写入前判**。
  Future<void> save(InterceptRule rule);

  /// 删除。找不到返回 false。
  Future<bool> remove(String ruleId);

  /// 记一次命中（命中计数供 `rule_list` 与 `stats` 用）。
  Future<void> recordHit(String ruleId);

  /// 自动停用（`slow-regex`）。
  Future<void> disable(String ruleId, String reason);
}

/// 内存实现（测试与「存储不可用时的降级」用）。
class InMemoryInterceptRuleStore implements InterceptRuleStore {
  InMemoryInterceptRuleStore([List<InterceptRule> seed = const <InterceptRule>[]]) {
    for (final InterceptRule rule in seed) {
      _rules[rule.ruleId] = rule;
    }
  }

  final Map<String, InterceptRule> _rules = <String, InterceptRule>{};
  final Map<String, int> _falsePositives = <String, int>{};

  @override
  List<InterceptRule> list() => _sorted(_rules.values);

  @override
  InterceptStats stats() => _stats(_rules.values, _falsePositives);

  @override
  Future<void> reportFalsePositive(String ruleId, String notificationKey) async {
    _falsePositives[ruleId] = (_falsePositives[ruleId] ?? 0) + 1;
    final InterceptRule? rule = _rules[ruleId];
    if (rule != null) {
      _rules[ruleId] = rule.copyWith(
        falsePositives: rule.falsePositives + 1,
      );
    }
  }

  @override
  Future<void> save(InterceptRule rule) async {
    _rules[rule.ruleId] = rule;
  }

  @override
  Future<bool> remove(String ruleId) async {
    _falsePositives.remove(ruleId);
    return _rules.remove(ruleId) != null;
  }

  @override
  Future<void> recordHit(String ruleId) async {
    final InterceptRule? rule = _rules[ruleId];
    if (rule != null) _rules[ruleId] = rule.copyWith(hits: rule.hits + 1);
  }

  @override
  Future<void> disable(String ruleId, String reason) async {
    final InterceptRule? rule = _rules[ruleId];
    if (rule != null) _rules[ruleId] = rule.copyWith(disabledReason: reason);
  }
}

/// `SharedPreferences` 实现（生产路径）。
///
/// 只存规则与计数，**不存通知事实**（那是 [PhoneNotificationHub] 的事）。
class PrefsInterceptRuleStore implements InterceptRuleStore {
  PrefsInterceptRuleStore(this._prefs);

  static const String kRulesKey = 'phone.notification.rules';
  static const String kFalsePositiveKey = 'phone.notification.falsePositives';

  final SharedPreferences _prefs;
  List<InterceptRule>? _cache;
  Map<String, int>? _fpCache;

  List<InterceptRule> _load() {
    final List<InterceptRule>? cached = _cache;
    if (cached != null) return cached;
    final String? raw = _prefs.getString(kRulesKey);
    final List<InterceptRule> rules = <InterceptRule>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final Object? item in decoded) {
            final InterceptRule? rule = InterceptRule.tryParse(item);
            if (rule != null) rules.add(rule);
          }
        }
      } on FormatException {
        // 存档坏了不等于规则不存在：清空重来比带着坏数据跑更安全。
      }
    }
    _cache = rules;
    return rules;
  }

  Map<String, int> _loadFp() {
    final Map<String, int>? cached = _fpCache;
    if (cached != null) return cached;
    final String? raw = _prefs.getString(kFalsePositiveKey);
    final Map<String, int> map = <String, int>{};
    if (raw != null && raw.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final MapEntry<Object?, Object?> entry in decoded.entries) {
            final Object? value = entry.value;
            if (value is int) map['${entry.key}'] = value;
          }
        }
      } on FormatException {
        // 同上：坏档不阻塞。
      }
    }
    _fpCache = map;
    return map;
  }

  Future<void> _flush() async {
    final List<InterceptRule> rules = _load();
    await _prefs.setString(
      kRulesKey,
      jsonEncode(<Object?>[for (final InterceptRule rule in rules) rule.toJson()]),
    );
  }

  Future<void> _flushFp() async {
    await _prefs.setString(kFalsePositiveKey, jsonEncode(_loadFp()));
  }

  @override
  List<InterceptRule> list() => _sorted(_load());

  @override
  InterceptStats stats() => _stats(_load(), _loadFp());

  @override
  Future<void> reportFalsePositive(String ruleId, String notificationKey) async {
    final Map<String, int> fp = _loadFp();
    fp[ruleId] = (fp[ruleId] ?? 0) + 1;
    final List<InterceptRule> rules = _load();
    for (int i = 0; i < rules.length; i++) {
      if (rules[i].ruleId == ruleId) {
        rules[i] = rules[i].copyWith(falsePositives: rules[i].falsePositives + 1);
        break;
      }
    }
    await _flush();
    await _flushFp();
  }

  @override
  Future<void> save(InterceptRule rule) async {
    final List<InterceptRule> rules = _load();
    final int index = rules.indexWhere(
      (InterceptRule item) => item.ruleId == rule.ruleId,
    );
    if (index >= 0) {
      rules[index] = rule;
    } else {
      rules.add(rule);
    }
    await _flush();
  }

  @override
  Future<bool> remove(String ruleId) async {
    final List<InterceptRule> rules = _load();
    final int before = rules.length;
    rules.removeWhere((InterceptRule rule) => rule.ruleId == ruleId);
    final Map<String, int> fp = _loadFp();
    fp.remove(ruleId);
    if (rules.length == before) return false;
    await _flush();
    await _flushFp();
    return true;
  }

  @override
  Future<void> recordHit(String ruleId) async {
    final List<InterceptRule> rules = _load();
    for (int i = 0; i < rules.length; i++) {
      if (rules[i].ruleId == ruleId) {
        rules[i] = rules[i].copyWith(hits: rules[i].hits + 1);
        await _flush();
        return;
      }
    }
  }

  @override
  Future<void> disable(String ruleId, String reason) async {
    final List<InterceptRule> rules = _load();
    for (int i = 0; i < rules.length; i++) {
      if (rules[i].ruleId == ruleId) {
        rules[i] = rules[i].copyWith(disabledReason: reason);
        await _flush();
        return;
      }
    }
  }
}

List<InterceptRule> _sorted(Iterable<InterceptRule> rules) {
  final List<InterceptRule> list = rules.toList()
    ..sort((InterceptRule a, InterceptRule b) {
      final int byPriority = b.priority.compareTo(a.priority);
      if (byPriority != 0) return byPriority;
      return a.ruleId.compareTo(b.ruleId);
    });
  return list;
}

InterceptStats _stats(
  Iterable<InterceptRule> rules,
  Map<String, int> falsePositives,
) {
  int hits = 0;
  int enabled = 0;
  final Map<String, int> byRule = <String, int>{};
  for (final InterceptRule rule in rules) {
    hits += rule.hits;
    if (rule.usable) enabled++;
    byRule[rule.ruleId] = rule.hits;
  }
  int fp = 0;
  for (final int value in falsePositives.values) {
    fp += value;
  }
  return InterceptStats(
    totalRules: rules.length,
    enabledRules: enabled,
    hits: hits,
    falsePositives: fp,
    byRule: byRule,
  );
}

/// 正则编译与安全判定。
abstract final class RegexGuard {
  /// 规则长度上限（§6.3.4）。
  static const int maxPatternLength = 200;

  /// 编译耗时上限（毫秒）。
  static const int maxCompileMs = 50;

  /// 单次匹配耗时上限（毫秒）。
  static const int maxMatchMs = 50;

  /// 编译 + 形状检查。失败返回 `(null, 原因)`。
  ///
  /// 原因取值：`pattern_too_long` / `nested_quantifier` / `backtracking_alternation`
  /// / `syntax_error` / `compile_too_slow`。工具层把它们统一翻成
  /// `regex_rejected:<原因>`（§6.3.4 的失败码只有 `regex_rejected`，原因进 detail）。
  static (RegExp?, String?) compile(String pattern) {
    if (pattern.isEmpty) return (null, 'empty_pattern');
    if (pattern.length > maxPatternLength) return (null, 'pattern_too_long');
    final String? shape = _shapeProblem(pattern);
    if (shape != null) return (null, shape);

    final Stopwatch watch = Stopwatch()..start();
    RegExp compiled;
    try {
      compiled = RegExp(pattern, unicode: false, multiLine: false);
    } on FormatException {
      return (null, 'syntax_error');
    }
    watch.stop();
    if (watch.elapsedMilliseconds > maxCompileMs) {
      return (null, 'compile_too_slow');
    }
    return (compiled, null);
  }

  /// 形状检查：嵌套量词 + 回溯型分支。
  ///
  /// 只抓两类最容易写出灾难性回溯的形状：
  /// - 量词套在「自身含量词的分组」上：`(a+)+ `、`(\\w*)*`；
  /// - 分支里两边可匹配同一前缀且整体再量化：`(a|a)*`、`(\\d|\\d\\d)+`。
  ///
  /// **不完备**（见文件头），所以运行期还有 50ms 计时兜底。
  static String? _shapeProblem(String pattern) {
    // 一层分组的内容（不含嵌套括号），后面紧跟量词。
    final RegExp nested = RegExp(r'\(([^()]*)\)\s*[+*]\s*[+*?]?');
    if (nested.hasMatch(pattern)) return 'nested_quantifier';

    final RegExp groupQuantified = RegExp(r'\(([^()]*)\)\s*(?:[+*]|\{\d+,\s*\})');
    for (final RegExpMatch match in groupQuantified.allMatches(pattern)) {
      final String inner = match.group(1) ?? '';
      // 内层已带量词，外层再量化 = 嵌套量词。
      if (RegExp(r'[+*]|\{\d+,\s*\}').hasMatch(inner)) {
        return 'nested_quantifier';
      }
      // 内层是分支且分支有共同前缀，外层再量化 = 回溯型分支。
      if (inner.contains('|')) {
        final List<String> branches = inner.split('|');
        if (_sharesPrefix(branches)) return 'backtracking_alternation';
      }
    }
    return null;
  }

  static bool _sharesPrefix(List<String> branches) {
    for (int i = 0; i < branches.length; i++) {
      for (int j = i + 1; j < branches.length; j++) {
        final String a = branches[i];
        final String b = branches[j];
        if (a.isEmpty || b.isEmpty) continue;
        if (a.startsWith(b) || b.startsWith(a)) return true;
        if (a[0] == b[0]) return true;
      }
    }
    return false;
  }

  /// 计时一次匹配。超时返回 false（调用方据此自动停用）。
  static bool matchWithinBudget(RegExp regex, String sample) {
    final Stopwatch watch = Stopwatch()..start();
    regex.hasMatch(sample);
    watch.stop();
    return watch.elapsedMilliseconds <= maxMatchMs;
  }
}
