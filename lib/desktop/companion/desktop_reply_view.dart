import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/partner_link/partner_reply.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/partner_surface.dart';
import '../local_rpc_types.dart';

/// 放在当前事项详情内。revision 取 work.watch 的游标，收到答复也会变化。
/// onContinue 只聚焦本机原事项的输入框，不把回答送入输入框或发给工具。
///
///     DesktopReplyPanel(
///       request: launch.request, workId: detail['workId'] as String,
///       version: detail['version'] as int, revision: boardCursor,
///       onContinue: composerFocus.requestFocus,
///     )
class DesktopReplyPanel extends StatefulWidget {
  const DesktopReplyPanel({
    super.key,
    required this.request,
    required this.workId,
    required this.version,
    this.revision,
    this.onContinue,
  });

  final Future<RpcValues> Function(String, RpcValues) request;
  final String workId;
  final int version;
  final int? revision;
  final VoidCallback? onContinue;

  @override
  State<DesktopReplyPanel> createState() => _DesktopReplyPanelState();
}

class _DesktopReplyPanelState extends State<DesktopReplyPanel> {
  final _draft = TextEditingController();
  RpcValues? _view;
  String? _error;
  bool _expanded = false;
  bool _busy = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(DesktopReplyPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workId != widget.workId ||
        oldWidget.version != widget.version) {
      _view = null;
      _draft.clear();
      _load();
    } else if (oldWidget.revision != widget.revision && !_busy) {
      _load();
    }
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  Future<void> _load({bool ask = false}) async {
    final token = ++_generation;
    final cursor = widget.revision;
    final id = widget.workId;
    final version = widget.version;
    final hash = _view?['payloadHash'];
    final text = _draft.text.trim();
    final request = widget.request;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (ask) {
        if (hash is! String ||
            !PartnerQuestion.validText(text, question: true)) {
          _error = text.isEmpty ? '请先写下希望手机回答的问题。' : '请缩短问题并检查特殊字符。';
          return;
        }
        final op = const Uuid().v4();
        final receipt = await request('phone.ask', {
          'operationId': op,
          'workId': id,
          'expectedVersion': version,
          'payloadHash': hash,
          'text': text,
        });
        if (!mounted || token != _generation) return;
        if (receipt['receiptId'] != op ||
            receipt['operationId'] != op ||
            receipt['version'] != version) {
          throw LocalRpcError.invalidResult;
        }
      }
      final view = await request('phone.questions', {'workId': id});
      if (!mounted || token != _generation) return;
      if (view['workId'] != id || view['version'] != version) {
        throw LocalRpcError.conflict;
      }
      if (ask || hash != view['payloadHash']) _draft.clear();
      _view = view;
    } on Object catch (error) {
      if (!mounted || token != _generation) return;
      _view = null;
      _draft.clear();
      _error = error == LocalRpcError.conflict
          ? '这件事或配对已经变化，请刷新后核对。'
          : ask
          ? '未能确认提问，请先刷新查看。'
          : '请确认已配对手机，并已允许查看工作。';
    } finally {
      if (mounted && token == _generation) {
        setState(() => _busy = false);
        // 窗口刷新时若有新回执到达，按最新游标再读一次。
        if (cursor != widget.revision) await _load();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final view = _view;
    final items =
        (view?['items'] as List?)?.cast<RpcValues>() ?? const <RpcValues>[];
    final latest = items.firstOrNull;
    return PartnerSection(
      title: '手机问答',
      trailing: AppButton.iconButton(
        iconData: AppIcons.refresh,
        semanticLabel: '刷新手机问答',
        onPressed: _busy ? null : () => _load(),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error case final message?) Text(message, style: type.bodySmall),
          if (_busy && view == null) const Text('正在读取手机问答…'),
          if (latest != null) ...[
            _entry(context, latest),
            if (latest['answer'] != null &&
                latest['stale'] == false &&
                widget.onContinue != null)
              Align(
                alignment: Alignment.centerLeft,
                child: AppButton(
                  label: '继续这件事',
                  variant: AppButtonVariant.secondary,
                  onPressed: _busy ? null : widget.onContinue,
                ),
              ),
            if (items.length > 1)
              AppButton(
                label: _expanded ? '收起之前的问答' : '之前的问答',
                variant: AppButtonVariant.neutralText,
                onPressed: () => setState(() => _expanded = !_expanded),
              ),
            if (_expanded)
              for (final item in items.skip(1)) _entry(context, item),
          ],
          if (view?['available'] == false)
            const Text('这件事当前不在手机可回答的工作列表中。')
          else if (view?['payloadHash'] != null) ...[
            AppInput(
              controller: _draft,
              enabled: !_busy,
              minLines: 1,
              maxLines: 3,
              maxLength: PartnerQuestion.questionLimit,
              label: '留给手机的问题',
              hint: '例如，人数按 30 还是 32？',
            ),
            Text('只把你写的问题交给已配对的手机。回答会留在这里，不会修改要求或批准操作。', style: type.bodySmall),
            const SizedBox(height: AppSpacing.sm),
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                label: '发到手机',
                loading: _busy,
                onPressed: _busy ? null : () => _load(ask: true),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _entry(BuildContext context, RpcValues item) {
    final type = Theme.of(context).textTheme;
    final stale = item['stale'] == true;
    final answer = item['answer'] as String?;
    String time(String field) =>
        DateTime.fromMillisecondsSinceEpoch(item[field] as int)
            .toString()
            .substring(0, 16);
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '第${item['rev']}版 · ${time('askedAt')}${stale ? ' · 已失效' : ''}',
            style: type.bodySmall,
          ),
          SelectableText(item['text'] as String, style: type.bodyLarge),
          if (answer != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text('手机回答 · ${time('answeredAt')}', style: type.bodySmall),
            SelectableText(answer, style: type.bodyLarge),
          ] else if (!stale)
            Text('等手机回答。请在手机的“电脑上的交办”里查看问题。', style: type.bodySmall),
        ],
      ),
    );
  }
}
