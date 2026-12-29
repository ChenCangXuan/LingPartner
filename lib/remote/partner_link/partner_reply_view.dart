import 'package:flutter/material.dart';

import '../../app/settings/settings_rows.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_input.dart';
import 'partner_link_base.dart';
import 'partner_link_transport.dart';
import 'partner_reply.dart';
import 'partner_work_preview.dart';

/// 放在“电脑上的交办”已授权工作列表下方。按需读取，避免和工作预览争用监听器。
///
///     PartnerReplyCard(preview: pairedPreview, work: loadedWork)
///
/// 标题只取手机已经获准读取的同一工作列表，问答帧不附带电脑正文。
class PartnerReplyCard extends StatefulWidget {
  const PartnerReplyCard({
    super.key,
    required this.preview,
    this.work,
    this.connector = const PartnerLinkTcpTransportConnector(),
  });

  final PartnerWorkPreview preview;
  final WorkPreview? work;
  final PartnerLinkTransportConnector connector;

  @override
  State<PartnerReplyCard> createState() => _PartnerReplyCardState();
}

class _PartnerReplyCardState extends State<PartnerReplyCard>
    with WidgetsBindingObserver {
  final _draft = TextEditingController();
  List<PartnerQuestion>? _items;
  String? _editing, _message;
  bool _busy = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _reset() {
    _generation++;
    _busy = false;
    _items = null;
    _editing = _message = null;
    _draft.clear();
  }

  @override
  void didUpdateWidget(PartnerReplyCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.preview.credential.isSameCredential(
          oldWidget.preview.credential,
        ) ||
        widget.preview.service != oldWidget.preview.service) {
      _reset();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      setState(_reset);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _draft.dispose();
    super.dispose();
  }

  Future<void> _request([PartnerQuestion? question]) async {
    if (_busy) return;
    final text = _draft.text.trim();
    if (question != null && !PartnerQuestion.validText(text, question: false)) {
      setState(() => _message = text.isEmpty ? '请先写下回答。' : '请缩短回答并检查特殊字符。');
      return;
    }
    final token = _generation;
    final replies = PartnerReplies(widget.preview);
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      if (question == null) {
        final rows = await replies.list(widget.connector);
        if (!mounted || token != _generation) return;
        _items = rows;
      } else {
        final at = await replies.answer(widget.connector, question, text);
        if (!mounted || token != _generation) return;
        _items = [
          for (final item in _items!)
            if (item.id == question.id)
              PartnerQuestion.parse(replies.pair, {
                ...item.toJson(),
                'answeredAt': at,
              })
            else
              item,
        ];
        _editing = null;
        _draft.clear();
      }
    } on PartnerReplyFailure catch (error) {
      if (!mounted || token != _generation) return;
      _reset();
      _message = error == PartnerReplyFailure.stale
          ? '这道问题已失效，请重新查看。'
          : '电脑已收到另一条回答，原回答已保留。';
    } on Object catch (error) {
      if (!mounted || token != _generation) return;
      if (question == null ||
          error is! PartnerLinkRefusal ||
          !const {
            PartnerLinkCode.unavailable,
            PartnerLinkCode.expired,
          }.contains(error.code)) {
        _reset();
      }
      _message = question == null
          ? '未能读取问题，请检查配对和电脑连接。'
          : '未收到电脑确认。请检查配对和连接，再核对回答。';
    } finally {
      if (mounted) {
        if (token == _generation) _busy = false;
        setState(() {});
      }
    }
  }

  @override
  Widget build(BuildContext context) => SettingsCard(
    title: '电脑发来的问题',
    rows: [
      if (_message case final message?)
        Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Text(message),
        ),
      if (_items?.isEmpty == true)
        const Padding(
          padding: EdgeInsets.all(AppSpacing.md),
          child: Text('当前没有问题。'),
        ),
      for (final item in _items ?? const <PartnerQuestion>[])
        _row(context, item),
      if (_editing == null)
        SettingsRow(
          icon: AppIcons.refresh,
          title: _busy
              ? '正在核对…'
              : _items == null
              ? '查看电脑提问'
              : '刷新问题',
          onTap: _busy ? null : () => _request(),
        ),
    ],
    footnote: '回答只补充到原事项。不会修改要求、批准操作或启动执行。',
  );

  Widget _row(BuildContext context, PartnerQuestion item) {
    final title = widget.work?.items
        .where((w) => w.workId == item.workId)
        .firstOrNull
        ?.title;
    final editing = _editing == item.id;
    final at = item.answeredAt;
    final type = Theme.of(context).textTheme;
    return Padding(
      key: ValueKey(item.id),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            [?title, '第${item.rev}版', _time(item.askedAt)].join(' · '),
            style: type.bodySmall,
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(item.text, style: type.bodyLarge),
          const SizedBox(height: AppSpacing.sm),
          if (at != null)
            Text('电脑已收到 · ${_time(at)}', style: type.bodySmall)
          else if (editing) ...[
            AppInput(
              controller: _draft,
              enabled: !_busy,
              autofocus: true,
              minLines: 1,
              maxLines: 4,
              maxLength: PartnerQuestion.answerLimit,
              label: '你的回答',
              hint: '回复到电脑上的这件事',
            ),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: AppSpacing.sm,
              children: [
                AppButton(
                  label: '取消',
                  variant: AppButtonVariant.neutralText,
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _editing = _message = null;
                          _draft.clear();
                        }),
                ),
                AppButton(
                  label: '发送回答',
                  loading: _busy,
                  onPressed: _busy ? null : () => _request(item),
                ),
              ],
            ),
          ] else if (_editing == null)
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                label: '回答',
                size: AppButtonSize.small,
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _editing = item.id;
                        _message = null;
                      }),
              ),
            ),
        ],
      ),
    );
  }

  String _time(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms).toString().substring(0, 16);
}
