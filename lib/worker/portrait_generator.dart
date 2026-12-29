/// L4 用户画像的生成器（契约 `05` §5.4、`03` §3.8.3 / §3.8.8）。
///
/// ## 输入只有 L3（§5.4.1）
///
/// [generate] 的入参是 [EvidenceSet]（一批 L3 原始证据：正文片段 + 对象 ID +
/// revision + occurred_at + 独立性标记）与 [L2State]（数值，供语气参考）。
/// **上一日的 L4 正文绝不进这个方法**：反振荡是写入侧的比较门
/// （`PortraitStore` 的 §5.4.4 三门），不是生成上下文。
///
/// 这条纪律必须能在源码上被 grep 到：本文件不出现任何「读昨日画像」的调用，
/// 也不接收 `PortraitSnapshot` 参数。要拿上一版做比对，只有写入层能拿。
///
/// ## 提示词必须同时给正文片段与 ID（§5.4.2）
///
/// 只给 ID，模型不知道那条证据说了什么，只能编；只给正文，模型编不出可回查的
/// 引用。两者都给，并且**逐条**给出 `[kind:id@rev]` 形态的锚点，模型才有能力
/// 「原样抄」。抄错由写入前的引用闭集校验兜住（§5.4.3）。
///
/// ## 八格全空是合法结果（§5.8.5）
///
/// 证据不够时宁可产出空格 + `status: draft` + 空 `evidence_refs`，也不许把
/// 「没什么可说的」渲染成一条泛泛而谈的画像。
library;

import 'dart:convert';

import '../business/logical_day.dart';
import '../core/logging/app_logger.dart';
import '../data/memory/portrait_store.dart';
import '../data/memory/portrait_types.dart';
import '../router/model_client.dart';

/// 一次生成的结果（快照 + 诊断）。
class PortraitGeneration {
  const PortraitGeneration({
    required this.snapshot,
    this.reason = '',
    this.truncatedCells = const <String>[],
    this.rejectedCells = const <String>[],
    this.validationErrors = const <String>[],
    this.attempts = 1,
  });

  final PortraitSnapshot snapshot;

  /// 空结果的原因（`no-model-channel` / `model-error:<code>` / `validation-failed:...` / `empty-grid` …）。
  final String reason;

  /// 超预算的格（§5.10 的 `truncatedCells`，硬校验不通过时触发重写而非静默截断）。
  final List<String> truncatedCells;

  /// 规则校验未通过的格（第三人称/性格标签/N天门等）。
  final List<String> rejectedCells;

  /// 最后一轮结构化逐条校验错误列表。
  final List<String> validationErrors;

  /// 本次实际调用模型的尝试次数（1–3）。
  final int attempts;
}

/// 画像生成器。
///
/// 构造参数注入，不做全局单例（`main.dart` 的装配点传进来）。
class PortraitGenerator {
  PortraitGenerator({
    required this.personaKey,
    RouterModelClient? client,
    this.modelId,
    this.maxTokens,
    this.config = const PortraitOscillationConfig(),
    this.logicalDayBoundaryHour,
    DateTime Function()? clock,
  }) : _client = client,
       _clock = clock ?? DateTime.now;

  static const int maxValidationAttempts = 3;

  final String personaKey;
  final RouterModelClient? _client;
  final String? modelId;
  final int? maxTokens;
  final PortraitOscillationConfig config;

  /// 本地生活日界起点小时（null 时自动读取 [LogicalDay.currentStartHour]）。
  final int? logicalDayBoundaryHour;
  final DateTime Function() _clock;

  int get effectiveLogicalDayBoundaryHour =>
      logicalDayBoundaryHour ?? LogicalDay.currentStartHour;

  /// 最近一次生成的诊断（供审计与测试读取）。
  PortraitGeneration? last;

  bool get canGenerate => _client != null;

  /// 生成一份当日快照（带硬校验 + 逐条结构化报错重写闭环，最多 3 次，失败闭合）。
  ///
  /// 返回的快照 `revision` 是**意图值 1**：真正落盘时由 `PortraitStore` 按盘上
  /// 基线 +1 覆盖（同日重写的单调性只能由写入层保证）。
  Future<PortraitSnapshot> generate(
    EvidenceSet evidence,
    L2State? state, {
    DateTime? targetDay,
  }) async {
    final DateTime now = _clock();
    final DateTime logicalDay = targetDay != null
        ? LogicalDay.calendarDateOf(targetDay)
        : portraitLogicalDay(
            now,
            boundaryHour: effectiveLogicalDayBoundaryHour,
          );
    final String dateKey = portraitDateKey(logicalDay);
    final RouterModelClient? client = _client;

    if (client == null) {
      final PortraitGeneration generation = PortraitGeneration(
        snapshot: _emptySnapshot(dateKey: dateKey, now: now),
        reason: 'no-model-channel',
      );
      last = generation;
      return generation.snapshot;
    }
    if (evidence.isEmpty) {
      final PortraitGeneration generation = PortraitGeneration(
        snapshot: _emptySnapshot(dateKey: dateKey, now: now),
        reason: 'no-evidence',
      );
      last = generation;
      return generation.snapshot;
    }

    final String prompt = buildPrompt(evidence, state);
    final List<ModelMessage> messages = <ModelMessage>[
      ModelMessage.system(systemPrompt),
      ModelMessage.user(prompt),
    ];
    try {
      _ParsedPortrait? latestOutcome;
      for (int attempt = 1; attempt <= maxValidationAttempts; attempt++) {
        final ModelResponse response = await client.complete(
          ModelRequest(
            messages: List<ModelMessage>.unmodifiable(messages),
            maxTokens: maxTokens,
            modelId: modelId,
          ),
        );
        final _ParsedPortrait parsed = _parseAndValidate(
          response.content,
          evidence: evidence,
          dateKey: dateKey,
        );
        latestOutcome = parsed;
        if (parsed.issues.isEmpty) {
          final PortraitSnapshot snapshot = parsed.toSnapshot(
            personaKey: personaKey,
            dateKey: dateKey,
            now: now,
          );
          final PortraitGeneration generation = PortraitGeneration(
            snapshot: snapshot,
            reason: parsed.reason,
            truncatedCells: parsed.truncatedCells,
            rejectedCells: parsed.rejectedCells,
            attempts: attempt,
          );
          last = generation;
          return generation.snapshot;
        }
        if (attempt < maxValidationAttempts) {
          messages.add(ModelMessage.assistant(response.content));
          messages.add(
            ModelMessage.user(_buildRetryPrompt(attempt, parsed.issues)),
          );
        }
      }

      final _ParsedPortrait failed = latestOutcome!;
      final String reason =
          failed.structuralCode ?? 'validation-failed:${failed.issues.first}';
      AppLogger.instance.w(
        '画像硬校验失败 attempts=$maxValidationAttempts '
        'issues=${failed.issues.length} reason=$reason',
        tag: LogTag.router,
      );
      final PortraitGeneration generation = PortraitGeneration(
        snapshot: _emptySnapshot(dateKey: dateKey, now: now),
        reason: reason,
        truncatedCells: failed.truncatedCells,
        rejectedCells: failed.rejectedCells,
        validationErrors: failed.issues,
        attempts: maxValidationAttempts,
      );
      last = generation;
      return generation.snapshot;
    } on ModelException catch (error) {
      AppLogger.instance.w(
        '画像生成失败 code=${error.code.name}',
        tag: LogTag.router,
      );
      final PortraitGeneration generation = PortraitGeneration(
        snapshot: _emptySnapshot(dateKey: dateKey, now: now),
        reason: 'model-error:${error.code.name}',
      );
      last = generation;
      return generation.snapshot;
    } catch (error) {
      AppLogger.instance.w(
        '画像生成异常 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      final PortraitGeneration generation = PortraitGeneration(
        snapshot: _emptySnapshot(dateKey: dateKey, now: now),
        reason: 'model-unexpected:${error.runtimeType}',
      );
      last = generation;
      return generation.snapshot;
    }
  }

  static String _buildRetryPrompt(int attempt, List<String> issues) {
    final StringBuffer buffer = StringBuffer()
      ..writeln('第 $attempt 次生成未通过硬校验，请不要截断或省略字段，必须修正下列全部问题后重新输出完整 JSON：');
    for (int i = 0; i < issues.length; i++) {
      buffer.writeln('${i + 1}. ${issues[i]}');
    }
    buffer.write('只输出修正后的合法 JSON 对象。');
    return buffer.toString();
  }

  /// 系统提示词（§5.4.2 / §5.4.3 的硬约束 + 反任务污染底线）。
  static const String systemPrompt =
      '你在为一个用户维护「伙伴眼中的你」的八格共享画像。只输出 JSON，不要解释。\n'
      '输出形态：{"cells":{"who":[{"text":"...","evidenceRefs":[{"kind":"episode","id":"...","revision":1}]}]}}\n'
      '八格固定：who / focus / mood / worries / values / preferences / patterns / open。\n'
      '硬约束：\n'
      '1) 每条陈述必须带 evidenceRefs，且只能从输入清单里**原样抄** kind/id/revision，不得改造、不得拼接、不得引用清单外对象。\n'
      '2) 每格最多 5 条；某格没有足够证据就留空数组，不许凑。\n'
      '3) 全文统一用第二人称「你」称呼用户，严禁用「他」「她」等第三人称指代用户（patterns 与 open 两格允许「我观察到」「我还不知道」）。\n'
      '4) 写事实不写评价，严禁任何 MBTI、INTJ/ENFP、九型人格等类型学标签；同时严禁写入单次任务分工指令（如「只写现象、归因交给电脑端」）、临时排障步骤、软件 Bug 或界面/权限抱怨，以及仅针对特定伙伴的相处约定。\n'
      '5) patterns 格每条规律必须引用至少 3 个不同日期的证据，不足 3 天不要写进 patterns。\n'
      '6) mood 与 worries 只有连续多日同向的证据才写；用户当天明确说出的情绪可例外。';

  /// 候选提示词：**逐条**给正文片段 + 对象 ID + revision + 时间 + 独立性（§3.8.3）。
  ///
  /// 只吃 [evidence] 与 [state]——调用方拿不到「上一版正文」的理由见文件头。
  static String buildPrompt(EvidenceSet evidence, L2State? state) {
    final List<Map<String, Object?>> items = <Map<String, Object?>>[];
    for (final PortraitEvidenceItem item in evidence.items) {
      items.add(<String, Object?>{
        // 原样抄的锚点：形态与正文行尾的证据标记完全一致（§5.4.3）。
        'ref': item.ref.mark,
        'kind': item.kind,
        'id': item.objectId,
        'revision': item.revision,
        'type': item.type,
        if (item.personaKey.isNotEmpty) 'persona': item.personaKey,
        'occurred_at': item.occurredAt?.toUtc().toIso8601String(),
        'independence': item.independence,
        'summary': item.summary,
        // **正文片段**：截断按句边界，并在末尾标明截断（§3.8.3）。
        'body': _snippet(item.body),
      });
    }
    final Map<String, Object?> payload = <String, Object?>{
      'task': 'propose_portrait_snapshot',
      'personaKey': evidence.personaKey,
      'cells': kPortraitCellOrder,
      'maxStatementsPerCell': kPortraitMaxStatementsPerCell,
      'l2': state?.values ?? const <String, double>{},
      'l2SampleSize': state?.sampleSize ?? 0,
      'evidence': items,
      'rules': <String>[
        'evidenceRefs 只能从上面 evidence[].ref 原样抄，不得引用清单外对象',
        '每条陈述至少一条 evidenceRefs',
        '每格最多 $kPortraitMaxStatementsPerCell 条',
        '严禁写入单次任务分工、临时排障指令、软件故障抱怨或仅针对单一伙伴的相处约定',
      ],
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// 正文片段上限（字符）。超过按句边界截断并加省略号。
  static const int snippetLimit = 240;

  static String _snippet(String body) {
    final String text = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.runes.length <= snippetLimit) return text;
    final List<int> runes = text.runes.toList(growable: false);
    int cut = snippetLimit;
    // 按句边界回退：优先在 。！？；!?; 之后切。
    for (int i = snippetLimit - 1; i >= snippetLimit ~/ 2; i--) {
      final int code = runes[i];
      if (code == 0x3002 || code == 0xFF01 || code == 0xFF1F ||
          code == 0xFF1B || code == 0x21 || code == 0x3F || code == 0x3B) {
        cut = i + 1;
        break;
      }
    }
    final String head = String.fromCharCodes(runes.take(cut));
    return '$head…（正文已截断，原文 ${runes.length} 字）';
  }

  PortraitSnapshot _emptySnapshot({
    required String dateKey,
    required DateTime now,
  }) {
    return PortraitSnapshot(
      personaKey: personaKey,
      dateKey: dateKey,
      periodStart: dateKey,
      periodEnd: dateKey,
      revision: 1,
      status: 'draft',
      updatedAt: now.toUtc().toIso8601String(),
      grid: emptyPortraitGrid(),
      evidenceRefs: const <PortraitEvidenceRef>[],
      evidenceSetHash: '',
    );
  }

  _ParsedPortrait _parseAndValidate(
    String content, {
    required EvidenceSet evidence,
    required String dateKey,
  }) {
    final Map<String, PortraitEvidenceRef> allowed =
        <String, PortraitEvidenceRef>{
      for (final PortraitEvidenceItem item in evidence.items)
        item.ref.toString(): item.ref,
    };
    final Map<String, PortraitEvidenceItem> byId =
        <String, PortraitEvidenceItem>{
      for (final PortraitEvidenceItem item in evidence.items) item.objectId: item,
    };

    String text = content.trim();
    if (text.isEmpty) {
      return _ParsedPortrait.failed(
        structuralCode: 'empty-response',
        issues: const <String>['模型返回为空，请输出完整 {"cells": {...}} JSON 对象'],
      );
    }
    if (text.startsWith('```')) {
      final int firstNewline = text.indexOf('\n');
      if (firstNewline > 0) text = text.substring(firstNewline + 1);
      final int fence = text.lastIndexOf('```');
      if (fence >= 0) text = text.substring(0, fence);
      text = text.trim();
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return _ParsedPortrait.failed(
        structuralCode: 'bad-json',
        issues: const <String>['输出不是合法 JSON，请只输出 {"cells": {...}} 对象'],
      );
    }
    if (decoded is! Map) {
      return _ParsedPortrait.failed(
        structuralCode: 'not-an-object',
        issues: const <String>['根节点必须是 JSON 对象 {"cells": {...}}'],
      );
    }
    final Object? rawCells = decoded['cells'];
    if (rawCells is! Map) {
      return _ParsedPortrait.failed(
        structuralCode: 'no-cells',
        issues: const <String>['缺少 cells 对象，必须按八格字段输出'],
      );
    }

    final PortraitGrid grid = emptyPortraitGrid();
    final List<String> truncated = <String>[];
    final List<String> rejected = <String>[];
    final List<String> issues = <String>[];
    final Set<PortraitEvidenceRef> used = <PortraitEvidenceRef>{};

    for (final Object? key in rawCells.keys) {
      if (key is! String || !kPortraitCellOrder.contains(key)) {
        issues.add(
          '存在未定义格名 "$key"，只允许 ${kPortraitCellOrder.join("/")}',
        );
      }
    }

    for (final String cell in kPortraitCellOrder) {
      final Object? rawList = rawCells[cell];
      if (rawList == null) continue;
      if (rawList is! List) {
        issues.add('[$cell] 必须输出数组');
        continue;
      }
      final List<PortraitStatement> statements = <PortraitStatement>[];
      for (int i = 0; i < rawList.length; i++) {
        final int idx = i + 1;
        final Object? rawStatement = rawList[i];
        if (rawStatement is! Map) {
          issues.add('[$cell 第$idx条] 必须是对象 {"text":..., "evidenceRefs":...}');
          continue;
        }
        final Object? rawText = rawStatement['text'];
        if (rawText is! String || rawText.trim().isEmpty) {
          issues.add('[$cell 第$idx条] text 不能为空');
          continue;
        }
        final String candidateText = rawText.trim();
        final List<PortraitEvidenceRef> refs = <PortraitEvidenceRef>[];
        final Object? rawRefs = rawStatement['evidenceRefs'];
        if (rawRefs is! List || rawRefs.isEmpty) {
          issues.add('[$cell 第$idx条] 缺少 evidenceRefs 引用数组');
          continue;
        }
        bool hasBadRef = false;
        for (final Object? rawRef in rawRefs) {
          final PortraitEvidenceRef? ref = PortraitEvidenceRef.tryParse(rawRef);
          if (ref == null || !allowed.containsKey(ref.toString())) {
            hasBadRef = true;
            issues.add(
              '[$cell 第$idx条] 引用 "$rawRef" 不在输入 evidence 清单内，请原样引用',
            );
            continue;
          }
          refs.add(ref);
        }
        if (hasBadRef || refs.isEmpty) continue;

        if (_containsForbiddenLabelOrThirdPerson(candidateText)) {
          if (!rejected.contains(cell)) rejected.add(cell);
          issues.add(
            '[$cell 第$idx条] 禁用第三人称代词（他/她）、MBTI/性格标签，或把用户当作自称；请改用第二人称「你」',
          );
          continue;
        }
        if (cell == 'patterns' &&
            _distinctDateCount(refs, byId) < kPortraitPatternsMinDays) {
          if (!rejected.contains(cell)) rejected.add(cell);
          issues.add(
            '[$cell 第$idx条] patterns 规律必须至少引用 $kPortraitPatternsMinDays 个不同日期的证据',
          );
          continue;
        }
        final PortraitStatement stmt = PortraitStatement(
          text: candidateText,
          evidenceRefs: refs,
        );
        if ((cell == 'mood' || cell == 'worries') &&
            !_hasConsecutiveSupport(stmt, byId, cell) &&
            !_hasSameDayExplicitEmotion(stmt, byId, dateKey)) {
          if (!rejected.contains(cell)) rejected.add(cell);
          issues.add(
            '[$cell 第$idx条] $cell 仅允许连续多日同向证据或当天明确情绪原文，证据不足请删去该条',
          );
          continue;
        }
        statements.add(stmt);
        used.addAll(refs);
      }
      grid[cell] = statements;
    }

    final PortraitValidationResult budgetCheck = PortraitBody.validateGrid(grid);
    for (final String cell in budgetCheck.truncatedCells) {
      if (!truncated.contains(cell)) truncated.add(cell);
    }
    for (final PortraitValidationIssue issue in budgetCheck.issues) {
      issues.add(issue.format());
    }

    if (issues.isNotEmpty) {
      return _ParsedPortrait(
        grid: emptyPortraitGrid(),
        refs: const <PortraitEvidenceRef>[],
        hash: '',
        reason: 'validation-failed:${issues.first}',
        truncatedCells: truncated,
        rejectedCells: rejected,
        issues: List<String>.unmodifiable(issues),
      );
    }

    final bool allEmpty =
        kPortraitCellOrder.every((String c) => grid[c]!.isEmpty);
    final List<PortraitEvidenceRef> refs = allEmpty
        ? const <PortraitEvidenceRef>[]
        : used.toList(growable: false);
    return _ParsedPortrait(
      grid: grid,
      refs: refs,
      hash: allEmpty ? '' : PortraitEvidenceSetHash.of(refs),
      reason: allEmpty ? 'empty-grid' : 'generated',
      truncatedCells: truncated,
      rejectedCells: rejected,
    );
  }

  /// 连续 N 天：引用到的证据里存在一段长度 ≥ N 的连续日期，且结尾是最新一天。
  bool _hasConsecutiveSupport(
    PortraitStatement statement,
    Map<String, PortraitEvidenceItem> byId,
    String cell,
  ) {
    final List<DateTime> days = <DateTime>[];
    for (final PortraitEvidenceRef ref in statement.evidenceRefs) {
      final PortraitEvidenceItem? item = byId[ref.id];
      final DateTime? at = item?.occurredAt;
      if (at == null) continue;
      final DateTime day = portraitLogicalDay(
        at,
        boundaryHour: effectiveLogicalDayBoundaryHour,
      );
      if (!days.contains(day)) days.add(day);
    }
    if (days.length < config.consecutiveDaysForMood) return false;
    days.sort();
    int run = 1;
    for (int i = 1; i < days.length; i++) {
      if (days[i].difference(days[i - 1]).inDays == 1) {
        run += 1;
      } else {
        run = 1;
      }
      if (run >= config.consecutiveDaysForMood) return true;
    }
    return run >= config.consecutiveDaysForMood;
  }

  /// 例外：用户当天明确说出的情绪（含明确时间限定词 + 同日直接证据）。
  bool _hasSameDayExplicitEmotion(
    PortraitStatement statement,
    Map<String, PortraitEvidenceItem> byId,
    String dateKey,
  ) {
    const List<String> qualifiers = <String>[
      '今天',
      '刚刚',
      '现在',
      '此刻',
      '今晚',
      '今天下午',
    ];
    if (!qualifiers.any(statement.text.contains)) return false;
    for (final PortraitEvidenceRef ref in statement.evidenceRefs) {
      final PortraitEvidenceItem? item = byId[ref.id];
      if (item == null) return false;
      final DateTime? at = item.occurredAt;
      if (at == null) continue;
      if (portraitDateKey(
            portraitLogicalDay(
              at,
              boundaryHour: effectiveLogicalDayBoundaryHour,
            ),
          ) !=
          dateKey) {
        return false;
      }
      // 「用户自己说的话」：证据正文里出现第一人称。
      if (!item.body.contains('我')) return false;
    }
    return statement.evidenceRefs.isNotEmpty;
  }

  static const int kPortraitPatternsMinDays = 3;

  static final RegExp _typologyTagPattern = RegExp(
    r'\b(?:[IE][NS][FT][JP](?:-[AT])?|MBTI)\b|九型人格|\b[1-9]号人格\b',
    caseSensitive: false,
  );

  /// 常见非指代用户的含「他/她」词汇（如「其他」「他人」「她们公司」「吉他」等），
  /// 校验前先剥离，避免把正常中文词组误杀为第三人称指代用户。
  static final RegExp _safeThirdPersonLexicalCompounds = RegExp(
    r'其他|他人|他方|他处|他日|他乡|他国|他山|他律|他杀|他用|他物|他项|利他|排他|无他|吉他|维他'
    r'|[他她]们?(?:公司|团队|部门|小组|组里|家里|家|那边|学校|店里|店|同事|朋友|家人|客户|老板|老师|同学)'
    r'|[他她][俩倆]',
  );

  /// 句子已使用第二人称「你」称呼用户时，介词/动词引导的第三方宾语（「和他」「帮她」等）
  /// 指代他人而非用户本人。
  static final RegExp _thirdPartyObjectWithSecondPerson = RegExp(
    r'(?:和|与|跟|同|向|对|给|帮|替|找|约|陪|等|问|告诉|提醒|支持|理解|照顾|陪伴|合作|沟通)[他她]',
  );

  static final RegExp _thirdPersonUserPronoun = RegExp(r'[他她]');

  /// 「把用户当作自称」：写成「用户我」「用户自己我」「用户本人咱」这类形态。
  ///
  /// 它与第三人称代词是两个不同的毛病：后者是**以第三人称称呼用户**，
  /// 前者是把「用户」当成说话人自己（既替用户说话，又混了人称）。两种都
  /// 必须打回，所以判据取或——取与会让「他在杭州做后端。」漏判（契约 `05`
  /// §5.4.2 严禁用他/她指代用户）。
  static final RegExp _userAsSelfPattern = RegExp(r'用户(?:自己|本人)?(?:我|咱)');

  static bool _containsThirdPersonUserReference(String text) {
    String sanitized = text.replaceAll(_safeThirdPersonLexicalCompounds, '');
    if (sanitized.contains('你')) {
      sanitized = sanitized.replaceAll(_thirdPartyObjectWithSecondPerson, '');
    }
    return _thirdPersonUserPronoun.hasMatch(sanitized);
  }

  static bool _containsForbiddenLabelOrThirdPerson(String text) =>
      _typologyTagPattern.hasMatch(text) ||
      _containsThirdPersonUserReference(text) ||
      _userAsSelfPattern.hasMatch(text);

  int _distinctDateCount(
    List<PortraitEvidenceRef> refs,
    Map<String, PortraitEvidenceItem> byId,
  ) {
    final Set<String> days = <String>{};
    for (final PortraitEvidenceRef ref in refs) {
      final DateTime? at = byId[ref.id]?.occurredAt;
      if (at == null) continue;
      days.add(
        portraitDateKey(
          portraitLogicalDay(at, boundaryHour: effectiveLogicalDayBoundaryHour),
        ),
      );
    }
    return days.length;
  }
}

/// 解析后的中间态。
class _ParsedPortrait {
  const _ParsedPortrait({
    required this.grid,
    required this.refs,
    required this.hash,
    required this.reason,
    required this.truncatedCells,
    required this.rejectedCells,
    this.issues = const <String>[],
    this.structuralCode,
  });

  factory _ParsedPortrait.failed({
    required String structuralCode,
    required List<String> issues,
  }) => _ParsedPortrait(
    grid: emptyPortraitGrid(),
    refs: const <PortraitEvidenceRef>[],
    hash: '',
    reason: structuralCode,
    truncatedCells: const <String>[],
    rejectedCells: const <String>[],
    issues: issues,
    structuralCode: structuralCode,
  );

  final PortraitGrid grid;
  final List<PortraitEvidenceRef> refs;
  final String hash;
  final String reason;
  final List<String> truncatedCells;
  final List<String> rejectedCells;
  final List<String> issues;
  final String? structuralCode;

  PortraitSnapshot toSnapshot({
    required String personaKey,
    required String dateKey,
    required DateTime now,
  }) {
    final bool empty = kPortraitCellOrder.every(
      (String cell) => grid[cell]!.isEmpty,
    );
    return PortraitSnapshot(
      personaKey: personaKey,
      dateKey: dateKey,
      periodStart: dateKey,
      periodEnd: dateKey,
      revision: 1,
      status: empty ? 'draft' : 'active',
      updatedAt: now.toUtc().toIso8601String(),
      grid: grid,
      evidenceRefs: empty ? const <PortraitEvidenceRef>[] : refs,
      evidenceSetHash: empty ? '' : hash,
    );
  }
}

