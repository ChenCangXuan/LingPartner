/// 只读查看 Codex 会话的活动记录或本机已核实可读的对话正文。
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_message_bubble.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import 'desktop_execution_runtime.dart';
import 'desktop_local_conversation_contract.dart';
import 'execution_view_contract.dart';

/// 打开一条 Codex 会话的只读弹窗。
///
/// 未提供 [readLocalCodexConversation] 时只展示活动概览；提供时按会话读取
/// 本人消息与助手可见回复，不改动原会话，也不写入通用时间线。
Future<void> showCodexConversationReader(
  BuildContext context, {
  required DesktopExecutionRuntime runtime,
  required String threadId,
  required String threadTitle,
  DesktopLocalConversationReader? readLocalCodexConversation,
}) {
  final readable = readLocalCodexConversation != null;
  return AppCenterDialog.showWithTitle<void>(
    context,
    title: readable ? '对话' : '活动记录',
    subtitle: threadTitle,
    maxHeightFraction: AppCenterDialog.heightTall,
    child: CodexConversationReader(
      runtime: runtime,
      threadId: threadId,
      readLocalCodexConversation: readLocalCodexConversation,
    ),
  );
}

/// 活动记录与可见对话共用的只读容器。
class CodexConversationReader extends StatelessWidget {
  const CodexConversationReader({
    super.key,
    required this.runtime,
    required this.threadId,
    this.readLocalCodexConversation,
  });

  final DesktopExecutionRuntime runtime;
  final String threadId;
  final DesktopLocalConversationReader? readLocalCodexConversation;

  @override
  Widget build(BuildContext context) {
    final reader = readLocalCodexConversation;
    if (reader != null) {
      return _LocalConversationReader(reader: reader, threadId: threadId);
    }
    return _ActivityRecordReader(runtime: runtime, threadId: threadId);
  }
}

final class _ActivityRecordReader extends StatefulWidget {
  const _ActivityRecordReader({required this.runtime, required this.threadId});

  final DesktopExecutionRuntime runtime;
  final String threadId;

  @override
  State<_ActivityRecordReader> createState() => _ActivityRecordReaderState();
}

final class _ActivityRecordReaderState extends State<_ActivityRecordReader> {
  final List<ExecutionHistoryPage> _pages = <ExecutionHistoryPage>[];
  String? _nextCursor;
  String? _issue;
  String? _moreIssue;
  bool _hasMore = false;
  bool _loading = true;
  bool _loadingMore = false;

  @override
  void initState() {
    super.initState();
    _loadInitial();
  }

  Future<void> _loadInitial() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _issue = null;
      _moreIssue = null;
      _pages.clear();
      _nextCursor = null;
      _hasMore = false;
    });
    ExecutionHistoryPage page;
    try {
      page = await widget.runtime.readCodexTurns(widget.threadId);
    } on Object {
      page = ExecutionHistoryPage.unavailable('unavailable');
    }
    if (!mounted) return;
    if (!_readable(page)) {
      setState(() {
        _loading = false;
        _issue = page.issue ?? 'unavailable';
      });
      return;
    }
    setState(() {
      _loading = false;
      _issue = null;
      _pages.add(page);
      _hasMore = page.hasMore && _hasCursor(page.nextCursor);
      _nextCursor = page.nextCursor;
    });
  }

  Future<void> _loadMore() async {
    final cursor = _nextCursor;
    if (_loadingMore || !_hasMore || cursor == null) return;
    setState(() {
      _loadingMore = true;
      _moreIssue = null;
    });
    ExecutionHistoryPage page;
    try {
      page = await widget.runtime.readCodexTurns(
        widget.threadId,
        cursor: cursor,
      );
    } on Object {
      page = ExecutionHistoryPage.unavailable('unavailable');
    }
    if (!mounted) return;
    if (!_readable(page)) {
      setState(() {
        _loadingMore = false;
        _moreIssue = page.issue ?? 'unavailable';
      });
      return;
    }
    setState(() {
      _loadingMore = false;
      _pages.insert(0, page);
      _hasMore = page.hasMore && _hasCursor(page.nextCursor);
      _nextCursor = page.nextCursor;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const LinearProgressIndicator(),
            const SizedBox(height: AppSpacing.md),
            Text(
              '正在读取活动记录…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    if (_issue case final issue?) {
      return _ReaderUnavailableView(
        keyPrefix: 'desktop.execution.codex.activity',
        message: _activityUnavailableCopy(issue),
        onRetry: _loadInitial,
      );
    }
    final items = <TimelineItem>[for (final page in _pages) ...page.items];
    final groups = _groupTurns(items);
    if (groups.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
        child: Text(
          '这段会话还没有可显示的活动记录。',
          key: const ValueKey<String>('desktop.execution.codex.activity.empty'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }
    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '这里只显示可安全阅读的活动概览，不含消息正文。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          if (_hasMore) ...<Widget>[
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                key: const ValueKey<String>(
                  'desktop.execution.codex.activity.more',
                ),
                variant: AppButtonVariant.secondary,
                label: '上一页',
                loading: _loadingMore,
                loadingLabel: '正在读取上一页',
                onPressed: _loadingMore ? null : _loadMore,
              ),
            ),
            if (_moreIssue case final issue?) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              Text(
                _activityEarlierUnavailableCopy(issue),
                key: const ValueKey<String>(
                  'desktop.execution.codex.activity.moreUnavailable',
                ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
          ],
          for (var index = 0; index < groups.length; index++) ...<Widget>[
            _ConversationTurnCard(group: groups[index]),
            if (index != groups.length - 1)
              const SizedBox(height: AppSpacing.lg),
          ],
        ],
      ),
    );
  }
}

final class _LocalConversationReader extends StatefulWidget {
  const _LocalConversationReader({
    required this.reader,
    required this.threadId,
  });

  final DesktopLocalConversationReader reader;
  final String threadId;

  @override
  State<_LocalConversationReader> createState() =>
      _LocalConversationReaderState();
}

final class _LocalConversationReaderState
    extends State<_LocalConversationReader> {
  final List<DesktopLocalConversationPage> _pages =
      <DesktopLocalConversationPage>[];
  String? _earlierCursor;
  DesktopLocalConversationIssue? _issue;
  DesktopLocalConversationIssue? _earlierIssue;
  bool _loading = true;
  bool _loadingEarlier = false;

  @override
  void initState() {
    super.initState();
    _loadInitial();
  }

  Future<void> _loadInitial() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _issue = null;
      _earlierIssue = null;
      _pages.clear();
      _earlierCursor = null;
    });
    DesktopLocalConversationPage page;
    try {
      page = await widget.reader(widget.threadId);
    } on Object {
      page = DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.unavailable,
      );
    }
    if (!mounted) return;
    if (!page.isAvailable) {
      setState(() {
        _loading = false;
        _issue = page.issue ?? DesktopLocalConversationIssue.unavailable;
      });
      return;
    }
    setState(() {
      _loading = false;
      _issue = null;
      _pages.add(page);
      _earlierCursor = page.hasEarlier ? page.earlierCursor : null;
    });
  }

  Future<void> _loadEarlier() async {
    final cursor = _earlierCursor;
    if (_loadingEarlier || cursor == null || !_hasCursor(cursor)) return;
    setState(() {
      _loadingEarlier = true;
      _earlierIssue = null;
    });
    DesktopLocalConversationPage page;
    try {
      page = await widget.reader(widget.threadId, cursor: cursor);
    } on Object {
      page = DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.unavailable,
      );
    }
    if (!mounted) return;
    if (!page.isAvailable) {
      setState(() {
        _loadingEarlier = false;
        _earlierIssue = page.issue ?? DesktopLocalConversationIssue.unavailable;
      });
      return;
    }
    setState(() {
      _loadingEarlier = false;
      _pages.insert(0, page);
      final nextCursor = page.earlierCursor;
      _earlierCursor = page.hasEarlier && nextCursor != cursor
          ? nextCursor
          : null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const LinearProgressIndicator(),
            const SizedBox(height: AppSpacing.md),
            Text(
              '正在读取对话…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    if (_issue case final issue?) {
      return _ReaderUnavailableView(
        keyPrefix: 'desktop.execution.codex.conversation',
        message: _localConversationUnavailableCopy(issue),
        onRetry: _loadInitial,
      );
    }
    final messages = <DesktopLocalConversationMessage>[
      for (final page in _pages)
        for (final message in page.messages)
          if (message.text.trim().isNotEmpty) message,
    ];
    final hasEarlier = _hasCursor(_earlierCursor);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(
          '仅在本机只读，只显示你发送的消息和助手的可见回复。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        if (hasEarlier) ...<Widget>[
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              key: const ValueKey<String>(
                'desktop.execution.codex.conversation.previous',
              ),
              variant: AppButtonVariant.secondary,
              label: '上一页',
              loading: _loadingEarlier,
              loadingLabel: '正在读取上一页',
              onPressed: _loadingEarlier ? null : _loadEarlier,
            ),
          ),
          if (_earlierIssue case final issue?) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            Text(
              _localEarlierUnavailableCopy(issue),
              key: const ValueKey<String>(
                'desktop.execution.codex.conversation.previousUnavailable',
              ),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.lg),
        ],
        if (messages.isEmpty)
          Text(
            '这段对话还没有可显示的正文。',
            key: const ValueKey<String>(
              'desktop.execution.codex.conversation.empty',
            ),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else
          LayoutBuilder(
            builder: (context, bounds) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var index = 0; index < messages.length; index++) ...[
                  if (index > 0) const SizedBox(height: AppSpacing.md),
                  PartnerMessageBubble(
                    key: ValueKey<String>(
                      'desktop.execution.codex.conversation.message.$index',
                    ),
                    message: PartnerMessage(
                      text: messages[index].text,
                      fromPartner:
                          messages[index].role ==
                          DesktopLocalConversationRole.assistant,
                    ),
                    loadedPack: null,
                    labels: null,
                    screenWidth: bounds.maxWidth,
                    onConfirmCard: (_) {},
                    onCancelCard: (_) {},
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

final class _ReaderUnavailableView extends StatelessWidget {
  const _ReaderUnavailableView({
    required this.keyPrefix,
    required this.message,
    required this.onRetry,
  });

  final String keyPrefix;
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            message,
            key: ValueKey<String>('$keyPrefix.unavailable'),
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: AppSpacing.md),
          AppButton(
            key: ValueKey<String>('$keyPrefix.retry'),
            variant: AppButtonVariant.secondary,
            label: '重新读取',
            onPressed: onRetry,
          ),
        ],
      ),
    );
  }
}

final class _ConversationTurnCard extends StatelessWidget {
  const _ConversationTurnCard({required this.group});

  final _TurnGroup group;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(_turnHeading(group), style: theme.textTheme.titleMedium),
            const SizedBox(height: AppSpacing.sm),
            if (group.entries.isEmpty)
              Text(
                '这一轮没有可显示的记录。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              )
            else
              for (var index = 0; index < group.entries.length; index++) ...[
                if (index > 0) const Divider(height: AppSpacing.xl),
                _ConversationEntry(item: group.entries[index]),
              ],
          ],
        ),
      ),
    );
  }
}

final class _ConversationEntry extends StatelessWidget {
  const _ConversationEntry({required this.item});

  final TimelineItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final copy = _entryCopy(item);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: AppSpacing.space16 + AppSpacing.sm,
          child: Text(
            copy.speaker,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(child: Text(copy.text, style: theme.textTheme.bodyMedium)),
      ],
    );
  }
}

final class _TurnGroup {
  _TurnGroup({required this.header, required this.number});

  final TimelineItem? header;
  final int? number;
  final List<TimelineItem> entries = <TimelineItem>[];
}

List<_TurnGroup> _groupTurns(List<TimelineItem> items) {
  final groups = <_TurnGroup>[];
  _TurnGroup? current;
  var turnNumber = 0;
  for (final item in items) {
    if (item.kind == TimelineKind.turn) {
      turnNumber++;
      current = _TurnGroup(header: item, number: turnNumber);
      groups.add(current);
      continue;
    }
    if (current == null) {
      current = _TurnGroup(header: null, number: null);
      groups.add(current);
    }
    current.entries.add(item);
  }
  return groups;
}

String _turnHeading(_TurnGroup group) {
  final header = group.header;
  final number = group.number;
  if (header == null || number == null) return '活动记录';
  final status =
      _safeSummary(header.safeSummary) ?? _turnStatusLabel(header.status);
  return '第 $number 轮 · $status';
}

({String speaker, String text}) _entryCopy(TimelineItem item) {
  final summary = _safeSummary(item.safeSummary);
  return switch (item.kind) {
    TimelineKind.userMessage => (speaker: '你', text: summary ?? '发送了一条消息'),
    TimelineKind.assistantMessage => (
      speaker: '执行工具',
      text: summary ?? '回复了一条消息',
    ),
    TimelineKind.reasoning => (speaker: '执行工具', text: summary ?? '记录了处理过程'),
    TimelineKind.plan => (speaker: '执行工具', text: summary ?? '更新了计划'),
    TimelineKind.toolCall => (speaker: '执行工具', text: summary ?? '执行了工具操作'),
    TimelineKind.approval => (speaker: '执行工具', text: summary ?? '处理了一项确认'),
    TimelineKind.question => (speaker: '执行工具', text: summary ?? '提出过一个问题'),
    TimelineKind.artifact => (speaker: '执行工具', text: summary ?? '生成了一项结果'),
    TimelineKind.diff => (speaker: '执行工具', text: summary ?? '修改了文件'),
    TimelineKind.status => (speaker: '状态', text: summary ?? '已更新'),
    TimelineKind.turn => (speaker: '对话', text: summary ?? '一轮对话'),
    TimelineKind.unknown => (speaker: '记录', text: summary ?? '其他活动'),
  };
}

String _turnStatusLabel(TimelineStatus status) => switch (status) {
  TimelineStatus.idle => '会话空闲',
  TimelineStatus.active ||
  TimelineStatus.streaming ||
  TimelineStatus.pending ||
  TimelineStatus.running => '正在执行',
  TimelineStatus.awaitingApproval || TimelineStatus.awaitingInput => '等待处理',
  TimelineStatus.completed || TimelineStatus.succeeded => '本轮已完成',
  TimelineStatus.failed => '本轮未完成',
  TimelineStatus.rejected => '本轮未获允许',
  TimelineStatus.cancelled || TimelineStatus.interrupted => '本轮已停止',
  TimelineStatus.updated => '状态已更新',
  TimelineStatus.unknown => '状态尚未核清',
};

String? _safeSummary(String? raw) {
  final value = raw?.trim();
  return value == null || value.isEmpty ? null : value;
}

bool _readable(ExecutionHistoryPage page) =>
    page.isAvailable && page.issue == null;

bool _hasCursor(String? cursor) => cursor != null && cursor.trim().isNotEmpty;

String _activityUnavailableCopy(String issue) => switch (issue) {
  'unauthorized-thread' ||
  'unauthorized' ||
  'authorization-revoked' => '当前没有查看这段活动记录的权限。可以回到原来的工具查看。',
  'capability-unavailable' ||
  'unsupported-protocol' => '当前工具不支持在这里查看活动记录。请回到原来的工具查看。',
  'generation-changed' => '连接状态发生了变化，暂时无法读取活动记录。可以稍后重试，或回到原来的工具查看。',
  'runtime-closed' ||
  'source-unavailable' ||
  'unavailable' ||
  'disconnected' ||
  'request-timeout' ||
  'closed' => '暂时无法读取活动记录，可能连接已经断开。可以稍后重试，或回到原来的工具查看。',
  _ => '暂时无法读取活动记录。可以稍后重试，或回到原来的工具查看。',
};

String _activityEarlierUnavailableCopy(String issue) =>
    issue == 'unauthorized-thread' || issue == 'unauthorized'
    ? '当前没有查看更早活动记录的权限。'
    : '暂时无法读取更早的活动记录。可以稍后重试，或回到原来的工具查看。';

String _localConversationUnavailableCopy(
  DesktopLocalConversationIssue issue,
) => switch (issue) {
  DesktopLocalConversationIssue.unauthorized => '当前没有在本机查看这段对话的权限。可以回到原来的工具查看。',
  DesktopLocalConversationIssue.unsupported => '当前工具不支持在本机查看这段对话。可以回到原来的工具查看。',
  DesktopLocalConversationIssue.changed =>
    '本机会话状态发生了变化，暂时无法读取。可以稍后重试，或回到原来的工具查看。',
  DesktopLocalConversationIssue.unavailable =>
    '暂时无法在本机读取这段对话，可能连接已经断开。可以稍后重试，或回到原来的工具查看。',
};

String _localEarlierUnavailableCopy(DesktopLocalConversationIssue issue) =>
    issue == DesktopLocalConversationIssue.unauthorized
    ? '当前没有在本机查看上一页的权限。'
    : '暂时无法读取上一页。可以稍后重试，或回到原来的工具查看。';
