import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/partner_surface.dart';
import '../desktop_dialog_fields.dart';
import '../local_rpc_types.dart';

Future<void> showDesktopPractices(
  BuildContext context, {
  required String workId,
  required Future<RpcValues> Function(String, RpcValues) request,
}) => AppCenterDialog.showSteps<void>(
  context,
  builder: (_) => _Practices(workId, request),
);

class _Practices extends StatefulWidget {
  const _Practices(this.workId, this.request);
  final String workId;
  final Future<RpcValues> Function(String, RpcValues) request;

  @override
  State<_Practices> createState() => _PracticesState();
}

class _PracticesState extends State<_Practices> {
  final _title = TextEditingController();
  final _text = TextEditingController();
  late Future<RpcValues> _data = _read();
  bool _editing = false;
  bool _busy = false;
  String? _error;
  String? _source;
  RpcValues? _item;

  @override
  void dispose() {
    _title.dispose();
    _text.dispose();
    super.dispose();
  }

  Future<RpcValues> _read([int? cursor]) => widget.request('practice.read', {
    'workId': widget.workId,
    'cursor': ?cursor,
  });

  void _edit({RpcValues? item, RpcValues? source}) => setState(() {
    _editing = true;
    _error = null;
    _item = item;
    _source = source?['text'] as String?;
    _title.text = (item?['title'] ?? source?['title'] ?? '') as String;
    _text.text = (item?['text'] ?? '') as String;
  });

  void _back() => setState(() {
    _editing = false;
    _error = null;
  });

  Future<void> _write(
    RpcValues data, {
    RpcValues? retract,
    RpcValues? replace,
  }) async {
    if (_busy) return;
    if (retract != null) {
      final confirmed = await AppConfirmDialog.show(
        context,
        title: '撤回「${retract['title']}」？',
        content:
            '以后${data['leadName']}在「${data['workspaceName']}」不再沿用这条约定。原交办仍保留。',
        confirmLabel: '撤回约定',
        cancelLabel: '返回',
        destructive: true,
        irreversible: true,
      );
      if (!mounted || confirmed != true) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.request(
        retract == null ? 'practice.save' : 'practice.retract',
        {
          'workId': widget.workId,
          'expectedVersion': data['version'],
          'operationId': const Uuid().v4(),
          'practiceId': ?(retract ?? replace)?['practiceId'],
          if (retract == null) ...{
            'title': replace?['title'] ?? _title.text.trim(),
            if (_source != null)
              'sourceText': _source
            else
              'text': _text.text.trim(),
          },
        },
      );
      if (!mounted) return;
      _editing = false;
      _data = _read();
    } on LocalRpcError catch (error) {
      _error = switch (error) {
        LocalRpcError.invalidParams => '请写一条日后通用的约定，避开临时要求、私密信息和文件路径。',
        LocalRpcError.conflict => '交办或同主题约定有变动，请重新读取后核对。',
        LocalRpcError.denied => '请先确认这件事仍由工作区的固定负责人接手。',
        _ => '暂时无法确认结果，请重新读取。',
      };
    } catch (_) {
      _error = '暂时无法确认结果，请重新读取。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _link(String label, VoidCallback tap) => AppButton(
    label: label,
    size: AppButtonSize.small,
    variant: AppButtonVariant.neutralText,
    onPressed: _busy ? null : tap,
  );

  Widget _retry() => _link('重新读取', () {
    _back();
    _data = _read();
  });

  @override
  Widget build(BuildContext context) => FutureBuilder<RpcValues>(
    future: _data,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const AppCenterDialog(
          title: '长期约定',
          child: AppLoadingState(message: '正在核对分工…'),
        );
      }
      if (snapshot.hasError) {
        return AppCenterDialog(
          title: '长期约定',
          actions: _retry(),
          child: Text(
            snapshot.error == LocalRpcError.denied
                ? '请先将最新要求交给这个工作区的固定负责人。'
                : '暂时读不到约定，请稍后重试。',
          ),
        );
      }
      final data = snapshot.requireData;
      final items = (data['items'] as List).cast<RpcValues>();
      final sources = (data['sources'] as List).cast<RpcValues>().where(
        (s) => !items.any(
          (i) =>
              i['source'] == 'requirement' &&
              i['workId'] == widget.workId &&
              i['revision'] == data['revision'] &&
              i['text'] == s['text'],
        ),
      );
      final existing =
          _item ??
          items
              .where(
                (item) =>
                    (item['title'] as String).toLowerCase() ==
                    _title.text.trim().toLowerCase(),
              )
              .firstOrNull;
      final canSave =
          _title.text.trim().runes.length >= 2 &&
          (_source != null || _text.text.trim().isNotEmpty) &&
          (_source ?? _text.text.trim()) != existing?['text'];
      return AppCenterDialog(
        key: ValueKey(_editing),
        title: !_editing
            ? '长期约定'
            : _item != null
            ? '修改约定'
            : _source != null
            ? '采纳交办原话'
            : '新增约定',
        subtitle: '${data['workspaceName']} · ${data['leadName']}',
        formWidth: true,
        maxHeightFraction: AppCenterDialog.heightTall,
        onBack: _editing && !_busy ? _back : null,
        actions: _editing
            ? AppDialogActions(
                confirmLabel: existing == null ? '设为长期约定' : '替换原约定',
                onCancel: _back,
                cancelEnabled: !_busy,
                confirmLoading: _busy,
                onConfirm: _busy || !canSave
                    ? null
                    : () => _write(data, replace: existing),
              )
            : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error case final error?) ...[
              Text(
                error,
                style: TextStyle(color: context.tokenColors.statusError),
              ),
              _retry(),
            ],
            if (_editing) ...[
              DesktopDialogInput(
                label: '事项主题',
                hint: '例如，布展预算',
                helper: '主题至少两个字。下次交办提到它时，负责人会参考这条约定。',
                controller: _title,
                maxLength: 64,
                enabled: !_busy && _item == null,
                onChanged: (_) => setState(() => _error = null),
              ),
              const SizedBox(height: AppSpacing.md),
              if (_source case final source?)
                PartnerSection(
                  title: '最新要求 · 第${data['revision']}版',
                  child: SelectableText(source),
                )
              else
                DesktopDialogInput(
                  label: '以后怎么做',
                  hint: '例如，报价先列含税总价，再列明细',
                  controller: _text,
                  maxLength: 160,
                  minLines: 2,
                  maxLines: 4,
                  enabled: !_busy,
                  onChanged: (_) => setState(() => _error = null),
                ),
              if (existing != null)
                PartnerSection(
                  title: '将替换这条约定',
                  child: Text(existing['text'] as String),
                ),
            ] else ...[
              PartnerSection(
                title: '以后沿用',
                trailing: _link('新增约定', () => _edit()),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (items.isEmpty) const Text('写下常用做法，下次交办同类事项时就不用重讲。'),
                    for (final item in items) _row(item, data),
                  ],
                ),
              ),
              if (sources.isNotEmpty)
                PartnerSection(
                  title: '从最新要求中采纳 · 第${data['revision']}版',
                  child: Column(
                    children: [
                      for (final source in sources)
                        Row(
                          children: [
                            Expanded(child: Text(source['text'] as String)),
                            _link('采纳', () => _edit(source: source)),
                          ],
                        ),
                    ],
                  ),
                ),
              if (data['cursor'] case final int cursor)
                _link(
                  '查看更多',
                  () => setState(() => _data = _more(data, cursor)),
                ),
            ],
          ],
        ),
      );
    },
  );

  Future<RpcValues> _more(RpcValues current, int cursor) async {
    final next = await _read(cursor);
    if (next['version'] != current['version']) throw LocalRpcError.conflict;
    return {
      ...next,
      for (final key in ['items', 'sources'])
        key: [...current[key] as List, ...next[key] as List],
    };
  }

  Widget _row(RpcValues item, RpcValues data) {
    final date = DateTime.fromMillisecondsSinceEpoch(item['at'] as int)
        .toString()
        .substring(0, 16);
    final work = item['workId'] == widget.workId
        ? '本次交办'
        : item['workTitle'] != null && item['workTitle'] != item['text']
        ? '「${item['workTitle']}」'
        : '此前交办';
    final from = item['source'] == 'manual'
        ? '你写下的约定'
        : '采自$work · 第${item['revision']}版';
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  item['title'] as String,
                  style: context.textTheme.titleSmall,
                ),
              ),
              _link('修改', () => _edit(item: item)),
              _link('撤回', () => _write(data, retract: item)),
            ],
          ),
          SelectableText(item['text'] as String),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '${item['needsReview'] == true ? '待核对 · ' : ''}$from · $date',
            style: context.textTheme.bodySmall?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
