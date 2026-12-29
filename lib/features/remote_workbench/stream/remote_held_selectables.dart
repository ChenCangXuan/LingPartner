/// 流式吐字期延后选区树注册门闸（对标 `dsh-go` `_HeldSelectables`）。
///
/// 在助手正文仍处于 [live] 流式增量吐字期间，截留子树向父级 `SelectionContainer`
/// 的 `Selectable` 注册调用，避免每个 token 增量触发整段选区树重建与排序掉帧；
/// 一旦用户手指按下（准备长按划词）、获得键盘焦点或流式结束（`live == false`），
/// 立即放闸把已暂存的 `Selectable` 一次性交给选区容器，长按划词零体感延迟。
library;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 流式期间暂存子节点 `Selectable` 注册的容器组件。
class RemoteHeldSelectables extends StatefulWidget {
  const RemoteHeldSelectables({
    super.key,
    required this.live,
    required this.child,
    @visibleForTesting this.onGateStateChanged,
  });

  /// 是否处于流式吐字中：为真时暂缓向上级选区容器注册。
  final bool live;
  final Widget child;

  /// 仅供测试观察门闸开合与暂存数。
  final void Function(bool open, int heldCount)? onGateStateChanged;

  @override
  State<RemoteHeldSelectables> createState() => _RemoteHeldSelectablesState();
}

class _RemoteHeldSelectablesState extends State<RemoteHeldSelectables> {
  late final _RemoteSelectableGate _gate = _RemoteSelectableGate(
    !widget.live,
    onStateChanged: widget.onGateStateChanged,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _gate.region = SelectionContainer.maybeOf(context);
    if (Focus.maybeOf(context)?.hasFocus ?? false) {
      _gate.open();
    }
  }

  @override
  void didUpdateWidget(RemoteHeldSelectables oldWidget) {
    super.didUpdateWidget(oldWidget);
    _gate.onStateChanged = widget.onGateStateChanged;
    if (!widget.live) {
      _gate.open();
    }
  }

  @override
  void dispose() {
    _gate.region = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _gate.open(),
      child: SelectionRegistrarScope(
        registrar: _gate,
        child: widget.child,
      ),
    );
  }
}

class _RemoteSelectableGate implements SelectionRegistrar {
  _RemoteSelectableGate(this._open, {this.onStateChanged});

  final Set<Selectable> _held = <Selectable>{};
  bool _open;
  void Function(bool open, int heldCount)? onStateChanged;

  SelectionRegistrar? _region;
  SelectionRegistrar? get region => _region;
  set region(SelectionRegistrar? value) {
    if (identical(value, _region)) return;
    if (_open) {
      for (final Selectable selectable in _held) {
        _region?.remove(selectable);
        value?.add(selectable);
      }
    }
    _region = value;
  }

  void open() {
    if (_open) return;
    _open = true;
    final SelectionRegistrar? target = _region;
    if (target != null && _held.isNotEmpty) {
      for (final Selectable selectable in _held) {
        target.add(selectable);
      }
      SchedulerBinding.instance.ensureVisualUpdate();
    }
    onStateChanged?.call(_open, _open ? 0 : _held.length);
  }

  @override
  void add(Selectable selectable) {
    final bool added = _held.add(selectable);
    if (_open) {
      _region?.add(selectable);
    }
    if (added) {
      onStateChanged?.call(_open, _open ? 0 : _held.length);
    }
  }

  @override
  void remove(Selectable selectable) {
    if (!_held.remove(selectable)) return;
    if (_open) {
      _region?.remove(selectable);
    }
    onStateChanged?.call(_open, _open ? 0 : _held.length);
  }
}
