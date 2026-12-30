import 'dart:async';

import 'package:flutter/material.dart';

import '../core/theme/app_icons.dart';
import '../features/remote_workbench/office_tool_manager.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_input.dart';
import 'desktop_detail_frame.dart';
import '../widgets/common/app_button.dart';
import 'executors/desktop_codex_thread_contract.dart';
import 'executors/desktop_execution_action_panel.dart';
import 'executors/desktop_execution_codex_conversation_reader.dart';
import 'executors/desktop_execution_codex_thread_summary.dart';
import 'executors/desktop_execution_runtime.dart';
import 'executors/desktop_local_conversation_contract.dart';
import 'executors/execution_view_contract.dart';

part 'desktop_execution_provider.dart';

typedef DesktopLocalResume = ({
  bool Function(String threadId) available,
  Future<void> Function(BuildContext context, String threadId) review,
});

final class DesktopExecutionPage extends StatefulWidget {
  const DesktopExecutionPage({
    super.key,
    required this.runtime,
    required this.onBack,
    this.ready,
    this.officeRequest,
    this.codexThreadFactsOf,
    this.onAuthorizeCodexThread,
    this.localResume,
    this.readLocalCodexConversation,
  });

  final DesktopExecutionRuntime runtime;
  final VoidCallback onBack;
  final Future<void>? ready;
  final Future<Map<String, Object?>> Function(Map<String, Object?>)?
  officeRequest;

  /// 只读查询一条 Codex 线程的核实事实。为空时保持现有受管会话行为。
  ///
  /// 返回 [DesktopCodexThreadOwnership.managed] 只表示已经核实由灵伙伴发起
  /// 或已经接手了同一条原线程，不能仅凭列表可见或服务已连接返回。
  final DesktopCodexThreadFacts? Function(String threadId)? codexThreadFactsOf;

  /// 用户点击“授权并继续”后的可选接手回调。
  ///
  /// 回调只对传入的原线程编号执行授权恢复，不得自动新建会话。完成后页面
  /// 会重新核对 [codexThreadFactsOf] 与运行时能力，确认接手才开放操作。
  final Future<void> Function(String threadId)? onAuthorizeCodexThread;

  /// Local review opens a distinct per-thread connection. A listing alone
  /// never changes the permissions of the execution source.
  final DesktopLocalResume? localResume;

  /// 按原会话只读读取本人消息与助手可见回复。为空时只保留活动记录。
  ///
  /// 只有 [DesktopCodexThreadFacts.localConversationReadable] 已核实为 true 的
  /// 外部会话才展示“查看对话”。回调不得启动、接手、写入、持久化或转发正文。
  final DesktopLocalConversationReader? readLocalCodexConversation;

  @override
  State<DesktopExecutionPage> createState() => _DesktopExecutionPageState();
}

final class _DesktopExecutionPageState extends State<DesktopExecutionPage> {
  DesktopExecutionSnapshot? _snapshot;
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _busy = false;
  String? _error;
  final Set<String> _continuingThreads = <String>{};
  final Map<String, String> _continueNotices = <String, String>{};

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _continueNotices.clear();
    });
    try {
      await widget.ready;
      if (!mounted) return;
      final snapshot = await widget.runtime.inspect();
      if (!mounted) return;
      setState(() => _snapshot = snapshot);
    } on Object {
      if (!mounted) return;
      setState(() {
        _snapshot = null;
        _error = '暂时无法核对执行来源，请稍后重试。';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reviewLocal(String id) async {
    final resume = widget.localResume;
    if (resume == null ||
        !resume.available(id) ||
        _busy ||
        _continuingThreads.contains(id)) {
      return;
    }
    setState(() {
      _continuingThreads.add(id);
      _continueNotices.remove(id);
    });
    try {
      await resume.review(context, id);
    } on DesktopUnfinishedOrigin {
      if (mounted) {
        setState(() => _continueNotices[id] = '上一轮没有正常结束，请先回原工具核对执行结果。');
      }
    } on Object {
      if (mounted) {
        setState(() => _continueNotices[id] = '未能核对原会话，请重新核对或回到原工具继续。');
      }
    } finally {
      if (mounted) setState(() => _continuingThreads.remove(id));
    }
  }

  Future<void> _authorizeCodexThread(String threadId) async {
    final authorize = widget.onAuthorizeCodexThread;
    if (authorize == null || _continuingThreads.contains(threadId)) return;
    setState(() {
      _continuingThreads.add(threadId);
      _continueNotices.remove(threadId);
    });
    try {
      try {
        await authorize(threadId);
      } on Object {
        if (!mounted) return;
        setState(() => _continueNotices[threadId] = '这次没有接手成功，原会话仍只能查看。');
        return;
      }
      if (!mounted) return;
      final DesktopExecutionSnapshot snapshot;
      try {
        snapshot = await widget.runtime.inspect();
      } on Object {
        if (!mounted) return;
        setState(
          () => _continueNotices[threadId] = '已发出接手，暂时无法核对结果；请重新核对后再操作。',
        );
        return;
      }
      if (!mounted) return;
      final facts = widget.codexThreadFactsOf?.call(threadId);
      final provider = snapshot.providers
          .where((item) => item.provider == ExecutionProvider.codex)
          .firstOrNull;
      final thread = _findCodexThread(snapshot, threadId);
      final controlled =
          facts?.isManaged == true &&
          thread != null &&
          provider != null &&
          provider.status == DesktopExecutionProviderStatus.connected &&
          provider.canControl &&
          widget.runtime.codexCanControl;
      setState(() {
        _snapshot = snapshot;
        _error = null;
        if (!controlled) {
          _continueNotices[threadId] = '还没有确认接手，当前仍只能查看。';
        }
      });
    } finally {
      if (mounted) setState(() => _continuingThreads.remove(threadId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    final providers = snapshot?.providers ?? const <DesktopExecutionProvider>[];
    final filter = _search.text.trim().toLowerCase();
    final total = providers.fold<int>(
      0,
      (count, p) => count + p.threads.length,
    );
    final type = Theme.of(context).textTheme;
    return DesktopDetailFrame(
      header: DesktopDetailHeader(
        title: '执行来源',
        caption: Text(total > 0 ? '本机工具会话　$total' : '查看这台电脑上的工具会话'),
        actions: [
          if (widget.officeRequest case final request?)
            AppButton(
              label: '管理工具',
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              onPressed: () async {
                await showOfficeToolManager(context, request: request);
                if (mounted && !_busy) await _refresh();
              },
            ),
          AppButton(
            label: _busy ? '正在核对…' : '重新核对',
            variant: AppButtonVariant.neutral,
            size: AppButtonSize.small,
            onPressed: _busy ? null : _refresh,
          ),
          AppButton(
            variant: AppButtonVariant.neutralText,
            size: AppButtonSize.small,
            label: '返回',
            onPressed: widget.onBack,
          ),
        ],
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final edge = DesktopDetailMetrics.inset(box.maxWidth);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error case final error?)
                Padding(
                  padding: EdgeInsets.only(
                    left: edge,
                    top: AppSpacing.lg,
                    right: edge,
                  ),
                  child: Text(
                    error,
                    key: const ValueKey<String>('desktop.execution.error'),
                    style: type.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (_busy && snapshot == null) const LinearProgressIndicator(),
              if (total > 1 || filter.isNotEmpty)
                Padding(
                  padding: EdgeInsets.only(
                    left: edge,
                    top: AppSpacing.lg,
                    right: edge,
                  ),
                  child: AppInput(
                    key: const ValueKey('desktop.execution.search'),
                    controller: _search,
                    hint: '查找会话、目录或工具',
                    isDense: true,
                    prefixIcon: AppIcons.search,
                    onChanged: (_) => setState(() {}),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : AppButton.iconButton(
                            iconData: AppIcons.close,
                            semanticLabel: '清除搜索',
                            onPressed: () => setState(_search.clear),
                          ),
                  ),
                ),
              Expanded(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(
                    horizontal: edge,
                    vertical: AppSpacing.lg,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final provider in providers)
                        _ProviderCard(
                          key: ValueKey<String>(
                            'desktop.execution.${provider.provider.name}',
                          ),
                          provider: provider,
                          filter: filter,
                          onReview: widget.localResume == null
                              ? null
                              : _reviewLocal,
                          canReview: widget.localResume?.available,
                          runtime: widget.runtime,
                          onRefresh: _refresh,
                          codexThreadFactsOf: widget.codexThreadFactsOf,
                          onContinueCodexThread:
                              widget.onAuthorizeCodexThread == null
                              ? null
                              : (threadId) {
                                  unawaited(_authorizeCodexThread(threadId));
                                },
                          readLocalCodexConversation:
                              widget.readLocalCodexConversation,
                          continuingThreads: _continuingThreads,
                          continueNotices: _continueNotices,
                        ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

DesktopExecutionThread? _findCodexThread(
  DesktopExecutionSnapshot snapshot,
  String threadId,
) {
  for (final provider in snapshot.providers) {
    if (provider.provider != ExecutionProvider.codex) continue;
    for (final thread in provider.threads) {
      if (thread.thread == threadId) return thread;
    }
  }
  return null;
}
