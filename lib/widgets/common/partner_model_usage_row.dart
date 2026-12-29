import 'package:flutter/material.dart';

import '../../core/theme/app_icons.dart';
import 'partner_model_picker.dart';
import 'partner_surface.dart';

/// 与选择面板使用同样的档位名称。没有可调档位的模型不额外标“自动”。
String modelUsageLabel(
  String provider,
  String model, {
  required String? effort,
  required bool adjustable,
}) {
  final level = switch (effort) {
    'none' || 'off' => '关闭',
    'minimal' => '最少',
    'low' => '低',
    'medium' => '中',
    'high' => '高',
    'xhigh' => '极高',
    'max' => '最高',
    null => adjustable ? '自动' : null,
    _ => effort,
  };
  return [provider, model, if (level != null) '强度 $level'].join(' · ');
}

/// 设置与负责人资料共用。名册只取摘要，整行仍打开负责人资料。
class PartnerModelUsageRow extends StatefulWidget {
  const PartnerModelUsageRow({
    super.key,
    required this.target,
    this.desktop = false,
    this.enabled = true,
    this.workspace = '',
    this.onClosed,
  }) : summary = null;

  const PartnerModelUsageRow.summary({
    super.key,
    required this.target,
    required Widget Function(String) builder,
  }) : summary = builder,
       desktop = false,
       enabled = false,
       workspace = '',
       onClosed = null;

  final PartnerModelTarget target;
  final String workspace;
  final bool desktop, enabled;
  final VoidCallback? onClosed;
  final Widget Function(String)? summary;

  @override
  State<PartnerModelUsageRow> createState() => _UsageState();
}

class _UsageState extends State<PartnerModelUsageRow> {
  late Future<_Usage?> _reading;
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    _reading = _read(widget.target);
  }

  @override
  void didUpdateWidget(PartnerModelUsageRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.target != widget.target) {
      _reading = _read(widget.target);
    }
  }

  void _retry() {
    final next = _read(widget.target);
    setState(() {
      _reading = next;
    });
  }

  Future<void> _open() async {
    if (_opening || !widget.enabled) return;
    final target = widget.target;
    _opening = true;
    try {
      FocusScope.of(context).unfocus();
      await PartnerModelPicker.openTarget(
        context,
        target.isLead && widget.workspace.isNotEmpty
            ? PartnerModelTarget.lead(
                leadId: target.id,
                leadName: '${widget.workspace} · ${target.name}',
                read: target.read,
                apply: target.apply,
                manage: target.manage,
              )
            : target,
        desktop: widget.desktop,
      );
      // 取消也可能伴随目录变化或另一端的修改，回到原页后只展示重新读到的值。
      if (!mounted || target != widget.target) return;
      _retry();
      widget.onClosed?.call();
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_Usage?>(
    future: _reading,
    builder: (context, state) {
      // 切换设备或负责人时不显示 FutureBuilder 留下的上一份数据。
      final done = state.connectionState == ConnectionState.done;
      final usage = done ? state.data : null;
      final failed = done && (state.hasError || usage == null);
      final label = usage?.label ?? (failed ? '模型暂时无法读取' : '正在读取模型…');
      if (widget.summary case final summary?) return summary(label);

      final lead = widget.target.isLead;
      final mode = usage?.mode;
      final title = lead
          ? (mode == null ? '负责人模型' : '负责人模型 · $mode')
          : '手机自己办事';
      final canEdit = usage != null && usage.readOnly == null && widget.enabled;
      final lines = [
        if (failed)
          '没能读取模型，请检查连接和授权后重试。'
        else ...[
          label,
          ?usage?.connection,
          ?usage?.readOnly,
          if (usage != null && !lead) widget.target.scope,
          if (canEdit && lead) '应用后只影响这位负责人接下来的工作。',
        ],
      ];
      return PartnerActionRow(
        icon: failed
            ? AppIcons.refresh
            : !lead
            ? AppIcons.smartphone
            : usage?.following == true
            ? AppIcons.link
            : AppIcons.aiModel,
        title: failed ? '$title · 重试' : title,
        subtitle: lines.join('\n'),
        onTap: failed && widget.enabled
            ? _retry
            : canEdit
            ? _open
            : null,
      );
    },
  );
}

typedef _Usage = ({
  String label,
  String? connection,
  String? readOnly,
  String? mode,
  bool following,
});

Future<_Usage?> _read(PartnerModelTarget target) async {
  // 读取可能在重建前失败。就地转成重试状态，避免未挂载的 FutureBuilder 泄露异常。
  try {
    return await _resolveUsage(target);
  } on Object {
    return null;
  }
}

Future<_Usage> _resolveUsage(PartnerModelTarget target) async {
  final data = await target.read(target.identity);
  if (data.target != target.identity ||
      data.version < 0 ||
      (data.following && (!target.isLead || data.selection != data.partner))) {
    throw const FormatException();
  }
  final choice = data.selection;
  final selected = data.options.where((item) => item.matches(choice));
  final option = selected.isEmpty ? null : selected.single;
  final label = switch ((choice, option)) {
    (null, _) when data.following => '伙伴尚未选择模型',
    (null, _) => data.options.isEmpty ? '暂无可选模型' : '尚未选择模型',
    (_, null) => '原模型已不在目录中',
    (final value?, final item?) => modelUsageLabel(
      item.sourceName,
      item.label,
      effort: value.effort,
      adjustable: item.efforts.isNotEmpty,
    ),
  };
  final reason = data.readOnlyReason?.trim();
  return (
    label: label,
    connection: option == null ? null : _connectionLabel(target, option),
    readOnly: reason == null && target.apply != null
        ? null
        : reason == null || reason.isEmpty
        ? '仅可查看'
        : reason,
    mode: switch ((target.isLead, data.following)) {
      (true, true) => '跟随伙伴',
      (true, false) when choice != null => '单独选择',
      _ => null,
    },
    following: data.following,
  );
}

String _connectionLabel(PartnerModelTarget target, ModelPickerOption option) {
  final restriction = option.restriction;
  final connection = option.connection;
  if (connection == ModelConnection.phoneDirect && restriction != null) {
    return restriction;
  }
  return [
    if (!target.isLead && connection == ModelConnection.unchecked)
      '手机连接待检测'
    else
      connection.label,
    if (restriction != null && restriction != connection.label) restriction,
  ].join(' · ');
}
