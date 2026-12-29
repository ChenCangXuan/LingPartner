part of 'settings_models_page.dart';

/// 界面上的三个用量归属组。
///
/// 底表按六个 caller 精确记账（`TokenUsageCaller.all`），界面只做**展示归并**：
/// 把「伙伴对话」「手机干活」单列，其余后台链路合并成一组——用户关心的是
/// 「我的钱花在哪类事上」，不是六个技术名。
enum UsageGroup {
  partnerChat('partner_chat', '伙伴对话'),
  phoneWorker('phone_worker', '手机干活'),
  background('background', '后台整理');

  const UsageGroup(this.key, this.label);

  final String key;
  final String label;

  /// caller 到展示组的映射。未知 caller 归「后台整理」，不丢账。
  static UsageGroup of(String caller) {
    switch (caller) {
      case TokenUsageCaller.routerChat:
        return UsageGroup.partnerChat;
      case TokenUsageCaller.phoneWorker:
        return UsageGroup.phoneWorker;
      default:
        return UsageGroup.background;
    }
  }
}

/// 一次读数的快照（只读、纯值）。
class _UsageSummary {
  const _UsageSummary({
    required this.todayPromptTokens,
    required this.todayCachedTokens,
    required this.todayCompletionTokens,
    required this.todayRequestCount,
    required this.todayUnreportedCount,
    required this.days,
    required this.byGroup,
    required this.callsByGroup,
    required this.unreportedByGroup,
  });

  factory _UsageSummary.build({
    required List<TokenUsageDayTotal> daily,
    required List<TokenUsageByCaller> byCaller,
    required DateTime today,
  }) {
    final String todayKey = _dayKeyOfStatic(today);
    int prompt = 0;
    int cached = 0;
    int completion = 0;
    int todayRequests = 0;
    int todayUnreported = 0;
    for (final TokenUsageDayTotal day in daily) {
      if (day.dayKey != todayKey) continue;
      prompt += day.promptTokens;
      cached += day.cachedTokens;
      completion += day.completionTokens;
      todayRequests += day.requestCount;
      todayUnreported += day.unreportedCount;
    }
    final Map<UsageGroup, int> tokens = <UsageGroup, int>{
      for (final UsageGroup group in UsageGroup.values) group: 0,
    };
    final Map<UsageGroup, int> calls = <UsageGroup, int>{
      for (final UsageGroup group in UsageGroup.values) group: 0,
    };
    final Map<UsageGroup, int> unreported = <UsageGroup, int>{
      for (final UsageGroup group in UsageGroup.values) group: 0,
    };
    for (final TokenUsageByCaller row in byCaller) {
      final UsageGroup group = UsageGroup.of(row.caller);
      tokens[group] = (tokens[group] ?? 0) + row.totalTokens;
      calls[group] = (calls[group] ?? 0) + row.requestCount;
      unreported[group] = (unreported[group] ?? 0) + row.unreportedCount;
    }
    return _UsageSummary(
      todayPromptTokens: prompt,
      todayCachedTokens: cached,
      todayCompletionTokens: completion,
      todayRequestCount: todayRequests,
      todayUnreportedCount: todayUnreported,
      days: daily,
      byGroup: tokens,
      callsByGroup: calls,
      unreportedByGroup: unreported,
    );
  }

  final int todayPromptTokens;
  final int todayCachedTokens;
  final int todayCompletionTokens;
  final int todayRequestCount;
  final int todayUnreportedCount;

  /// 近 14 天里**有记录**的日子（按日升序，界面倒序展示）。
  final List<TokenUsageDayTotal> days;
  final Map<UsageGroup, int> byGroup;
  final Map<UsageGroup, int> callsByGroup;
  final Map<UsageGroup, int> unreportedByGroup;

  String get todayPromptText => _usageReadingText(
    todayPromptTokens,
    requestCount: todayRequestCount,
    unreportedCount: todayUnreportedCount,
  );

  String get todayCachedText => _usageReadingText(
    todayCachedTokens,
    requestCount: todayRequestCount,
    unreportedCount: todayUnreportedCount,
  );

  String get todayCompletionText => _usageReadingText(
    todayCompletionTokens,
    requestCount: todayRequestCount,
    unreportedCount: todayUnreportedCount,
  );

  String groupUsageText(UsageGroup group) {
    final int calls = callsByGroup[group] ?? 0;
    return '${_usageReadingText(byGroup[group] ?? 0, requestCount: calls, unreportedCount: unreportedByGroup[group] ?? 0)} · $calls 次';
  }

  String dayUsageText(TokenUsageDayTotal day) =>
      '${_usageReadingText(day.totalTokens, requestCount: day.requestCount, unreportedCount: day.unreportedCount)} · ${day.requestCount} 次';

  /// 一行记录都没有：界面据此说「还没有用量记录」，不画一排 0。
  bool get isEmpty => days.isEmpty && byGroup.values.every((int v) => v == 0);
}

String _dayKeyOfStatic(DateTime local) {
  final String y = local.year.toString().padLeft(4, '0');
  final String m = local.month.toString().padLeft(2, '0');
  final String d = local.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

String _usageReadingText(
  int value, {
  required int requestCount,
  required int unreportedCount,
}) {
  if (requestCount <= 0 || unreportedCount <= 0) {
    return _formatTokens(value);
  }
  if (value == 0 && unreportedCount >= requestCount) return '未报告';
  return '至少 ${_formatTokens(value)}';
}

/// 把 Token 数写成「1.2k」这种一眼可读的量级。
///
/// 只用于展示，不参与任何判断——展示值永远不能反推成预算或限额。
String _formatTokens(int value) {
  if (value < 1000) return value.toString();
  if (value < 1000000) {
    final String text = (value / 1000).toStringAsFixed(1);
    final String trimmed = text.endsWith('.0')
        ? text.substring(0, text.length - 2)
        : text;
    return '${trimmed}k';
  }
  final String text = (value / 1000000).toStringAsFixed(2);
  final String trimmed = text.endsWith('00')
      ? text.substring(0, text.length - 3)
      : text;
  return '${trimmed}M';
}

/// 只读用量卡。
///
/// 三条硬规矩（WO-P2 §四.3、设计 §1.3.4）：
/// 1. 只读：没有任何开关、没有限额输入、没有熔断入口；
/// 2. 空库不画假数据：一行记录都没有时只说「还没有用量记录」，不摆一排 0；
/// 3. 分组只做展示归并：底表按六个 caller 记，界面收成三组。
class _ModelUsageSection extends StatelessWidget {
  const _ModelUsageSection(this.summary);
  final _UsageSummary summary;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = context.tokenColors;
    final TextStyle labelStyle = PartnerTypography.cardTitle(
      tokens,
      size: PartnerTypography.bodyMedium,
    );
    final TextStyle? valueStyle = theme.textTheme.bodySmall?.copyWith(
      color: tokens.textSecondary,
    );
    final TextStyle monoValueStyle = PartnerTypography.monoNum(
      tokens.textSecondary,
      size: PartnerTypography.bodySmall,
      weight: FontWeight.w400,
    );
    return SettingsCard(
      key: const ValueKey<String>('settings.usage.card'),
      title: '用量统计',
      footnote: '只统计这台设备上的模型调用量，留在本机、不上传，也不拦调用。',
      rows: <Widget>[
        if (summary.isEmpty)
          SettingsInfoRow(
            key: const ValueKey<String>('settings.usage.empty'),
            label: '还没有用量记录',
            value: '聊一句就有',
          )
        else ...<Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('今日总计', style: labelStyle),
                const SizedBox(height: AppSpacing.sm),
                Row(
                  key: const ValueKey<String>('settings.usage.today'),
                  children: <Widget>[
                    _usageFigure(
                      context,
                      label: '输入',
                      value: summary.todayPromptText,
                      figureKey: const ValueKey<String>(
                        'settings.usage.today.prompt',
                      ),
                    ),
                    _usageFigure(
                      context,
                      label: '缓存命中',
                      value: summary.todayCachedText,
                      figureKey: const ValueKey<String>(
                        'settings.usage.today.cached',
                      ),
                    ),
                    _usageFigure(
                      context,
                      label: '输出',
                      value: summary.todayCompletionText,
                      figureKey: const ValueKey<String>(
                        'settings.usage.today.completion',
                      ),
                    ),
                  ],
                ),
                if (summary.todayUnreportedCount > 0)
                  Text(
                    formatTokenUsageSummary(
                      totalTokens:
                          summary.todayPromptTokens +
                          summary.todayCompletionTokens,
                      requestCount: summary.todayRequestCount,
                      unreportedCount: summary.todayUnreportedCount,
                    ),
                    key: const ValueKey<String>('settings.usage.today.summary'),
                    style: valueStyle,
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('按模块分摊（近 14 天）', style: labelStyle),
                const SizedBox(height: AppSpacing.sm),
                for (final UsageGroup group in UsageGroup.values)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                    child: SettingsPair(
                      key: ValueKey<String>(
                        'settings.usage.group.${group.key}',
                      ),
                      label: Text(group.label, style: valueStyle),
                      reading: Text(
                        _usageGroupText(summary, group),
                        style: monoValueStyle,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('每日明细', style: labelStyle),
                const SizedBox(height: AppSpacing.sm),
                if (summary.days.isEmpty)
                  Text('这 14 天没有记录', style: valueStyle)
                else
                  for (final TokenUsageDayTotal day in summary.days.reversed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.half),
                      child: SettingsPair(
                        key: ValueKey<String>(
                          'settings.usage.day.${day.dayKey}',
                        ),
                        label: Text(day.dayKey, style: monoValueStyle),
                        reading: Text(
                          _usageDayText(summary, day),
                          style: monoValueStyle,
                        ),
                      ),
                    ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  String _usageGroupText(_UsageSummary s, UsageGroup g) =>
      (s.unreportedByGroup[g] ?? 0) <= 0
      ? s.groupUsageText(g)
      : '${formatTokenUsageSummary(totalTokens: s.byGroup[g] ?? 0, requestCount: s.callsByGroup[g] ?? 0, unreportedCount: s.unreportedByGroup[g] ?? 0)} · ${s.callsByGroup[g] ?? 0} 次';

  String _usageDayText(_UsageSummary s, TokenUsageDayTotal d) => d.hasUnreported
      ? '${d.tokenSummaryText()} · ${d.requestCount} 次'
      : s.dayUsageText(d);

  Widget _usageFigure(
    BuildContext context, {
    required String label,
    required String value,
    required Key figureKey,
  }) {
    final ThemeData theme = Theme.of(context);
    final PartnerTokenColors tokens = context.tokenColors;
    return Expanded(
      key: figureKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            value,
            style: PartnerTypography.monoNum(
              tokens.textPrimary,
              size: PartnerTypography.titleMedium,
              weight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: AppSpacing.half),
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
