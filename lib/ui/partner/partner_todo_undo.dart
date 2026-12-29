import 'dart:async';

import 'package:flutter/material.dart';

import '../../widgets/common/app_button.dart';

/// 回执过期后收起撤销入口，重建、切页和翻看历史都只用原来的截止时间。
class PartnerTodoUndo extends StatefulWidget {
  const PartnerTodoUndo({super.key, required this.until, required this.onUndo});
  final DateTime until;
  final Future<void> Function() onUndo;
  @override
  State<PartnerTodoUndo> createState() => _PartnerTodoUndoState();
}

class _PartnerTodoUndoState extends State<PartnerTodoUndo> {
  Timer? _expiry;
  bool _busy = false;
  bool _expired = false;
  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(PartnerTodoUndo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.until != oldWidget.until) _arm();
  }

  void _arm() {
    _expiry?.cancel();
    final left = widget.until.difference(DateTime.now());
    _expired = left <= Duration.zero;
    if (!_expired) {
      _expiry = Timer(left, () {
        if (mounted) setState(() => _expired = true);
      });
    }
  }

  @override
  void dispose() {
    _expiry?.cancel();
    super.dispose();
  }

  Future<void> _undo() async {
    if (_busy || _expired) return;
    if (!DateTime.now().isBefore(widget.until)) {
      setState(() => _expired = true);
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.onUndo();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => _expired
      ? const SizedBox.shrink()
      : AppButton(
          size: AppButtonSize.small,
          variant: AppButtonVariant.neutralText,
          label: '撤销本次',
          onPressed: _busy ? null : _undo,
        );
}
