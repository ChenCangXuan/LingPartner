import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/host_link.dart';
import '../../remote/relay_models.dart';
import '../../remote/remote_diagnostics.dart';
import '../../remote/remote_traffic_meter.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_info_pill.dart';
import 'remote_detail_widgets.dart';
import 'remote_network_details_source.dart';
import 'remote_workbench_models.dart';

export 'remote_network_details_source.dart';

part 'remote_network_details_model.dart';

Future<void> showRemoteNetworkDetailsSheet(
  BuildContext context, {
  required String hostLabel,
  required HostLinkState linkState,
  required String rawPath,
  required List<RemoteLogRecord> records,
  RemoteNetworkStatus? initialStatus,
  RemoteNetworkDetailsSource? source,
  int? generation,
  String? streamBudget,
  String? lastFailure,
  VoidCallback? restoreFocus,
}) async {
  final model = _DetailsModel(
    source,
    linkState,
    rawPath,
    initialStatus,
    hostLabel,
  );
  try {
    await AppCenterDialog.showBuilder<void>(
      context,
      builder: (_) => ListenableBuilder(
        listenable: model,
        child: _DetailsBody(
          model: model,
          records: records,
          generation: generation,
          streamBudget: streamBudget,
          lastFailure: lastFailure,
        ),
        builder: (context, child) {
          if (!model.hasActions) {
            return AppCenterDialog(
              title: '连接详情',
              subtitle: model.hostSubtitle,
              maxHeightFraction: AppCenterDialog.heightDetail,
              child: child!,
            );
          }
          return AppCenterDialog(
            title: '连接详情',
            subtitle: model.hostSubtitle,
            maxHeightFraction: AppCenterDialog.heightRegular,
            actions: _DetailsActions(model: model),
            child: child!,
          );
        },
      ),
    );
  } finally {
    model.dispose();
  }
  if (context.mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
    restoreFocus?.call();
  }
}

class _DetailsActions extends StatelessWidget {
  const _DetailsActions({required this.model});
  final _DetailsModel model;

  AppButton _button({
    required String keyName,
    required String label,
    required bool primary,
    required VoidCallback? onPressed,
  }) => AppButton(
    key: ValueKey<String>(keyName),
    label: label,
    variant: primary && onPressed != null
        ? AppButtonVariant.primary
        : AppButtonVariant.neutralText,
    corner: AppButtonCorner.dialog,
    size: AppButtonSize.small,
    onPressed: onPressed,
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) {
      final feedback = model.feedback;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (feedback.isNotEmpty) _DetailsFeedback(text: feedback),
          if (feedback.isNotEmpty) const SizedBox(height: AppSpacing.xs),
          Row(
            children: [
              if (model.canRead)
                Expanded(
                  child: ExcludeFocus(
                    excluding: !model.readEnabled,
                    child: _button(
                      keyName: 'remote.network-details.refresh',
                      label: model.reading ? '正在读取…' : '刷新读数',
                      primary: true,
                      onPressed: model.readEnabled ? model.refresh : null,
                    ),
                  ),
                ),
              if (model.canRead && model.canReconnect)
                const SizedBox(width: AppSpacing.buttonGap),
              if (model.canReconnect)
                Expanded(
                  child: ExcludeFocus(
                    excluding: !model.reconnectEnabled,
                    child: _button(
                      keyName: 'remote.network-details.reconnect',
                      label: model.submitting ? '正在发起…' : '重新连接',
                      primary: !model.isConnected,
                      onPressed: model.reconnectEnabled
                          ? model.reconnect
                          : null,
                    ),
                  ),
                ),
            ],
          ),
        ],
      );
    },
  );
}

class _DetailsFeedback extends StatelessWidget {
  const _DetailsFeedback({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Text(
      text,
      style: context.textTheme.bodySmall?.copyWith(
        color: context.tokenColors.textSecondary,
      ),
    ),
  );
}

class _DetailsOverview extends StatelessWidget {
  const _DetailsOverview({
    required this.model,
    required this.lag,
    required this.time,
  });
  final _DetailsModel model;
  final Duration? lag;
  final DateTime? time;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final previous = model.previousSample;
    final path = model.path;
    final isCurrentValue = !previous && lag != null;
    final minor = context.textTheme.bodySmall?.copyWith(
      color: tokens.textTertiary,
    );
    final statusAndPath = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AppInfoPill(
          label: model.stateText,
          legibleText: true,
          tone: model.isConnected
              ? AppInfoPillTone.success
              : model.terminalFailure || model.phase == HostLinkState.failed
              ? AppInfoPillTone.error
              : AppInfoPillTone.secondary,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          path.isEmpty ? '路径尚未确认' : formatRemotePathDescription(path),
          style: context.textTheme.bodyLarge?.copyWith(
            color: path.isEmpty ? tokens.textSecondary : tokens.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );

    Widget value({required bool alignedEnd}) => Column(
      crossAxisAlignment: alignedEnd
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        Text(
          _duration(lag),
          textAlign: alignedEnd ? TextAlign.end : TextAlign.start,
          style:
              (isCurrentValue
                      ? context.textTheme.titleLarge
                      : context.textTheme.bodyMedium)
                  ?.copyWith(
                    color: isCurrentValue
                        ? tokens.textPrimary
                        : tokens.textSecondary,
                  ),
        ),
        Text(previous && lag != null ? '上次往返延迟' : '往返延迟', style: minor),
      ],
    );
    final timestamp = time;
    final caption = previous
        ? (timestamp == null ? '以上为上次读数' : '上次读数 ${_clock(timestamp)}')
        : timestamp != null
        ? '${_clock(timestamp)} 读数 · 仅刷新现有数据'
        : model.canRead
        ? '仅刷新现有数据，不测网速。'
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth < PartnerTheme.sizeTouchTarget * 4) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  statusAndPath,
                  const SizedBox(height: AppSpacing.xs),
                  value(alignedEnd: false),
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(flex: 5, child: statusAndPath),
                const SizedBox(width: AppSpacing.sm),
                Expanded(flex: 3, child: value(alignedEnd: true)),
              ],
            );
          },
        ),
        if (caption != null) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(caption, style: minor),
        ],
      ],
    );
  }
}

class _DetailsBody extends StatefulWidget {
  const _DetailsBody({
    required this.model,
    required this.records,
    this.generation,
    this.streamBudget,
    this.lastFailure,
  });

  final _DetailsModel model;
  final List<RemoteLogRecord> records;
  final int? generation;
  final String? streamBudget;
  final String? lastFailure;

  @override
  State<_DetailsBody> createState() => _DetailsBodyState();
}

class _DetailsBodyState extends State<_DetailsBody> {
  RemoteTrafficSnapshot _traffic = RemoteTrafficSnapshot.empty;
  StreamSubscription<RemoteTrafficSnapshot>? _trafficSub;

  @override
  void initState() {
    super.initState();
    _traffic = RemoteTrafficMeter.instance.snapshot();
    _trafficSub = RemoteTrafficMeter.instance.snapshots.listen((next) {
      if (mounted) setState(() => _traffic = next);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    widget.model.route = ModalRoute.of(context);
    // The common RawDialogRoute inherits parent traversal by default. Limit
    // keyboard traversal to this particular modal, including its action slot.
    FocusScope.of(context).traversalEdgeBehavior =
        TraversalEdgeBehavior.closedLoop;
  }

  @override
  void dispose() {
    unawaited(_trafficSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.model,
    builder: (context, _) {
      final m = widget.model;
      final s = m.sample;
      final previous = m.previousSample;
      final lag = s?.roundTripTime;
      final time = s?.observedAt?.toLocal();
      final records = m.invalid
          ? const <RemoteLogRecord>[]
          : widget.records.reversed.take(6);
      final meterKnown =
          !m.invalid &&
          (_traffic.timerRunning ||
              _traffic.foregroundBytes != 0 ||
              _traffic.backgroundBytes != 0);
      String bytes(int n) => RemoteTrafficMeter.formatBytes(n);

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _DetailsOverview(model: m, lag: lag, time: time),
          const SizedBox(height: AppSpacing.md),
          _DetailsFold(
            title: '链路与连接细节',
            children: [
              _DetailRow(
                label: previous && s?.connectDuration != null
                    ? '上次建连耗时'
                    : '建连耗时',
                value: _duration(s?.connectDuration),
                quiet: previous,
              ),
              _DetailRow(label: '通道协议', value: _ipPair(s), quiet: previous),
              _DetailRow(
                label: '回落信息',
                value: s?.fallbackReason == null
                    ? '暂未取得'
                    : formatRemoteFallbackReason(s?.fallbackReason),
                quiet: previous,
              ),
              _DetailRow(
                label: '连接代次',
                value: m.invalid
                    ? '暂未取得'
                    : (m.currentGeneration ?? widget.generation)?.toString() ??
                          '暂未取得',
              ),
              _DetailRow(
                label: '流占用与上限',
                value: m.showEntryDetails
                    ? widget.streamBudget ?? '暂未取得'
                    : '暂未取得',
              ),
              _DetailRow(
                label: '最近一次失败',
                value: m.showEntryDetails
                    ? widget.lastFailure ?? '尚无记录'
                    : '暂未取得',
              ),
            ],
          ),
          _DetailsFold(
            title: '业务流量统计',
            children: [
              Text(
                '按本机远控统计窗口汇总，不代表这台电脑的网速。',
                style: context.textTheme.bodySmall?.copyWith(
                  color: context.tokenColors.textSecondary,
                ),
              ),
              if (meterKnown) ...[
                _DetailRow(
                  label: '前台累计',
                  value: bytes(_traffic.foregroundBytes),
                ),
                _DetailRow(
                  label: '前台接收／发送',
                  value: '${bytes(_traffic.fgRx)}／${bytes(_traffic.fgTx)}',
                ),
                _DetailRow(
                  label: '后台累计',
                  value: bytes(_traffic.backgroundBytes),
                ),
                _DetailRow(
                  label: '后台接收／发送',
                  value: '${bytes(_traffic.bgRx)}／${bytes(_traffic.bgTx)}',
                ),
                _DetailRow(
                  label: '前台前三方法',
                  value: _traffic.topForeground.isEmpty
                      ? '无'
                      : _traffic.topForeground
                            .map((stat) => stat.label)
                            .join('\n'),
                  maxLines: 3,
                ),
              ],
              _DetailRow(
                label: '统计窗口',
                value: !meterKnown
                    ? '暂未取得'
                    : (_traffic.timerRunning ? '运行' : '已停'),
              ),
              if (meterKnown)
                _DetailRow(
                  label: '传输路径',
                  value: formatRemotePathDescription(_traffic.transportPath),
                ),
            ],
          ),
          _DetailsFold(
            title: '最近连接日志',
            children: [
              if (records.isEmpty)
                Text('没有可显示的连接日志', style: context.textTheme.bodySmall)
              else ...[
                Text('本机远控诊断，不对应单一会话。', style: context.textTheme.bodySmall),
                for (final record in records) _LogEntryRow(record: record),
              ],
            ],
          ),
          if (!m.hasActions) ...[
            const SizedBox(height: AppSpacing.xs),
            _DetailsFeedback(text: m.feedback),
          ],
        ],
      );
    },
  );
}

class _DetailsFold extends StatefulWidget {
  const _DetailsFold({required this.title, required this.children});
  final String title;
  final List<Widget> children;

  @override
  State<_DetailsFold> createState() => _DetailsFoldState();
}

class _DetailsFoldState extends State<_DetailsFold> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const RemoteDivider(),
      RemoteFoldHeader(
        title: widget.title,
        expanded: _expanded,
        onTap: () => setState(() => _expanded = !_expanded),
      ),
      AnimatedSize(
        alignment: Alignment.topCenter,
        duration: MotionHelper.effectiveDuration(context, PartnerTheme.fast),
        child: _expanded
            ? Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: widget.children,
                ),
              )
            : const SizedBox.shrink(),
      ),
    ],
  );
}

String _duration(Duration? d) {
  if (d == null) return '暂未取得';
  if (d.inMilliseconds < 1000) return '${d.inMilliseconds} ms';
  return '${(d.inMilliseconds / 1000).toStringAsFixed(2)} s';
}

String _clock(DateTime local) {
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  final ss = local.second.toString().padLeft(2, '0');
  return '$hh:$mm:$ss';
}

String _ipPair(RemoteNetworkStatus? status) {
  if (status == null) return '暂未取得';
  final local = switch (status.localIpVersion) {
    NetworkIpVersion.ipv4 => 'IPv4',
    NetworkIpVersion.ipv6 => 'IPv6',
    null => '-',
  };
  final remote = switch (status.remoteIpVersion) {
    NetworkIpVersion.ipv4 => 'IPv4',
    NetworkIpVersion.ipv6 => 'IPv6',
    null => '-',
  };
  final proto = switch (status.iceProtocol) {
    NetworkIceProtocol.udp => 'UDP',
    NetworkIceProtocol.tcp => 'TCP',
    null => '',
  };
  if (local == '-' && remote == '-' && proto.isEmpty) return '暂未取得';
  return '$local → $remote${proto.isEmpty ? '' : ' · $proto'}';
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({
    required this.label,
    required this.value,
    this.quiet = false,
    this.maxLines = 2,
  });
  final String label;
  final String value;
  final bool quiet;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              label,
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            flex: 2,
            child: Text(
              value,
              textAlign: TextAlign.end,
              maxLines: maxLines,
              overflow: TextOverflow.ellipsis,
              style: context.textTheme.bodySmall?.copyWith(
                color: quiet ? tokens.textSecondary : tokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LogEntryRow extends StatelessWidget {
  const _LogEntryRow({required this.record});
  final RemoteLogRecord record;

  @override
  Widget build(BuildContext context) {
    final duration = record.durationMs <= 0 ? '' : ' · ${record.durationMs}ms';
    final path = record.path.isEmpty ? '' : ' · ${record.path}';
    final reason = record.reason.isEmpty ? '' : ' (${record.reason})';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Text(
        '${_clock(record.at.toLocal())} · ${record.event.wire}$path$duration$reason',
        style: context.textTheme.bodySmall,
      ),
    );
  }
}
