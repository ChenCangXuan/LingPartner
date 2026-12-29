import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/present_result.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../router/status_tag.dart' show stripStatusBlocks;
import '../../router/text_sanitize.dart' show sanitizeUserFacingText;
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_context_anchor.dart';
import '../../ui/partner/partner_message_bubble.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_error_state.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/app_section_label.dart';
import '../desktop_dialog_fields.dart';
import '../local_rpc_types.dart';
import 'desktop_note_display.dart';

part 'desktop_history_reader.dart';
part 'desktop_history_row.dart';

/// 只读弹窗独占翻页位置和搜索词。退出后才把选中的交办交还给窗口。
Future<void> showDesktopHistory(
  BuildContext context, {
  required String persona,
  required String name,
  required Future<RpcValues> Function(String, RpcValues) request,
  required ValueChanged<PartnerContextAnchor> onOpenReference,
}) async {
  final work = await AppCenterDialog.showSteps<PartnerContextAnchor>(
    context,
    builder: (context) => _History(
      persona: persona,
      name: name.trim().isEmpty ? '伙伴' : name.trim(),
      request: request,
    ),
  );
  if (work != null && context.mounted) onOpenReference(work);
}

class _History extends StatefulWidget {
  const _History({
    required this.persona,
    required this.name,
    required this.request,
  });

  final String persona;
  final String name;
  final _Request request;

  @override
  State<_History> createState() => _HistoryState();
}

class _HistoryState extends State<_History> {
  final _input = TextEditingController();
  final _recent = _HistoryFeed();
  _HistoryFeed? _search;
  _HistoryFeed get _feed => _search ?? _recent;
  Timer? _debounce;
  _Entry? _selected;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _input.dispose();
    super.dispose();
  }

  void _filter(String value) {
    _debounce?.cancel();
    final query = value.trim();
    setState(() {
      _search = query.isEmpty ? null : _HistoryFeed.search(_recent, query);
      if (_search != null && !_feed.done) {
        _debounce = Timer(const Duration(milliseconds: 240), _load);
      }
    });
  }

  Future<void> _load() async {
    final feed = _feed;
    if (feed.loading || feed.done || _selected != null) return;
    if (feed == _search && ModalRoute.of(context)?.isActive != true) return;
    bool current() =>
        mounted &&
        (feed == _recent || feed == _search) &&
        ModalRoute.of(context)?.isActive == true;
    setState(() {
      feed.loading = true;
      feed.failed = false;
    });
    try {
      do {
        await feed.readPage(widget.persona, widget.request, current);
        if (!current()) return;
        if (feed.done ||
            _selected != null ||
            (feed.pattern == null && feed.entries.isNotEmpty)) {
          break;
        }
        // 逐页展示已找到的原话，给输入、取消和当前对话留出处理时间。
        setState(() {});
        await Future<void>.delayed(Duration.zero);
      } while (current() && _selected == null);
    } catch (_) {
      feed.failed = true;
    } finally {
      if (current()) setState(() => feed.loading = false);
    }
  }

  void _back() {
    setState(() => _selected = null);
    if (_search != null && !_feed.failed) unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    if (_selected case final entry?) return _original(entry);
    final height =
        MediaQuery.sizeOf(context).height * AppCenterDialog.heightTall;
    return AppCenterDialog(
      title: '查往来',
      subtitle: '你和${widget.name}的对话 · 仅在本机查找',
      maxHeightFraction: AppCenterDialog.heightTall,
      child: SizedBox(
        height: (height - 128).clamp(200.0, 640.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DesktopDialogInput(
              key: const ValueKey('desktop.history.search'),
              controller: _input,
              autofocus: true,
              hint: '搜索对话原文',
              prefixIcon: AppIcons.search,
              textInputAction: TextInputAction.search,
              onChanged: _filter,
              onSubmitted: (_) {
                if (_search == null) return;
                _debounce?.cancel();
                unawaited(_load());
              },
              suffixIcon: _input.text.isEmpty
                  ? null
                  : IconButton(
                      style: IconButton.styleFrom(shape: const CircleBorder()),
                      icon: const Icon(AppIcons.close, size: AppIconSize.md),
                      tooltip: '清空搜索',
                      onPressed: () {
                        _input.clear();
                        _filter('');
                      },
                    ),
            ),
            if (_feed.entries.isNotEmpty &&
                (_search != null || _feed.failed || _feed.incomplete))
              _status(),
            Expanded(child: _results()),
          ],
        ),
      ),
    );
  }

  Widget _status() {
    final feed = _feed;
    final status = [
      if (feed.pattern != null) '找到 ${feed.entries.length} 条',
      if (feed.failed)
        '更早的往来暂时无法读取'
      else if (!feed.done && feed.pattern != null)
        '正在查找更早的往来',
      if (feed.incomplete) '部分草稿暂时无法读取',
    ];
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.sm),
      child: Row(
        children: [
          Expanded(
            child: Text(
              status.join(' · '),
              style: context.textTheme.bodySmall?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
          ),
          if (feed.failed)
            AppButton(
              label: '重试',
              size: AppButtonSize.small,
              variant: AppButtonVariant.neutralText,
              onPressed: _load,
            ),
        ],
      ),
    );
  }

  Widget _results() {
    final feed = _feed;
    final rows = feed.entries;
    if (rows.isEmpty) {
      final searching = feed.pattern != null;
      return SingleChildScrollView(
        primary: false,
        child: feed.failed
            ? AppErrorState(
                title: '暂时无法读取往来',
                description: '请检查本机服务后重试。',
                onRetry: _load,
              )
            : !feed.done
            ? AppLoadingState(message: searching ? '正在查找本机对话' : '正在读取往来')
            : AppEmptyState(
                compact: true,
                icon: searching ? AppIcons.searchEmpty : AppIcons.history,
                title: feed.incomplete
                    ? '部分草稿暂时无法读取'
                    : searching
                    ? '没有找到相关对话'
                    : '还没有往来',
                description: feed.incomplete
                    ? '请稍后再试。'
                    : searching
                    ? '换个关键词试试。'
                    : '和${widget.name}聊过的话会出现在这里。',
              ),
      );
    }
    final now = DateTime.now();
    return ListView.builder(
      key: PageStorageKey(feed.position),
      primary: false,
      padding: EdgeInsets.zero,
      itemCount:
          rows.length +
          (feed.done || feed.failed || feed.pattern != null ? 0 : 1),
      itemBuilder: (context, index) {
        if (index == rows.length) {
          return Center(
            child: AppButton(
              label: '查看更早的往来',
              variant: AppButtonVariant.neutralText,
              loading: feed.loading,
              loadingLabel: '正在读取',
              onPressed: _load,
            ),
          );
        }
        final entry = rows[index];
        final period = _period(entry.at, now);
        return _HistoryRow(
          key: ValueKey(entry.id),
          name: widget.name,
          entry: entry,
          pattern: feed.pattern,
          period: index == 0 || _period(rows[index - 1].at, now) != period
              ? period
              : null,
          onOpen: () {
            _debounce?.cancel();
            setState(() => _selected = entry);
          },
        );
      },
    );
  }

  Widget _original(_Entry entry) {
    final work = entry.work;
    return AppCenterDialog(
      key: ValueKey(entry.id),
      title: '对话原文',
      subtitle: [
        entry.fromPartner ? widget.name : '我',
        ?entry.state,
        formatDetailedMessageTimestamp(entry.at),
      ].join(' · '),
      maxHeightFraction: AppCenterDialog.heightTall,
      onBack: _back,
      actions: work == null
          ? null
          : Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                label: '查看交办',
                icon: AppIcons.partnerWorkline,
                onPressed: () {
                  if (ModalRoute.isCurrentOf(context) == true) {
                    Navigator.of(context).pop(work);
                  }
                },
              ),
            ),
      child: LayoutBuilder(
        builder: (context, bounds) => PartnerMessageBubble(
          message: PartnerMessage(
            text: entry.text,
            fromPartner: entry.fromPartner,
            createdAt: entry.at,
            results: entry.results,
          ),
          loadedPack: null,
          labels: null,
          screenWidth: bounds.maxWidth,
          onOpenResult: (item) {
            if (ModalRoute.isCurrentOf(context) != true) return;
            final task = item.kind == PresentKind.task;
            Navigator.of(context).pop(
              PartnerContextAnchor(
                kind: task
                    ? PartnerContextAnchorKind.task
                    : PartnerContextAnchorKind.record,
                targetId: item.id,
                title: item.title,
                badgeLabel: task ? '我的待办' : '笔记',
              ),
            );
          },
          onConfirmCard: (_) {},
          onCancelCard: (_) {},
        ),
      ),
    );
  }
}
