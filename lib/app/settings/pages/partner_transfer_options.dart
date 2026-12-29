import 'package:flutter/material.dart';

import '../../../core/theme/app_spacing.dart';
import '../../../remote/partner_link/partner_network_preferences.dart';
import '../../../widgets/common/partner_surface.dart';

/// 仅约束这部手机在外出链路上的传输，不改变局域网、握手或授权。
class PartnerTransferOptions extends StatefulWidget {
  const PartnerTransferOptions({super.key});
  @override
  State<PartnerTransferOptions> createState() => _OptionsState();
}

class _OptionsState extends State<PartnerTransferOptions> {
  final prefs = PartnerNetworkPreferences.current;
  bool _busy = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    prefs.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _change(int? speed, int? jobs) async {
    if (_busy || speed == null || jobs == null) return;
    setState(() {
      _error = null;
      _busy = true;
    });
    final ok = await prefs.save(speed: speed, jobs: jobs);
    if (mounted) {
      setState(() {
        _busy = false;
        if (!ok) _error = '没有保存更改，请重试。';
      });
    }
  }

  Widget _option(
    String label,
    int current,
    Map<int, String> options,
    ValueChanged<int?> callback,
  ) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
    child: Row(
      children: [
        Expanded(child: Text(label)),
        DropdownButton<int>(
          value: options.containsKey(current) ? current : 0,
          onChanged: _busy ? null : callback,
          underline: const SizedBox.shrink(),
          items: [
            for (final option in options.entries)
              DropdownMenuItem(value: option.key, child: Text(option.value)),
          ],
        ),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) => PartnerDisclosure(
    title: '外出传输偏好',
    detail: prefs.kibPerSecond == 0 && prefs.concurrency == 0 ? '不限' : '自定义',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _option('大块数据限速', prefs.kibPerSecond, const {
          0: '不限',
          128: '128 KB/s',
          256: '256 KB/s',
          512: '512 KB/s',
          1024: '1 MB/s',
          2048: '2 MB/s',
          5120: '5 MB/s',
        }, (speed) => _change(speed, prefs.concurrency)),
        _option('并行传输', prefs.concurrency, const {
          0: '不限',
          1: '1 项',
          2: '2 项',
          4: '4 项',
          8: '8 项',
          16: '16 项',
        }, (jobs) => _change(prefs.kibPerSecond, jobs)),
        Text(
          _error ?? '仅影响这部手机的外出传输。同网直连不受限制，实际速度取决于网络和服务带宽。',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    ),
  );
}
