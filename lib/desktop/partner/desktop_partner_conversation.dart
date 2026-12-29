import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/config/app_icon_settings.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';

import '../../present/pack_prefs.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_collection.dart' show CollectionOpen;
import '../../ui/partner/partner_context_anchor.dart';
import '../../ui/partner/partner_message_bubble.dart';
import '../../ui/partner/partner_todo_preview.dart' show PartnerTodoEdit;
import '../../ui/partner/partner_todo_undo.dart';
import '../../ui/partner/partner_message_list.dart';
import '../../ui/partner/partner_seat_badge.dart';
import '../../widgets/common/chat_reading_edges.dart';

/// The same reading surface can occupy a full window or a narrow side pane.
class DesktopPartnerConversation extends StatefulWidget {
  const DesktopPartnerConversation({
    super.key,
    required this.messages,
    required this.empty,
    required this.onProfile,
    required this.onQuote,
    this.compact = false,
    this.floating = false,
    this.name,
    this.status,
    this.avatar,
    this.seat,
    this.onOpenReference,
    this.openCollection,
    this.onConfirmCard,
    this.onCancelCard,
    this.onUndoBatch,
    this.todoEdit,
  });

  final List<PartnerMessage> messages;
  final Widget empty;
  final VoidCallback onProfile;
  final ValueChanged<String> onQuote;
  final bool compact;
  final bool floating;
  final String? name;
  final String? status;
  final Widget? avatar;
  final PartnerSeatVm? seat;
  final ValueChanged<PartnerContextAnchor>? onOpenReference;
  final CollectionOpen? openCollection;
  final ValueChanged<String>? onConfirmCard;
  final ValueChanged<String>? onCancelCard;
  final Future<void> Function(String)? onUndoBatch;
  final PartnerTodoEdit? Function(PartnerMessage message)? todoEdit;

  @override
  DesktopPartnerConversationState createState() =>
      DesktopPartnerConversationState();
}

class DesktopPartnerConversationState
    extends State<DesktopPartnerConversation> {
  final _list = GlobalKey<PartnerMessageListState>();
  final _viewportKey = GlobalKey();
  final _headerKey = GlobalKey();
  double _headerBottom = 0;
  bool _measuring = false;

  // 与手机共用阅读区坐标。状态行显隐、姓名换行或窗口缩放后重新实测。
  void _measureHeader() {
    if (_measuring) return;
    _measuring = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measuring = false;
      if (!mounted) return;
      final bottom = chatReadingHeaderBottom(
        _viewportKey.currentContext,
        _headerKey.currentContext,
      );
      if (bottom != null && (bottom - _headerBottom).abs() > .5) {
        setState(() => _headerBottom = bottom);
      }
    });
  }

  final _scroll = ScrollController();
  final _away = ValueNotifier(false);
  late final _reading = PartnerScrollKernel(
    _scroll,
    bottomTolerance: 0.5,
    readHistoryLayout: () => _list.currentState?.readingLayoutVersion,
    onAwayChanged: (away) => _away.value = away,
  );

  @override
  void initState() {
    super.initState();
    _reading.attach();
    if (widget.messages.isNotEmpty) showLatest();
  }

  @override
  void didUpdateWidget(DesktopPartnerConversation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.messages.isNotEmpty && widget.messages != oldWidget.messages) {
      _reading.scrollToBottomIfPinned();
    }
  }

  void showLatest() => _reading.scrollToBottom();

  @override
  void dispose() {
    _reading.detach();
    _scroll.dispose();
    _away.dispose();
    super.dispose();
  }

  void _unavailable(String _) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('电脑还不能处理这条确认，请回到原对话操作。')));
  }

  void _locate(String quote) {
    for (final message in widget.messages.reversed) {
      if (message.text.contains(quote) && message.fromPartner) {
        _list.currentState?.scrollToMessage(message.stableTimestampKey);
        return;
      }
    }
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('当前对话中找不到这段原文。')));
  }

  Widget _history(double width) {
    Widget bubble(
      BuildContext context,
      PartnerMessage message, {
      bool seamAbove = false,
      bool seamBelow = false,
    }) {
      final receipt = message.todoReceipt;
      final undo = widget.onUndoBatch;
      return PartnerMessageBubble(
        message: message,
        todoEdit: widget.todoEdit?.call(message),
        receiptAction: receipt == null || undo == null
            ? null
            : PartnerTodoUndo(
                key: ValueKey((receipt.id, receipt.until)),
                until: DateTime.fromMillisecondsSinceEpoch(receipt.until),
                onUndo: () => undo(receipt.id),
              ),
        loadedPack: widget.seat?.loadedPack,
        labels: widget.seat?.pack,
        screenWidth: width,
        onConfirmCard: widget.onConfirmCard ?? _unavailable,
        onCancelCard: widget.onCancelCard ?? _unavailable,
        onTapContextAnchor: widget.onOpenReference,
        openCollection: widget.openCollection,
        canOpenCollection: (target) =>
            widget.openCollection != null &&
            target.request == message.collection?.request,
        onQuote: widget.onQuote,
        onJumpToQuotedMessage: _locate,
        seamAbove: seamAbove,
        seamBelow: seamBelow,
      );
    }

    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        if (notification.depth == 0 && _scroll.hasClients) {
          final position = _scroll.position;
          _reading.onListMetrics(position);
          // 展开原件、回执或笔记时，列表内容会在消息更新后继续变高。
          // 只让原本贴底且没有滚动操作的读者看到最新操作区。
          if (position.extentAfter > 0) {
            _reading.scrollToBottomAfterViewportResize();
          }
        }
        return false;
      },
      child: PartnerMessageList(
        key: _list,
        messages: widget.messages,
        streamingBuilder: null,
        bubbleBuilder: bubble,
        seamBubbleBuilder: bubble,
        scrollController: _scroll,
        statusBarTop: 0,
        topClearanceOverride: math.max(
          PartnerChatMetrics.topOverlayClearance(0),
          _headerBottom,
        ),
        topFadeRecoveryBottom: _headerBottom,
        // The dock occupies its own row and never covers the last bubble.
        composerHeight: AppSpacing.lg,
        trailingReadingSpace: 0,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, bounds) {
        final short = bounds.maxHeight < 340;
        final top = widget.floating
            ? AppSpacing.pageMargin
            : short
            ? AppSpacing.sm
            : widget.compact
            ? AppSpacing.lg
            : AppSpacing.xl;
        final narrow = bounds.maxWidth < 300;
        final seat = ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: (bounds.maxWidth - (narrow ? 112 : 160)).clamp(
              72.0,
              220.0,
            ),
          ),
          child: DesktopPartnerSeat(
            name: widget.name,
            status: widget.status,
            avatar: widget.avatar,
            seat: widget.seat,
            onTap: widget.onProfile,
          ),
        );
        if (widget.messages.isEmpty) {
          return Center(
            child: SingleChildScrollView(
              primary: false,
              padding: EdgeInsets.symmetric(vertical: top),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  seat,
                  SizedBox(height: short ? AppSpacing.md : AppSpacing.xl),
                  widget.empty,
                ],
              ),
            ),
          );
        }
        _measureHeader();
        return Stack(
          key: _viewportKey,
          fit: StackFit.expand,
          children: [
            ClipRect(child: _history(bounds.maxWidth)),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: ValueListenableBuilder(
                valueListenable: _away,
                builder: (context, visible, _) => PartnerScrollToBottomButton(
                  visible: visible,
                  onTap: showLatest,
                ),
              ),
            ),
            Positioned(
              top: top,
              left: 0,
              right: 0,
              child: Center(
                child: NotificationListener<SizeChangedLayoutNotification>(
                  onNotification: (_) {
                    _measureHeader();
                    return false;
                  },
                  child: SizeChangedLayoutNotifier(
                    key: _headerKey,
                    child: seat,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The runtime supplies a resolved seat. Before setup, show only the app mark.
class DesktopPartnerSeat extends StatelessWidget {
  const DesktopPartnerSeat({
    super.key,
    required this.onTap,
    this.name,
    this.status,
    this.avatar,
    this.seat,
  });

  final VoidCallback onTap;
  final String? name;
  final String? status;
  final Widget? avatar;
  final PartnerSeatVm? seat;

  @override
  Widget build(BuildContext context) {
    final vm = seat;
    final label = name?.trim() ?? '';
    // 快聊和主窗口共用完整页的席位。窗口宽度与按钮尺寸不决定头像档位。
    final size = vm?.seatSize ?? PartnerSeatSize.large;
    final diameter = size.fullPageDiameterDp;
    final overlap = size.fullPageOverlapDp;
    // 只有连名字都没有时才回落到全局徽标；徽标内部固定读 PartnerCopy，
    // 一旦这里有名字就必须用这份名字，不能换成另一位伙伴的。
    if (vm != null && avatar == null && label.isEmpty) {
      return PartnerSeatBadge(
        vm: PartnerSeatVm(
          state: vm.state,
          tier: vm.tier,
          pack: vm.pack,
          loadedPack: vm.loadedPack,
          hidden: vm.hidden,
          statusLabel: status ?? vm.statusLabel,
          seatSize: size,
          streaming: vm.streaming,
        ),
        phaseStatus: const AlwaysStoppedAnimation<String?>(null),
        onTap: onTap,
        onLongPress: null,
      );
    }
    final colors = context.tokenColors;
    final hint = (status ?? vm?.statusLabel ?? '').trim();
    final fill = AppElevation.floatingControlFill(context, colors);
    final mark = context.isDarkMode
        ? AppIconVariant.night
        : AppIconVariant.paper;
    return Tooltip(
      message: '伙伴信息',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(diameter),
          child: Stack(
            alignment: Alignment.topCenter,
            children: [
              Container(
                key: const ValueKey<String>('desktop.partner.seatBubble'),
                margin: EdgeInsets.only(top: diameter - overlap),
                padding: const EdgeInsets.fromLTRB(
                  PartnerChatMetrics.seatNamePadH,
                  PartnerChatMetrics.seatNamePadV,
                  PartnerChatMetrics.seatNamePadH,
                  PartnerChatMetrics.seatNamePadV,
                ),
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(
                    PartnerChatMetrics.seatNameRadius,
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      key: const ValueKey<String>('desktop.partner.seatName'),
                      label.isEmpty ? '灵伙伴' : label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: PartnerChatMetrics.seatNameFontSize,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (hint.isNotEmpty)
                      Text(
                        hint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: PartnerChatMetrics.seatStatusFontSize,
                        ),
                      ),
                  ],
                ),
              ),
              Container(
                key: const ValueKey<String>('desktop.partner.seat'),
                width: diameter,
                height: diameter,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: avatar == null && label.isNotEmpty
                      ? colors.primaryTint1
                      : fill,
                  shape: BoxShape.circle,
                ),
                // 头像按席位直径等比落进圆里：换档时裁切比例与圆径一致，
                // 不会因为原件固定 82 而在大档留边、小档出框。
                child: avatar == null
                    ? (label.isEmpty
                          ? Image.asset(
                              mark.previewAsset,
                              fit: BoxFit.cover,
                              cacheWidth: 192,
                              excludeFromSemantics: true,
                            )
                          : Center(
                              child: Text(
                                label.characters.first,
                                style: context.textTheme.headlineSmall
                                    ?.copyWith(color: colors.primaryText),
                              ),
                            ))
                    : FittedBox(
                        key: const ValueKey<String>(
                          'desktop.partner.seatAvatar',
                        ),
                        fit: BoxFit.contain,
                        child: avatar,
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
