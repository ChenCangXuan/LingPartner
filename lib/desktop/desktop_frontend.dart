import 'package:flutter/material.dart';

import '../ui/partner/partner_context_anchor.dart';
import 'desktop_works_page.dart';
import 'partner/desktop_partner_page.dart';
import 'personal/personal_store.dart';

/// Inputs for one signed-in desktop surface. A rebuilt window keeps the
/// editor mounted. No draft or attachment is treated as an accepted message.
@immutable
class DesktopFrontend {
  const DesktopFrontend({
    this.name,
    this.userName,
    this.allowAccountChanges = true,
    this.status,
    this.avatar,
    this.seat,
    this.history = const [],
    this.send,
    this.personal,
    this.linksFor,
    this.onOpenReference,
    this.onProfile,
    this.onReminder,
    this.onAttachments,
    this.onToggleReadAloud,
    this.readAloud = false,
    this.onConfirmCard,
    this.onCancelCard,
  });
  final String? name, userName, status;
  final bool allowAccountChanges;
  final Widget? avatar;
  final PartnerSeatVm? seat;
  final List<PartnerMessage> history;
  final DesktopPartnerSender? send;
  final DesktopPersonalStore? personal;
  final DesktopWorkLinks? Function(String workId)? linksFor;
  final ValueChanged<PartnerContextAnchor>? onOpenReference;
  final VoidCallback? onProfile, onToggleReadAloud;
  final ValueChanged<int>? onReminder, onAttachments;
  final ValueChanged<String>? onConfirmCard, onCancelCard;
  final bool readAloud;
}
