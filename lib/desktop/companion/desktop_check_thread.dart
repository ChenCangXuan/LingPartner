part of 'desktop_tools.dart';

String _checkStatus(Object? state) => switch (state) {
  'running' => '检查中',
  'answered' => '已回答',
  'unsent' => '追问未送出',
  'failed' => '检查失败',
  'changed' => '条件已变更',
  _ => '待核实',
};

// 仅在当前桌面连接中保留草稿。相同轮次与续问方式下，人工重试沿用操作号。
class _CheckDraft {
  String text = '';
  String? notice;
  bool sending = false;
  ({String text, int turn, bool same})? attempt;
  String? operation;
  int? restoredTurn;

  String begin(String text, int turn, bool same) {
    final next = (text: text, turn: turn, same: same);
    if (next != attempt) {
      attempt = next;
      operation = const Uuid().v4();
    }
    return operation!;
  }
}

class _CheckThread extends StatefulWidget {
  const _CheckThread({
    super.key,
    required this.tools,
    required this.work,
    required this.id,
    required this.draft,
  });

  final DesktopTools tools;
  final String work, id;
  final _CheckDraft draft;

  @override
  State<_CheckThread> createState() => _CheckThreadState();
}

class _CheckThreadState extends State<_CheckThread> {
  late final _input = TextEditingController(text: widget.draft.text);
  final _focus = FocusNode();
  Timer? _timer;
  RpcValues? _data, _earlier;
  int? _before;
  RpcValues? get _shown => _before == null ? _data : _earlier;
  String? _error;
  bool _active = false, _reading = false;
  bool _pendingPages = false;
  int _serial = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_active == visible) return;
    _active = visible;
    _timer?.cancel();
    if (visible) unawaited(_refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  RpcValues get _target => {'workId': widget.work, 'linkId': widget.id};

  void _schedule() {
    _timer?.cancel();
    if (!_active || widget.tools._closed || _pendingPages || _before != null) {
      return;
    }
    final state = _data?['state'];
    if (widget.draft.sending || state == 'running' || state == 'answered') {
      _timer = Timer(const Duration(seconds: 3), _refresh);
    }
  }

  void _validate(
    RpcValues data,
    RpcValues target,
    int minimum, {
    bool receipt = false,
    int? before,
  }) {
    final turn = data['turn'];
    if (data['workId'] != target['workId'] ||
        ((!receipt || data.containsKey('linkId')) &&
            data['linkId'] != target['linkId']) ||
        turn is! int ||
        turn < minimum ||
        data['sameSession'] is! bool ||
        data['lines'] is! List ||
        !(data['lines'] as List).every(
          (line) => line is RpcValues && line['text'] is String,
        )) {
      throw LocalRpcError.invalidResult;
    }
    final lines = (data['lines'] as List).cast<RpcValues>();
    final question = lines.lastIndexWhere((line) => line['role'] == 'user');
    if (before != null) {
      final count = lines.where((line) => line['role'] == 'user').length;
      if (turn >= before || count < 1 || count > 5 || count > turn) {
        throw LocalRpcError.invalidResult;
      }
    }
    if (data['state'] == 'unsent' &&
        (turn < 2 ||
            question < 0 ||
            question == lines.length - 1 ||
            !lines
                .skip(question + 1)
                .every((line) => line['role'] == 'notice'))) {
      throw LocalRpcError.invalidResult;
    }
  }

  List<RpcValues> _recent(RpcValues data) {
    final lines = (data['lines'] as List).cast<RpcValues>();
    var turns = 0;
    for (var i = lines.length - 1; i >= 0; i--) {
      if (lines[i]['role'] == 'user' && ++turns == 5) return lines.sublist(i);
    }
    return lines;
  }

  void _apply(RpcValues data) {
    _error = null;
    // 历史页只供阅读，不更新侧栏、追问依据或草稿。
    if (_before != null) {
      _earlier = data;
      return;
    }
    if (!widget.draft.sending &&
        _data != null &&
        _input.text.isNotEmpty &&
        (data['turn'] != _data!['turn'] ||
            data['sameSession'] != _data!['sameSession'])) {
      widget.draft.notice = '检查记录已更新，请核对后再追问。';
    }
    if (widget.draft.text.isEmpty &&
        _input.text.isNotEmpty &&
        !widget.draft.sending) {
      _input.clear();
    }
    final draft = widget.draft;
    if (data['state'] == 'unsent' && draft.restoredTurn != data['turn']) {
      draft.restoredTurn = data['turn'] as int;
      if (draft.text.isEmpty && _input.text.isEmpty) {
        final question = _recent(data)
            .lastWhere((line) => line['role'] == 'user');
        _input.text = draft.text = question['text'] as String;
      }
    }
    _data = data;
    final tools = widget.tools;
    final links = tools._links[widget.work] ?? const <RpcValues>[];
    final item = links
        .where((e) => e['linkId'] == widget.id && e['check'] == true)
        .firstOrNull;
    if (item != null && item['state'] != data['state']) {
      tools._links[widget.work] = [
        for (final link in links)
          if (identical(link, item))
            {...link, 'state': data['state']}
          else
            link,
      ];
      tools.changed();
    }
  }

  Future<void> _readAnswers(
    RpcValues data,
    RpcValues target,
    int serial,
  ) async {
    bool current() => mounted && !widget.tools._closed && serial == _serial;
    var loading = false;
    final pages = await readPartnerCheckPages(data, (turn, offset) {
      if (!current() || !_active) throw LocalRpcError.invalidResult;
      if (!loading) {
        loading = true;
        _apply(data);
        setState(() => _error = '正在读取完整答复…');
      }
      return widget.tools.request('checks.chunk', {
        ...target,
        'index': turn,
        'cursor': offset,
      });
    }, previous: _shown);
    if (!current()) return;
    _apply(pages.data);
    _pendingPages = pages.pending;
    if (_pendingPages) _error = checkPagesPending;
  }

  void _page(int? before) {
    if (!_active || widget.tools._closed || widget.draft.sending) return;
    _timer?.cancel();
    _focus.unfocus();
    // 切页可打断慢轮询。迟到的原页与分段答复均由 _serial 隔离。
    setState(() {
      _before = before;
      _earlier = null;
      _pendingPages = false;
      _reading = false;
      _error = '正在读取…';
    });
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (_reading || !_active || widget.tools._closed) return;
    if (widget.draft.sending) {
      _schedule();
      return;
    }
    final serial = ++_serial;
    _reading = true;
    try {
      final target = _target;
      final before = _before;
      final data = await widget.tools.request(
        before == null ? 'tools.history' : 'checks.earlier',
        before == null ? target : {...target, 'cursor': before},
      );
      if (!mounted || widget.tools._closed || serial != _serial) return;
      if (data['error'] case final String message) {
        _error = message;
      } else {
        _validate(
          data,
          target,
          before == null ? (_data?['turn'] as int? ?? 0) : 1,
          before: before,
        );
        await _readAnswers(data, target, serial);
      }
    } catch (e) {
      if (serial == _serial) {
        _error = e == LocalRpcError.busy ? '电脑正忙，请稍后刷新。' : '暂时无法读取检查记录，请刷新核实。';
      }
    } finally {
      if (mounted && serial == _serial) {
        _reading = false;
        setState(() {});
        _schedule();
      }
    }
  }

  bool get _canFollow =>
      _before == null && const {'answered', 'unsent'}.contains(_data?['state']);

  bool get _canSend =>
      _active &&
      !widget.tools._closed &&
      !widget.draft.sending &&
      _error == null &&
      _canFollow &&
      _input.value.composing.isCollapsed &&
      _input.text.trim().isNotEmpty &&
      _input.text.trim().length <= 2000;

  Future<void> _send(RpcValues? shown) async {
    if (!_canSend ||
        shown?['turn'] != _data?['turn'] ||
        shown?['sameSession'] != _data?['sameSession']) {
      return;
    }
    // 发出追问前的刷新即使迟到，也不能覆盖本轮回执。
    _serial++;
    _reading = false;
    final draft = widget.draft;
    final text = _input.text.trim();
    final turn = _data!['turn'] as int;
    final same = _data!['sameSession'] as bool;
    final target = _target;
    final operation = draft.begin(text, turn, same);
    _timer?.cancel();
    setState(() {
      draft.sending = true;
      draft.notice = null;
    });
    try {
      final data = await widget.tools.request(
        same ? 'checks.follow' : 'checks.continue',
        {
          ...target,
          'operationId': operation,
          'expectedVersion': turn,
          'text': text,
        },
      );
      if (data['error'] case final String message) {
        draft.notice = message;
      } else {
        _validate(data, target, turn + 1, receipt: true);
        if (data['operationId'] != operation ||
            data['receiptId'] is! String ||
            (data['receiptId'] as String).isEmpty ||
            data['version'] is! int) {
          throw LocalRpcError.invalidResult;
        }
        draft.attempt = null;
        draft.notice = null;
        if (data['state'] != 'unsent' && draft.text.trim() == text) {
          draft.text = '';
          if (mounted) _input.clear();
        }
        if (mounted && !widget.tools._closed) {
          await _readAnswers(data, target, _serial);
        }
      }
    } catch (e) {
      draft.notice = switch (e) {
        LocalRpcError.busy => '电脑正忙，草稿已保留。',
        LocalRpcError.version || LocalRpcError.conflict => '检查记录已更新，请核对后再追问。',
        _ => '未能确认追问是否送达，请先核对记录。草稿已保留。',
      };
    } finally {
      draft.sending = false;
      if (mounted) {
        setState(() {});
        if (draft.notice != null) {
          _error = '正在核实检查记录…';
          unawaited(_refresh());
        } else {
          _schedule();
        }
      }
    }
  }

  KeyEventResult _key(KeyEvent event, RpcValues? shown) {
    final keys = HardwareKeyboard.instance;
    if (!_focus.hasFocus ||
        !_input.value.composing.isCollapsed ||
        keys.isShiftPressed ||
        keys.isAltPressed ||
        keys.isMetaPressed ||
        (event.logicalKey != LogicalKeyboardKey.enter &&
            event.logicalKey != LogicalKeyboardKey.numpadEnter)) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) unawaited(_send(shown));
    return KeyEventResult.handled;
  }

  Widget _composer(bool canFollow, bool same, bool short) {
    final shown = _data;
    return ValueListenableBuilder(
      valueListenable: _input,
      builder: (_, value, _) => Row(
        children: [
          Expanded(
            child: Focus(
              canRequestFocus: false,
              onKeyEvent: (_, event) => _key(event, shown),
              child: TextField(
                key: const ValueKey('desktop.check.input'),
                contextMenuBuilder: AppTextSelectionMenu.editable,
                controller: _input,
                focusNode: _focus,
                onChanged: (text) => widget.draft.text = text,
                minLines: 1,
                maxLines: short ? 2 : 4,
                textInputAction: TextInputAction.newline,
                decoration: InputDecoration(
                  hintText: '追问检查结果',
                  isDense: true,
                  errorText: value.text.trim().length > 2000
                      ? '最多 2000 字'
                      : null,
                ),
              ),
            ),
          ),
          if (canFollow) ...[
            const SizedBox(width: AppSpacing.sm),
            AppButton(
              label: widget.draft.sending
                  ? '正在发送'
                  : same
                  ? '追问'
                  : '另开并追问',
              onPressed: _canSend ? () => _send(shown) : null,
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = _shown;
    final earlier = _before != null;
    final lines = data == null ? const <RpcValues>[] : _recent(data);
    final count = lines.where((line) => line['role'] == 'user').length;
    final turn = data?['turn'] as int? ?? 0;
    final first = turn - count + 1;
    final draft = widget.draft;
    final style = context.textTheme.bodySmall?.copyWith(
      color: context.tokenColors.textSecondary,
    );
    final canFollow = _canFollow;
    final same = data?['sameSession'] == true;
    final state = earlier
        ? (first == turn ? '第 $turn 轮' : '第 $first 至 $turn 轮')
        : switch (data?['state']) {
            'unknown' => '结果待核实，刷新只查看记录，不会重跑。',
            'changed' => '检查条件已变更，无法继续追问。',
            null => '正在读取…',
            final value => _checkStatus(value),
          };
    return PartnerReadingPane(
      child: LayoutBuilder(
        builder: (context, box) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(_error ?? state, style: style)),
                if (count > 0 && first > 1)
                  AppButton(
                    label: '查看更早问答',
                    size: AppButtonSize.small,
                    variant: AppButtonVariant.neutralText,
                    onPressed: draft.sending ? null : () => _page(first),
                  ),
                if (earlier)
                  AppButton(
                    label: '回到最新',
                    size: AppButtonSize.small,
                    variant: AppButtonVariant.neutralText,
                    onPressed: () => _page(null),
                  ),
                if (!earlier || _error != null)
                  AppButton(
                    label: '刷新',
                    size: AppButtonSize.small,
                    variant: AppButtonVariant.neutralText,
                    onPressed: draft.sending ? null : _refresh,
                  ),
              ],
            ),
            Expanded(
              child: data == null
                  ? const SizedBox.shrink()
                  : KeyedSubtree(
                      key: ValueKey(_before),
                      child: _toolHistory(
                        lines,
                        name: 'Codex',
                        heading:
                            "${data['workspace']} · ${data['path']}\n${data['model']} · ${data['effort']} · ${data['verified'] == true ? '模型和推理强度已核实' : '模型和推理强度未核实'}",
                        subdued: style,
                        check: true,
                      ),
                    ),
            ),
            if (!earlier &&
                (canFollow || draft.text.isNotEmpty || draft.notice != null))
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: box.maxHeight * .55),
                child: SingleChildScrollView(
                  primary: false,
                  padding: const EdgeInsets.only(bottom: AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (draft.notice case final message?)
                        Text(message, style: style),
                      if (canFollow) ...[
                        if (!same)
                          const Text('原 Codex 会话已结束。追问将用本件近期问答另开只读会话。'),
                        Text(
                          '使用电脑上的 Codex 账号、原目录和模型，只读检查，答复会同步到手机。',
                          style: style,
                        ),
                      ],
                      if (canFollow || draft.text.isNotEmpty)
                        _composer(canFollow, same, box.maxHeight < 360),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
