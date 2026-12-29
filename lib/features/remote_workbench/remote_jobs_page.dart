/// 电脑后台任务监控页（V1.6-W5）：
/// - 实时订阅 `job/list` 列出当前会话的运行中/已结束后台任务；
/// - 点击任务订阅 `job/follow` 实时滚动查看输出流，支持自动滚底与暂停锁屏；
/// - 严守 `harnessRemoteAllowlist`：绝不渲染「终止任务 / `job/kill`」假按钮。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../remote/host_link.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_pill.dart';
import '../../widgets/common/app_segmented_control.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import 'remote_detail_widgets.dart';
import 'remote_workbench_models.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_loading_state.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 电脑后台任务日志缓冲。
class JobOutputBuffer {
  JobOutputBuffer({
    this.maxLines = 1000,
    this.maxLineChars = 4000,
    this.stripAnsi = true,
  });

  final int maxLines;
  final int maxLineChars;
  final bool stripAnsi;
  final List<String> _lines = <String>[];
  int _gapCount = 0;
  int _droppedLines = 0;
  final StringBuffer _raw = StringBuffer();
  String _partial = '';
  bool _hasPartial = false;

  List<String> get lines => List<String>.unmodifiable(_lines);
  int get droppedLines => _droppedLines;
  int get rawLength => _raw.length;

  static final RegExp _csi = RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]');
  static final RegExp _osc = RegExp(r'\x1B\](?:[^\x07\x1B]*(?:\x1B\\|\x07))?');
  static final RegExp _fe = RegExp(r'\x1B[@-Z\\-_]');

  String _clean(String text) {
    if (!stripAnsi) return text;
    // 逐个 replaceAll：一次匹配后下标会变，按原串下标 replaceRange 会越界。
    return text.replaceAll(_csi, '').replaceAll(_osc, '').replaceAll(_fe, '');
  }

  void append(List<JobChunk> chunks) {
    for (final JobChunk chunk in chunks) {
      _raw.write(chunk.text);
      if (chunk.gapBefore) {
        if (_hasPartial) _emitLine(_partial);
        _gapCount += 1;
      }
      final String text = _clean(chunk.text);
      final List<String> parts = text.split('\n');
      for (int i = 0; i < parts.length - 1; i++) {
        String part = parts[i];
        if (part.endsWith('\r')) part = part.substring(0, part.length - 1);
        _emitLine('${_hasPartial ? _partial : ''}$part\n');
        _partial = '';
        _hasPartial = false;
      }
      final String tail = parts.last;
      if (tail.isNotEmpty || !text.endsWith('\n')) {
        _partial = (_hasPartial ? _partial : '') + tail;
        _hasPartial = true;
      }
    }
  }

  void _emitLine(String line) {
    String value = line;
    if (value.characters.length > maxLineChars) {
      value = value.characters.take(maxLineChars).toString();
    }
    if (_gapCount > 0) {
      value = '日志缺口，可能有输出未送达\n$value';
      _gapCount = 0;
    }
    _lines.add(value);
    while (_lines.length > maxLines) {
      _lines.removeAt(0);
      _droppedLines += 1;
    }
  }
}

/// 后台任务列表过滤项。
enum RemoteJobsFilter { all, running, finished }

/// 电脑后台任务监控页。
class RemoteJobsPage extends StatefulWidget {
  const RemoteJobsPage({
    super.key,
    required this.sessionId,
    required this.gateway,
    this.initialJob,
  });

  final String sessionId;
  final RemoteWorkbenchGateway gateway;

  /// 仅取证用（lib/devtest 的调试场景）：进入本页后自动落到该任务的日志页。
  /// 生产调用方不传，行为与之前完全一致。
  @visibleForTesting
  final JobInfo? initialJob;

  @override
  State<RemoteJobsPage> createState() => _RemoteJobsPageState();
}

class _RemoteJobsPageState extends State<RemoteJobsPage> {
  StreamSubscription<List<JobInfo>>? _sub;
  StreamSubscription<HostLinkState>? _linkSub;
  HostLinkState _linkState = HostLinkState.connected;
  RemoteJobsFilter _filter = RemoteJobsFilter.all;
  List<JobInfo> _jobs = const <JobInfo>[];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _linkSub = widget.gateway.linkStates.listen(
      (HostLinkState state) {
        if (!mounted) return;
        setState(() => _linkState = state);
      },
      onError: (Object _) {
        if (!mounted) return;
        setState(() => _linkState = HostLinkState.failed);
      },
    );
    _subscribe();
    final JobInfo? autoOpen = widget.initialJob;
    if (autoOpen != null) {
      // 仅取证用：等首帧把列表挂上，再直接进日志页。
      WidgetsBinding.instance.addPostFrameCallback((Duration _) {
        if (!mounted) return;
        _openJobLog(autoOpen);
      });
    }
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    unawaited(_linkSub?.cancel());
    super.dispose();
  }

  void _subscribe() {
    unawaited(_sub?.cancel());
    setState(() {
      _loading = true;
      _error = null;
    });
    _sub = widget.gateway
        .watchJobs(widget.sessionId)
        .listen(
          (List<JobInfo> list) {
            if (!mounted) return;
            setState(() {
              _jobs = list;
              _loading = false;
            });
          },
          onError: (Object error, StackTrace stack) {
            if (!mounted) return;
            setState(() {
              _loading = false;
              _error = '暂时无法获取后台任务列表';
            });
          },
        );
  }

  List<JobInfo> get _filteredJobs {
    return switch (_filter) {
      RemoteJobsFilter.all => _jobs,
      RemoteJobsFilter.running =>
        _jobs.where((JobInfo j) => j.live).toList(growable: false),
      RemoteJobsFilter.finished =>
        _jobs.where((JobInfo j) => !j.live).toList(growable: false),
    };
  }

  List<Widget> _groupedJobEntries(
    List<JobInfo> visible,
    PartnerTokenColors tokens,
  ) {
    final List<List<JobInfo>> groups = <List<JobInfo>>[
      <JobInfo>[],
      <JobInfo>[],
      <JobInfo>[],
    ];
    for (final JobInfo job in visible) {
      final int group = switch (job.status) {
        'running' || 'stopping' => 0,
        'completed' => 1,
        _ => 2,
      };
      groups[group].add(job);
    }
    const List<String> titles = <String>['运行中任务', '已完成任务', '失败或取消任务'];
    final List<Widget> entries = <Widget>[];
    for (int g = 0; g < groups.length; g++) {
      if (groups[g].isEmpty) continue;
      entries.add(
        Padding(
          padding: EdgeInsets.only(
            top: entries.isEmpty ? AppSpacing.xs : AppSpacing.md,
          ),
          child: Text(
            titles[g],
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              fontWeight: FontWeight.w600,
              color: tokens.textSecondary,
            ),
          ),
        ),
      );
      for (final (i, job) in groups[g].indexed) {
        final String meta =
            '类型 ${job.kind} · 输出 ${_formatBytes(job.outputBytes)}'
            '${job.progress == null ? '' : ' · ${job.progress!}'}';
        entries.add(
          RemotePaperItem(
            divided: i > 0,
            onTap: () => _openJobLog(job),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        job.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    AppPill(
                      label: _jobStatusLabel(job.status),
                      tone: job.live
                          ? AppPillTone.primary
                          : AppPillTone.filterIdle,
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  meta,
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        );
      }
    }
    return entries;
  }

  void _openJobLog(JobInfo job) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _RemoteJobLogPage(
          sessionId: widget.sessionId,
          initialJob: job,
          gateway: widget.gateway,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<JobInfo> visible = _filteredJobs;

    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '后台任务',
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.refresh,
                label: '重新连接任务流',
                onTap: _subscribe,
              ),
            ],
          ),
          if (_linkState != HostLinkState.connected)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.xs,
                AppSpacing.pageMargin,
                AppSpacing.xs,
              ),
              child: Semantics(
                liveRegion: true,
                child: Row(
                  children: <Widget>[
                    Icon(
                      AppIcons.wifiOff,
                      size: AppIconSize.sm,
                      color: context.colorScheme.error,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Text(
                        '连接断开，日志已暂停',
                        style: TextStyle(
                          fontSize: PartnerTypography.bodySmall,
                          color: context.colorScheme.error,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          AppSegmentedControl<RemoteJobsFilter>(
            segments: const <SegmentItem<RemoteJobsFilter>>[
              SegmentItem<RemoteJobsFilter>(
                value: RemoteJobsFilter.all,
                label: '全部',
              ),
              SegmentItem<RemoteJobsFilter>(
                value: RemoteJobsFilter.running,
                label: '运行中',
              ),
              SegmentItem<RemoteJobsFilter>(
                value: RemoteJobsFilter.finished,
                label: '已结束',
              ),
            ],
            selected: <RemoteJobsFilter>{_filter},
            onSelectionChanged: (Set<RemoteJobsFilter> next) {
              if (next.isNotEmpty) setState(() => _filter = next.first);
            },
            placement: SegmentedPlacement.subToolbar,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.xs,
              AppSpacing.pageMargin,
              AppSpacing.xs,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '当前远程连接支持只读实时查看任务输出日志',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textTertiary,
                ),
              ),
            ),
          ),
          Expanded(
            child: _loading && _jobs.isEmpty
                ? const AppLoadingState(message: '正在读取后台任务')
                : _error != null && _jobs.isEmpty
                ? AppEmptyState(
                    icon: AppIcons.terminal,
                    title: _error!,
                    primaryActionLabel: '重试',
                    onPrimaryAction: _subscribe,
                  )
                : visible.isEmpty
                ? const AppEmptyState(
                    icon: AppIcons.terminal,
                    title: '当前没有符合条件的后台任务',
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                      AppSpacing.pageMargin,
                      AppSpacing.xl,
                    ),
                    children: _groupedJobEntries(visible, tokens),
                  ),
          ),
        ],
      ),
    );
  }

  static String _jobStatusLabel(String status) {
    return switch (status) {
      'running' => '运行中',
      'stopping' => '停止中',
      'completed' => '已完成',
      'killed' => '已中止',
      'failed' => '执行失败',
      _ => status,
    };
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

class _RemoteJobLogPage extends StatefulWidget {
  const _RemoteJobLogPage({
    required this.sessionId,
    required this.initialJob,
    required this.gateway,
  });

  final String sessionId;
  final JobInfo initialJob;
  final RemoteWorkbenchGateway gateway;

  @override
  State<_RemoteJobLogPage> createState() => _RemoteJobLogPageState();
}

class _RemoteJobLogPageState extends State<_RemoteJobLogPage> {
  final ScrollController _scroll = ScrollController();
  StreamSubscription<JobFrame>? _sub;
  StreamSubscription<HostLinkState>? _linkSub;
  HostLinkState _linkState = HostLinkState.connected;
  late JobInfo _job = widget.initialJob;
  final JobOutputBuffer _buffer = JobOutputBuffer();
  bool _discontinuity = false;
  bool _autoScroll = true;
  bool _paused = false;
  bool _lossy = false;

  @override
  void initState() {
    super.initState();
    _linkSub = widget.gateway.linkStates.listen(
      (HostLinkState state) {
        if (!mounted || state == _linkState) return;
        final bool wasConnected = _linkState == HostLinkState.connected;
        setState(() => _linkState = state);
        if (wasConnected && state != HostLinkState.connected) {
          unawaited(_sub?.cancel());
          return;
        }
        if (!wasConnected && state == HostLinkState.connected) {
          setState(() => _discontinuity = true);
          _follow();
        }
      },
      onError: (Object _) {
        if (!mounted) return;
        setState(() => _linkState = HostLinkState.failed);
      },
    );
    _follow();
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    unawaited(_linkSub?.cancel());
    _scroll.dispose();
    super.dispose();
  }

  void _follow() {
    unawaited(_sub?.cancel());
    if (_linkState != HostLinkState.connected) return;
    final int from = _buffer.rawLength;
    _sub = widget.gateway
        .followJob(widget.sessionId, _job.id, from: from > 0 ? from : null)
        .listen(
          (JobFrame frame) {
            if (!mounted) return;
            switch (frame) {
              case JobOpened(:final job):
                setState(() => _job = job);
              case JobOutput(:final chunks, :final lossy):
                if (_paused) return;
                setState(() {
                  _buffer.append(chunks);
                  if (lossy || _buffer.droppedLines > 0) _lossy = true;
                });
                if (_autoScroll) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (_scroll.hasClients) {
                      _scroll.jumpTo(_scroll.position.maxScrollExtent);
                    }
                  });
                }
              case JobStatusChanged(:final job):
                setState(() => _job = job);
            }
          },
          onError: (Object error, StackTrace stack) {
            if (mounted) {
              AppToast.show(
                context,
                message: '任务日志流已中断',
                type: ToastType.error,
              );
            }
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String fullText = _buffer.lines.join('\n');
    final List<String> lines = _buffer.lines;
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '任务日志',
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () {
                  if (fullText.trim().isEmpty) {
                    AppToast.show(
                      context,
                      message: '暂无可复制的正文内容',
                      type: ToastType.warning,
                    );
                    return;
                  }
                  Clipboard.setData(ClipboardData(text: fullText));
                  AppToast.show(
                    context,
                    message: '已复制正文',
                    type: ToastType.success,
                  );
                },
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.xs,
              AppSpacing.pageMargin,
              AppSpacing.sm,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _job.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      fontWeight: FontWeight.w600,
                      color: tokens.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                AppPill(
                  label: _autoScroll ? '自动滚底' : '已停滚动',
                  tone: _autoScroll
                      ? AppPillTone.filterActive
                      : AppPillTone.filterIdle,
                  onTap: () => setState(() => _autoScroll = !_autoScroll),
                ),
                const SizedBox(width: AppSpacing.xs),
                AppPill(
                  label: _paused ? '继续刷新' : '暂停刷屏',
                  tone: _paused
                      ? AppPillTone.filterActive
                      : AppPillTone.filterIdle,
                  onTap: () => setState(() => _paused = !_paused),
                ),
              ],
            ),
          ),
          if (_linkState != HostLinkState.connected)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.pageMargin,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                '连接断开，日志已暂停，重连后从已接收位置续传',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: context.colorScheme.error,
                ),
              ),
            ),
          if (_discontinuity)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.pageMargin,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                '连接已恢复，续传日志可能与中断前不连续',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: context.colorScheme.tertiary,
                ),
              ),
            ),
          if (_lossy)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.pageMargin,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                '提示：部分更早日志已因长度上限被裁剪',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: context.colorScheme.error,
                ),
              ),
            ),
          Expanded(
            child: Container(
              margin: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                0,
                AppSpacing.pageMargin,
                AppSpacing.lg,
              ),
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: smoothDecoration(
                color: tokens.surfaceCard,
                radius: context.shape.radiusMd,
              ),
              child: lines.isEmpty
                  ? AppEmptyState(
                      size: EmptyStateSize.section,
                      showIcon: false,
                      title: _job.live ? '正在等待实时输出…' : '该任务暂无输出日志',
                    )
                  : ListView.builder(
                      controller: _scroll,
                      itemCount: lines.length,
                      itemBuilder: (BuildContext context, int index) {
                        return SelectableText(
                          lines[index],
                          style: TextStyle(
                            fontFamily: PartnerTypography.fontFamilyMono,
                            fontSize: PartnerTypography.caption,
                            color: tokens.textPrimary,
                          ),
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
