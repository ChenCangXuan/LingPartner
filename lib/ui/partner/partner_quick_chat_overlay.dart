/// 路线 B 统一快聊遮罩载体：跨应用透明浮窗与本应用内毛玻璃浮层共用。
library;

import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../app/bootstrap.dart' as boot;
import '../../app/runtime/app_runtime_container.dart';
import '../../app/runtime/home_shell_drafts.dart' as home_shell_drafts;
import '../../core/extensions/context_extension.dart';
import '../../core/platform/quick_chat_wake_channel.dart';
import '../../core/theme/partner_token_colors.dart';
import '../partner_conversation_page.dart';
import 'partner_context_anchor.dart';

/// 跨应用窗口中只显示快聊，保留主窗口原有导航栈。锁屏切换不重建对话。
class ExternalQuickChatHost extends StatefulWidget {
  const ExternalQuickChatHost({
    super.key,
    required this.child,
    this.navigationKey,
  });
  final GlobalKey<NavigatorState>? navigationKey;
  final Widget child;

  @override
  State<ExternalQuickChatHost> createState() => _ExternalQuickChatHostState();
}

class _ExternalQuickChatHostState extends State<ExternalQuickChatHost>
    with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // 退到桌面期间 Flutter 可能尚未绘制关闭帧，新的原生窗口仍需首帧回执。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          widget.navigationKey?.currentState != null &&
          AppRuntimeContainer.instance.quickChatMode.value ==
              QuickChatHostMode.externalTransparent) {
        unawaited(QuickChatWakeChannel.chatReady());
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(
    BuildContext context,
  ) => ValueListenableBuilder<QuickChatHostMode>(
    valueListenable: AppRuntimeContainer.instance.quickChatMode,
    child: widget.child,
    builder: (context, mode, main) {
      final external = mode == QuickChatHostMode.externalTransparent;
      final open = external || mode == QuickChatHostMode.inAppOverlay;
      final hidden = external || mode == QuickChatHostMode.externalDismissing;
      return Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: hidden,
            child: ExcludeFocus(excluding: open || hidden, child: main!),
          ),
          if (open)
            HeroControllerScope.none(
              child: Navigator(
                key: widget.navigationKey,
                onGenerateRoute: (_) => PageRouteBuilder<void>(
                  transitionDuration: Duration.zero,
                  reverseTransitionDuration: Duration.zero,
                  pageBuilder: (context, _, _) =>
                      ValueListenableBuilder<QuickChatHostMode>(
                        valueListenable:
                            AppRuntimeContainer.instance.quickChatMode,
                        builder: (_, current, _) {
                          final outside =
                              current == QuickChatHostMode.externalTransparent;
                          return PartnerQuickChatOverlay(
                            key: ValueKey(outside),
                            external: outside,
                            onPresented: outside
                                ? QuickChatWakeChannel.chatReady
                                : null,
                            initialDraft: AppRuntimeContainer
                                .instance
                                .quickChatInitialDraft,
                          );
                        },
                      ),
                ),
              ),
            ),
        ],
      );
    },
  );
}

/// 路线 B 快聊悬浮入口的统一容器：
/// - [external] 为 true：由透明宿主 Activity 承载，画布完全透明，透出下层任意应用；
/// - [external] 为 false：处于本应用前台非完整对话页时，叠加轻磨砂遮罩居中偏上浮起。
class PartnerQuickChatOverlay extends StatefulWidget {
  const PartnerQuickChatOverlay({
    super.key,
    required this.external,
    this.onPresented,
    this.initialDraft,
    this.initialContextAnchor,
  });

  final bool external;
  final Future<void> Function()? onPresented;
  final String? initialDraft;
  final PartnerContextAnchor? initialContextAnchor;

  @override
  State<PartnerQuickChatOverlay> createState() =>
      _PartnerQuickChatOverlayState();
}

class _PartnerQuickChatOverlayState extends State<PartnerQuickChatOverlay> {
  static const double _backdropBlurSigma = 10.0;
  static const double _inAppScrimAlpha = 0.42;

  PartnerContextAnchor? _activeAnchor;

  @override
  void initState() {
    super.initState();
    if (widget.onPresented case final ready?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.isCurrentOf(context) == true) {
          unawaited(ready());
        }
      });
    }
    _activeAnchor =
        widget.initialContextAnchor ??
        AppRuntimeContainer.instance.quickChatContextAnchor;
  }

  @override
  void didUpdateWidget(covariant PartnerQuickChatOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    final PartnerContextAnchor? next =
        widget.initialContextAnchor ??
        AppRuntimeContainer.instance.quickChatContextAnchor;
    if (next != null && next != _activeAnchor) {
      _activeAnchor = next;
    }
  }

  void _dismiss() {
    final bool hasBridge = boot.presentBridge != null;
    if (widget.external && hasBridge) {
      AppRuntimeContainer.instance.beginExternalQuickChatDismiss();
      unawaited(boot.presentBridge!.closeQuickChat());
      Timer(const Duration(milliseconds: 400), () {
        if (AppRuntimeContainer.instance.quickChatMode.value ==
            QuickChatHostMode.externalDismissing) {
          AppRuntimeContainer.instance.closeQuickChat();
        }
      });
      return;
    }
    AppRuntimeContainer.instance.closeQuickChat();
    if (widget.external) {
      unawaited(boot.presentBridge?.closeQuickChat() ?? Future<void>.value());
    }
  }

  Future<void> _expandToFull(String draft) async {
    if (widget.external && !await QuickChatWakeChannel.unlockForExpansion()) {
      return;
    }
    if (!mounted) return;
    final PartnerContextAnchor? anchor = _activeAnchor;
    AppRuntimeContainer.instance.closeQuickChat();
    home_shell_drafts.openFullConversationFromNative(
      draft,
      contextAnchor: anchor,
    );
    if (widget.external) {
      unawaited(
        boot.presentBridge?.expandQuickChatToFull(draft: draft) ??
            Future<void>.value(),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Widget conversationCard = SafeArea(
      bottom: false,
      child: PartnerConversationPage(
        key: ValueKey<String>('quick_chat_overlay_${widget.external}'),
        presentationMode: PartnerChatPresentationMode.quickOverlay,
        initialDraft: widget.initialDraft,
        initialContextAnchor: _activeAnchor,
        onContextAnchorChanged: (PartnerContextAnchor? next) {
          _activeAnchor = next;
        },
        bubbleContext: AppRuntimeContainer.instance.quickChatBubbleContext,
        onDismissOverlay: _dismiss,
        onExpandToFull: _expandToFull,
      ),
    );

    final Widget backdrop = widget.external
        ? ColoredBox(
            key: const ValueKey<String>('quick_chat_external_backdrop'),
            color: Colors.transparent,
            child: conversationCard,
          )
        : BackdropFilter(
            key: const ValueKey<String>('quick_chat_inapp_backdrop'),
            filter: ImageFilter.blur(
              sigmaX: _backdropBlurSigma,
              sigmaY: _backdropBlurSigma,
            ),
            child: ColoredBox(
              color: tokens.surfaceBase.withValues(alpha: _inAppScrimAlpha),
              child: conversationCard,
            ),
          );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (!didPop) _dismiss();
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        resizeToAvoidBottomInset: true,
        body: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _dismiss,
          child: SizedBox.expand(child: backdrop),
        ),
      ),
    );
  }
}
