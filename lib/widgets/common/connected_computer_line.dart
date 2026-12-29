import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/partner_link/partner_link_transport.dart';
import '../../remote/partner_link/partner_work_preview.dart';

/// 可见时才测量。名称、路径和耗时来自同一条通过本次身份核验的连接。
class ConnectedComputerLine extends StatefulWidget {
  const ConnectedComputerLine({super.key, required this.preview});
  final PartnerWorkPreview preview;
  @override
  State<ConnectedComputerLine> createState() => _ComputerLineState();
}

class _ComputerLineState extends State<ConnectedComputerLine>
    with WidgetsBindingObserver {
  PartnerLinkSample? _last;
  bool _failed = false, _reading = false, _visible = false;
  Timer? _timer;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      unawaited(_read());
    } else {
      _timer?.cancel();
    }
  }

  @override
  void didUpdateWidget(ConnectedComputerLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.preview.credential.isSameCredential(
      widget.preview.credential,
    )) {
      _epoch++;
      _last = null;
      _failed = false;
      _reading = false;
      unawaited(_read());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_read());
    } else {
      _timer?.cancel();
    }
  }

  Future<void> _read() async {
    final phase = WidgetsBinding.instance.lifecycleState;
    if (!_visible ||
        _reading ||
        phase != null && phase != AppLifecycleState.resumed) {
      return;
    }
    final epoch = ++_epoch;
    _reading = true;
    _timer?.cancel();
    PartnerLinkSample? result;
    try {
      result = await widget.preview.measure(
        const PartnerLinkTcpTransportConnector(),
      );
    } on Object {
      // 断开后不继续展示旧测速值。
    }
    if (!mounted || epoch != _epoch) return;
    setState(() {
      _last = result;
      _failed = result == null;
      _reading = false;
    });
    if (_visible) {
      _timer = Timer(const Duration(seconds: 20), () => unawaited(_read()));
    }
  }

  @override
  void dispose() {
    _epoch++;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sample = _last;
    final c = context.tokenColors;
    final ms = sample?.roundTrip.inMilliseconds;
    final label = ms == null
        ? null
        : ms == 0
        ? '<1 ms'
        : '$ms ms';
    final detail = sample == null
        ? _failed
              ? '暂时无法测量 · 点按重试'
              : '正在核对电脑…'
        : '${sample.label}  ·  $label';
    return Tooltip(
      message: sample == null ? '重新测量' : '${sample.name} · 已认证连接的往返耗时，含电脑响应',
      child: InkWell(
        onTap: () => unawaited(_read()),
        borderRadius: BorderRadius.circular(context.shape.radiusXs),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: DefaultTextStyle(
            style: Theme.of(context).textTheme.bodySmall!
                .copyWith(color: c.textSecondary),
            child: Row(
              children: [
                Icon(
                  AppIcons.partnerComputer,
                  size: AppIconSize.sm,
                  color: c.textSecondary,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    sample?.name ?? '配对电脑',
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(detail),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
