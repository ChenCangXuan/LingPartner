import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/partner_link/partner_desktop_chat_protocol.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_error_state.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'partner_desktop_source.dart';

part 'partner_desktop_check_form.dart';

typedef _Data = Map<String, Object?>;
List<_Data> _rows(_Data data, String key) => (data[key] as List).cast<_Data>();

const _gap = SizedBox(height: AppSpacing.md);
const _pair = '这台电脑还没有授权“负责人只读检查”。原配对不会自动增加权限。请用本人的电脑重新扫码配对。';
const _padding = EdgeInsets.symmetric(vertical: AppSpacing.md);
String _state(_Data data) => switch (data['state']) {
  'running' => '检查中',
  'answered' => '已答复',
  'unsent' => '追问未送出',
  'failed' => '检查失败',
  'changed' => '已变更',
  _ => '待核实',
};

Future<_Data> _request(
  DesktopConversation chat,
  _Data params, {
  required bool Function() active,
  String? lead,
  String? path,
}) async {
  try {
    return await chat.check(
      params,
      active: active,
      expectedLead: lead,
      expectedPath: path,
    );
  } on PartnerLinkRefusal catch (e) {
    if (e.code == PartnerLinkCode.scopeNotGranted) return {'error': _pair};
    if (const {
      PartnerLinkCode.revoked,
      PartnerLinkCode.staleSession,
      PartnerLinkCode.crossAccount,
      PartnerLinkCode.notLinked,
    }.contains(e.code)) {
      return {'error': '配对或伙伴已变更，请返回电脑对话重新打开。'};
    }
  } on Object {
    // 连接中断和无法核对的回执都不能当作成功。
  }
  return {
    'error': switch (params['action']) {
      'start' => '没能确认是否送达。请先查看近期检查，也可以用原稿重试。',
      'follow' => '没能确认追问是否送达。请刷新核对，原稿已保留。',
      _ => '暂时无法核对电脑上的记录，请检查连接后重试。',
    },
  };
}

Widget _note(BuildContext context, String text, {bool warning = false}) => Text(
  text,
  style: context.textTheme.bodySmall?.copyWith(
    color: warning
        ? context.colorScheme.error
        : context.tokenColors.textSecondary,
  ),
);

/// 返回 true 时，由原对话页打开配对入口。
class PartnerDesktopCheckPage extends StatefulWidget {
  const PartnerDesktopCheckPage({super.key, required this.conversation});
  final DesktopConversation conversation;
  @override
  State<PartnerDesktopCheckPage> createState() => _RecentChecks();
}

class _RecentChecks extends State<PartnerDesktopCheckPage> {
  _Data? _data;
  bool _opening = false;
  bool _loadingMore = false, _more = false;
  final _items = <_Data>[];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool more = false}) async {
    if (_loadingMore || _opening) return;
    if (more) {
      setState(() => _loadingMore = true);
    } else if (_data != null) {
      setState(() => _data = null);
    }
    final result = await _request(widget.conversation, {
      'action': 'list',
      if (more) 'before': _items.last['workId'],
    }, active: () => mounted);
    if (!mounted) return;
    setState(() {
      _loadingMore = false;
      _data = result;
      if (!more || result.containsKey('error')) _items.clear();
      if (result.containsKey('error')) return;
      final page = _rows(result, 'items');
      final seen = _items.map((item) => item['workId']).toSet();
      final added = page
          .where((item) => !seen.contains(item['workId']))
          .toList();
      _items.addAll(added);
      _more =
          page.length == PartnerDesktopChatProtocol.checkListSize &&
          added.isNotEmpty;
    });
  }

  Future<void> _open([String? id]) async {
    if (_opening || _loadingMore || _data == null) return;
    _opening = true;
    final nav = Navigator.of(context);
    final chat = widget.conversation;
    _Data? created;
    if (id == null) {
      final data = _data!;
      created = await nav.push<_Data>(
        MaterialPageRoute(builder: (_) => _NewCheck(chat, data)),
      );
      if (!mounted) return;
      id = created?['workId'] as String?;
    }
    if (id != null && ModalRoute.of(context)?.isCurrent == true) {
      final workId = id;
      await nav.push<void>(
        MaterialPageRoute(
          builder: (_) => _CheckDetail(chat, workId, created, (state) {
            final i = _items.indexWhere((item) => item['workId'] == workId);
            if (mounted && i >= 0 && _items[i]['state'] != state) {
              setState(() => _items[i] = {..._items[i], 'state': state});
            }
          }),
        ),
      );
    }
    _opening = false;
    // 已展开的列表保留原顺序和滚动位置，只有新建或手动刷新才回到顶部。
    if (mounted &&
        (created != null ||
            _items.length < PartnerDesktopChatProtocol.checkListSize)) {
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    final error = data?['error'] as String?;
    final pair = error == _pair;
    return PrimaryPageScaffold(
      title: '请负责人检查',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: data == null
          ? const AppLoadingState(message: '正在读取近期检查')
          : error != null
          ? Center(
              child: SingleChildScrollView(
                child: AppErrorState(
                  title: pair ? '还没有检查权限' : '暂时无法查看检查',
                  description: error,
                  retryLabel: pair ? '去配对' : '重试',
                  onRetry: pair ? () => Navigator.pop(context, true) : _load,
                ),
              ),
            )
          : ListView(
              padding: _padding,
              children: [
                if (_rows(data, 'roots').isEmpty)
                  _note(context, '请在电脑的「工作区」中打开「手机只读检查」，添加允许检查的目录后再刷新。')
                else
                  AppButton(
                    label: '新建检查',
                    icon: AppIcons.add,
                    width: AppButtonWidth.fill,
                    onPressed: () => _open(),
                  ),
                PartnerSection(
                  title: '近期检查',
                  trailing: AppButton.iconButton(
                    iconData: AppIcons.refresh,
                    semanticLabel: '刷新近期检查',
                    onPressed: _loadingMore ? null : _load,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_items.isEmpty)
                        _note(context, '还没有检查。新建后可以在这里查看结果和追问。'),
                      for (final item in _items)
                        PartnerActionRow(
                          title: item['title'] as String,
                          subtitle:
                              '主办  ${item['leadName']}  ·  ${_state(item)}',
                          onTap: () => _open(item['workId'] as String),
                        ),
                      if (_more)
                        AppButton(
                          label: '查看更多',
                          variant: AppButtonVariant.text,
                          loading: _loadingMore,
                          onPressed: () => _load(more: true),
                        ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

class _CheckDetail extends StatefulWidget {
  const _CheckDetail(this.chat, this.workId, this.initial, this.onState);
  final ValueChanged<String> onState;
  final DesktopConversation chat;
  final String workId;
  final _Data? initial;
  @override
  State<_CheckDetail> createState() => _CheckDetailState();
}

class _CheckDetailState extends State<_CheckDetail> {
  final _draft = TextEditingController();
  _Data? _data;
  bool _busy = false;
  String? _error;
  bool _history = false;
  int? _before, _restoredTurn;
  bool _automatic = false;
  int? _submittedTurn;
  Timer? _poll;

  void _schedule() {
    _poll?.cancel();
    if (_before != null || _data?['state'] != 'running') return;
    _poll = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      final visible =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          ModalRoute.of(context)?.isCurrent == true &&
          TickerMode.valuesOf(context).enabled;
      if (!visible || _busy) {
        _schedule();
      } else {
        unawaited(_read(automatic: true));
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _data = widget.initial;
    if (_data == null) _read();
    _schedule();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _draft.dispose();
    super.dispose();
  }

  bool get _canFollow =>
      _before == null && const {'answered', 'unsent'}.contains(_data?['state']);

  Future<void> _read({
    bool follow = false,
    bool automatic = false,
    int? before,
  }) async {
    final previous = _data;
    final text = _draft.text.trim();
    if (_busy ||
        (follow &&
            (!_canFollow ||
                before != null ||
                text.isEmpty ||
                text.length > 2000 ||
                _error != null))) {
      return;
    }
    _automatic = automatic;
    _poll?.cancel();
    if (follow) {
      _submittedTurn = previous!['turn'] as int;
      FocusScope.of(context).unfocus();
    }
    setState(() {
      _busy = true;
      _error = null;
      if (before != null || _before != null) {
        _before = before;
        _data = null;
      }
    });
    final next = await _request(
      widget.chat,
      {
        'action': follow ? 'follow' : 'read',
        'workId': widget.workId,
        'before': ?before,
        if (follow) ...{
          'text': text,
          'turn': _submittedTurn,
          'sameSession': previous!['sameSession'],
        },
      },
      active: () => mounted && ModalRoute.of(context)?.isCurrent == true,
      lead: previous?['leadName'] as String?,
      path: previous?['path'] as String?,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _history = false;
      _error = next['error'] as String?;
      _data = _error == null ? next : null;
      if (_error != null || before != null) return;
      widget.onState(next['state'] as String);
      final turn = next['turn'] as int;
      final question =
          _rows(
                next,
                'lines',
              ).where((line) => line['role'] == 'user').lastOrNull?['text']
              as String?;
      final submitted = _submittedTurn;
      if (next['state'] == 'unsent' && _restoredTurn != turn) {
        // 先收到“检查中”后才得知未送出，也能找回原话。手动改过或清空的不覆盖。
        _restoredTurn = turn;
        if (_draft.text.isEmpty && question != null) _draft.text = question;
      }
      if (submitted != null && turn > submitted) {
        if (turn == submitted + 1 &&
            next['state'] != 'failed' &&
            next['state'] != 'unsent' &&
            question == _draft.text.trim()) {
          _draft.clear();
        }
        _submittedTurn = null;
      }
    });
    _schedule();
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return PrimaryPageScaffold(
      title: _before == null ? '检查详情' : '早期问答',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: data != null
          ? _result(context, data)
          : _error == null
          ? const AppLoadingState(message: '正在核对这件检查')
          : Center(
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    AppErrorState(
                      title: '暂时无法核对结果',
                      description: _error!,
                      retryLabel: '刷新核对',
                      onRetry: () => _read(before: _before),
                    ),
                    if (_before != null)
                      AppButton(label: '回到最新', onPressed: _read),
                  ],
                ),
              ),
            ),
    );
  }

  Iterable<Widget> _transcript(
    BuildContext context,
    Iterable<_Data> lines,
  ) sync* {
    for (final line in lines) {
      yield _note(context, switch (line['role']) {
        'user' => '我',
        'assistant' => 'Codex',
        _ => '提示',
      });
      yield SelectableText(line['text'] as String);
      yield _gap;
    }
  }

  Widget _result(BuildContext context, _Data data) {
    final lines = _rows(data, 'lines');
    final index = lines.lastIndexWhere((line) => line['role'] == 'user');
    final earlier = _before != null;
    final turn = data['turn'] as int;
    final count = lines.where((line) => line['role'] == 'user').length;
    final first = turn - count + 1;
    final answer = data['state'] == 'answered';
    final same = data['sameSession'] == true;
    final verified = data['verified'] == true;
    final status = earlier
        ? (first == turn ? '第 $turn 轮' : '第 $first 至 $turn 轮')
        : _state(data);
    final type = context.textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            key: ValueKey(data['turn']),
            padding: _padding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(data['title'] as String, style: type.titleLarge),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '${data['leadName']} 负责 · Codex 执行 · $status',
                  style: type.titleMedium,
                ),
                _gap,
                if (earlier)
                  ..._transcript(context, lines)
                else ...[
                  if (!answer)
                    _note(context, switch (data['state']) {
                      'unsent' => '这次追问没有送出。可编辑后再追问。',
                      'running' => 'Codex 正在检查，完成后会在这里显示答复。',
                      'changed' => '这件检查有变更，请在电脑上核对。',
                      'failed' => '本次检查失败，请在电脑上查看原因。',
                      _ => '还无法确认结果。这里只核实原检查，不会重新发起。',
                    }),
                  for (final line in lines.skip(index + 1))
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                      child: line['role'] == 'notice'
                          ? _note(context, line['text'] as String)
                          : SelectableText(
                              line['text'] as String,
                              style: type.bodyLarge,
                            ),
                    ),
                  if (index >= 0)
                    _note(context, '本轮提问  ${lines[index]['text']}'),
                  _gap,
                  _note(context, '${data['workspace']}  ·  ${data['path']}'),
                  _note(
                    context,
                    'Codex  ·  ${data['model']}  ·  ${data['effort']}',
                  ),
                  _note(context, verified ? '模型和推理强度已核实' : '模型和推理强度尚未核实'),
                  if (index > 0) ...[
                    AppButton(
                      label: _history ? '收起前文' : '查看本件近期问答',
                      variant: AppButtonVariant.text,
                      onPressed: () => setState(() => _history = !_history),
                    ),
                    if (_history) ..._transcript(context, lines.take(index)),
                  ],
                ],
                if (count > 0 && first > 1)
                  AppButton(
                    label: '查看更早问答',
                    variant: AppButtonVariant.text,
                    onPressed: _busy ? null : () => _read(before: first),
                  ),
              ],
            ),
          ),
        ),
        if (earlier)
          Row(
            children: [
              AppButton(
                label: '刷新',
                variant: AppButtonVariant.text,
                onPressed: _busy ? null : () => _read(before: _before),
              ),
              const Spacer(),
              AppButton(label: '回到最新', loading: _busy, onPressed: _read),
            ],
          )
        else if (_canFollow) ...[
          if (!same) _note(context, '原 Codex 会话已结束。追问将用本件近期问答另开只读会话。'),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: [
              Expanded(
                child: AppInput(
                  key: const ValueKey('check.follow'),
                  hint: '追问这件事',
                  controller: _draft,
                  maxLines: 3,
                  minLines: 1,
                  enabled: !_busy,
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              AppButton(
                label: same ? '追问' : '另开并追问',
                loading: _busy,
                onPressed:
                    _draft.text.trim().isEmpty ||
                        _draft.text.trim().length > 2000
                    ? null
                    : () => _read(follow: true),
              ),
            ],
          ),
          if (_draft.text.trim().length > 2000)
            _note(context, '追问请控制在 2000 字以内', warning: true),
        ] else
          AppButton(
            label: data['state'] == 'unknown' ? '核实原检查' : '刷新结果',
            loading: _busy && !_automatic,
            icon: AppIcons.refresh,
            onPressed: _read,
          ),
        _gap,
      ],
    );
  }
}
