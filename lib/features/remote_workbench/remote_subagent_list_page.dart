/// 远控工作台子代理列表页（L2，契约 08 §8.17.1）：
/// - 顶栏返回 + 标题「子代理」；
/// - 数据源只读调用 [RemoteWorkbenchGateway.listSubagents]，网关与协议包不改；
/// - 两组「运行中」「已结束」，运行中在上；
/// - 行：左侧 mode 图标 + label + 耗时，右侧状态胶囊；运行中行额外给「停止」操作菜单；
/// - 行尾不出现第二个行为按钮：状态胶囊不是按钮，唯一的行内行为控件是操作菜单本身；
/// - 每 5 秒自动刷新一次，刷新失败静默保留原列表，退出页时取消定时器；
/// - 不提供任何向子代理下发指示的输入口（契约 08 §8.17.6）。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_pill.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import 'remote_detail_widgets.dart';
import 'remote_subagent_readonly_view.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 运行中子代理的自动刷新间隔。
const Duration kRemoteSubagentRefreshInterval = Duration(seconds: 5);

/// 子代理列表页：列出当前父会话派生的子代理，运行中在上、已结束在下。
class RemoteSubagentListPage extends StatefulWidget {
  const RemoteSubagentListPage({
    super.key,
    required this.sessionId,
    required this.gateway,
    this.parentSessionTitle,
  });

  /// 父会话 id（子代理目录的归属方）。
  final String sessionId;

  /// 远控网关；本页只读调用其子代理相关方法。
  final RemoteWorkbenchGateway gateway;

  /// 父会话标题；为空时归属处退化为「父会话 + 短 id」。
  final String? parentSessionTitle;

  @override
  State<RemoteSubagentListPage> createState() => _RemoteSubagentListPageState();
}

class _RemoteSubagentListPageState extends State<RemoteSubagentListPage> {
  List<SubagentCatalogEntry> _entries = const <SubagentCatalogEntry>[];
  Map<String, SubagentTiming?> _timings = <String, SubagentTiming?>{};
  bool _loading = true;
  String? _error;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _refreshTimer = Timer.periodic(
      kRemoteSubagentRefreshInterval,
      (_) => unawaited(_refresh(silent: true)),
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    super.dispose();
  }

  /// 拉取子代理目录。刷新失败时静默保留原列表（只有首屏失败才落到失败态）。
  Future<void> _refresh({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final List<SubagentCatalogEntry> list = await widget.gateway
          .listSubagents(widget.sessionId);
      final Map<String, SubagentTiming?> timings = await _loadTimings(list);
      if (!mounted) return;
      setState(() {
        _entries = list;
        _timings = timings;
        _loading = false;
        _error = null;
      });
    } on Object {
      if (!mounted) return;
      if (silent) return;
      setState(() {
        _loading = false;
        _error = '读取子代理列表失败';
      });
    }
  }

  /// 逐个子代理读一次投影，取它的累计耗时（[SubagentTiming.total]）。
  ///
  /// 读不到就留空：耗时缺失只影响那一行的文本，不影响列表可用性。
  Future<Map<String, SubagentTiming?>> _loadTimings(
    List<SubagentCatalogEntry> list,
  ) async {
    final List<SubagentTiming?> values = await Future.wait<SubagentTiming?>(
      list.map((SubagentCatalogEntry entry) async {
        try {
          final SessionProjections? projections = await widget.gateway
              .loadSessionProjections(entry.id);
          return SubagentTiming.fromJson(projections?.values['subagentTiming']);
        } on Object {
          return null;
        }
      }),
    );
    return <String, SubagentTiming?>{
      for (int i = 0; i < list.length; i++) list[i].id: values[i],
    };
  }

  /// 运行中判定：目录自带的历史提示优先，缺失时看子代理是否还有活跃轮次。
  bool _isRunning(SubagentCatalogEntry entry) {
    final bool? hint = entry.running;
    if (hint != null) return hint;
    return _timings[entry.id]?.activeSince != null;
  }

  /// 累计耗时文本；投影读不到时退化为「自创建起的时长」。
  String? _elapsedText(SubagentCatalogEntry entry) {
    final SubagentTiming? timing = _timings[entry.id];
    if (timing != null) return formatRemoteSubagentElapsed(timing.total);
    final DateTime? createdAt = entry.createdAt;
    if (createdAt == null) return null;
    final Duration age = DateTime.now().difference(createdAt);
    if (age.isNegative) return null;
    return formatRemoteSubagentElapsed(age);
  }

  IconData _modeIcon(SubagentMode mode) {
    switch (mode) {
      case SubagentMode.continuable:
        return AppIcons.users;
      case SubagentMode.oneShot:
        return AppIcons.checkCircle;
      case SubagentMode.external:
        return AppIcons.externalLink;
      case SubagentMode.unknown:
        return AppIcons.list;
    }
  }

  Future<void> _stop(SubagentCatalogEntry entry) async {
    try {
      await widget.gateway.interruptSubagent(
        SubagentAddress(
          parentSessionId: widget.sessionId,
          childSessionId: entry.id,
          mode: entry.mode,
        ),
      );
      if (!mounted) return;
      AppToast.show(context, message: '已请求停止该子代理', type: ToastType.success);
    } on Object {
      if (!mounted) return;
      AppToast.show(context, message: '停止未成功', type: ToastType.error);
    }
    await _refresh(silent: true);
  }

  void _openReadonly(SubagentCatalogEntry entry) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext ctx) => RemoteSubagentReadonlyView(
          gateway: widget.gateway,
          parentSessionId: widget.sessionId,
          parentSessionTitle: widget.parentSessionTitle,
          entry: entry,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '子代理',
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.refresh,
                label: '刷新',
                onTap: () => unawaited(_refresh()),
              ),
            ],
          ),
          Expanded(child: _buildBody(context)),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading && _entries.isEmpty) {
      return const AppLoadingState(message: '正在读取子代理列表');
    }
    if (_error != null && _entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xxl),
          child: AppEmptyState(
            size: EmptyStateSize.section,
            icon: AppIcons.users,
            title: _error!,
            description: '请检查电脑连接后重试',
            primaryActionLabel: '重试',
            onPrimaryAction: () => unawaited(_refresh()),
          ),
        ),
      );
    }
    if (_entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xxl),
          child: AppEmptyState(
            size: EmptyStateSize.section,
            icon: AppIcons.users,
            title: '当前会话暂无子代理',
            description: '电脑端把任务拆给子代理并行执行时，会在这里列出来',
          ),
        ),
      );
    }
    final List<SubagentCatalogEntry> running = _entries
        .where(_isRunning)
        .toList(growable: false);
    final List<SubagentCatalogEntry> finished = _entries
        .where((SubagentCatalogEntry e) => !_isRunning(e))
        .toList(growable: false);
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        if (running.isNotEmpty) ...<Widget>[
          _groupTitle(context, '运行中'),
          for (final (i, entry) in running.indexed)
            _buildRow(context, entry, divided: i > 0),
        ],
        if (finished.isNotEmpty) ...<Widget>[
          if (running.isNotEmpty) const SizedBox(height: AppSpacing.md),
          _groupTitle(context, '已结束'),
          for (final (i, entry) in finished.indexed)
            _buildRow(context, entry, divided: i > 0),
        ],
      ],
    );
  }

  Widget _groupTitle(BuildContext context, String title) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Text(
        title,
        key: ValueKey<String>('remote.subagent.group.$title'),
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          fontWeight: FontWeight.w600,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    SubagentCatalogEntry entry, {
    required bool divided,
  }) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool running = _isRunning(entry);
    final String? elapsed = _elapsedText(entry);
    return RemotePaperItem(
      divided: divided,
      key: ValueKey<String>('remote.subagent.row.${entry.id}'),
      onTap: () => _openReadonly(entry),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(
            _modeIcon(entry.mode),
            size: AppIconSize.sm,
            color: tokens.textSecondary,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  entry.label ?? entry.id,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
                if (elapsed != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.half),
                  Text(
                    '耗时 $elapsed',
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: tokens.textTertiary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          AppPill(
            key: ValueKey<String>('remote.subagent.status.${entry.id}'),
            label: running ? '运行中' : '已结束',
          ),
          if (running) ...<Widget>[
            const SizedBox(width: AppSpacing.xs),
            AppOverflowMenu(
              key: ValueKey<String>('remote.subagent.menu.${entry.id}'),
              items: <AppOverflowMenuItem>[
                AppOverflowMenuItem(
                  icon: AppIcons.stop,
                  label: '停止',
                  isDestructive: true,
                  onTap: () => unawaited(_stop(entry)),
                ),
              ],
              triggerIcon: AppIcons.more,
              tooltip: '子代理操作',
              iconSize: AppIconSize.sm,
            ),
          ],
        ],
      ),
    );
  }
}
