import 'package:flutter/foundation.dart';

import '../../core/partner/present_result.dart';
import '../../data/repositories/file_library_repository.dart';

/// scope 由宿主绑定账号、配对、伙伴与会话。批次内 slot 从 1 起，改口换 requestId。
typedef CollectionRequest = ({
  PresentSource source,
  String scope,
  String messageId,
  String requestId,
});

/// 仅接收已核实的收藏回执。配对时 id 是绑定原消息的只读凭据。
typedef CollectionOriginal = ({
  CollectionRequest request,
  int slot,
  String id,
  String sha256,
  String librarySource,
});

enum CollectionPhase {
  pending,
  saving,
  unknown,
  saved,
  reused,
  cancelled,
  sourceMissing,
  disconnected,
  failed,
  denied,
}

/// 已收藏和现在能否读取原件是两件事。
enum OriginalAccess { unavailable, allowed, missing, denied, offline }

/// 仅传当前可展示的摘要。不给摘要时不透露名称、来源、大小。
typedef CollectionSummary = ({String name, String origin, int? bytes});

@immutable
class CollectionItem {
  const CollectionItem({
    required this.phase,
    this.summary,
    this.original,
    this.acknowledgement,
    this.access = OriginalAccess.unavailable,
  });

  final CollectionPhase phase;
  final CollectionSummary? summary;
  final CollectionOriginal? original;

  /// 只有配对端已回读的逐项结果可使用。它不能用来打开本地或电脑的原件。
  final String? acknowledgement;
  final OriginalAccess access;

  static final _digest = RegExp(r'^[a-f0-9]{64}$');

  CollectionItem checked(CollectionRequest request, int slot) {
    final ref = original;
    if (phase == CollectionPhase.saved || phase == CollectionPhase.reused) {
      if (acknowledgement != null) {
        if (request.source == PresentSource.pairedDesktop &&
            ref == null &&
            access == OriginalAccess.unavailable &&
            acknowledgement == request.scope &&
            _digest.hasMatch(request.scope)) {
          return this;
        }
        return const CollectionItem(phase: CollectionPhase.unknown);
      }
      if (ref == null ||
          ref.request != request ||
          ref.slot != slot ||
          ref.id.trim().isEmpty ||
          ref.id != ref.id.trim() ||
          !_digest.hasMatch(ref.sha256) ||
          !FileLibrarySource.visible.contains(ref.librarySource)) {
        return const CollectionItem(phase: CollectionPhase.unknown);
      }
    } else if (ref != null || acknowledgement != null) {
      // 相互矛盾的状态不能用来确认写入或重试。
      return const CollectionItem(phase: CollectionPhase.unknown);
    }
    return this;
  }

  CollectionSummary? get visibleSummary {
    final value = summary;
    final unsafe = RegExp(r'[\\/\x00-\x1f]');
    if (phase == CollectionPhase.denied ||
        access == OriginalAccess.denied ||
        value == null ||
        value.name.trim().isEmpty ||
        unsafe.hasMatch(value.name) ||
        unsafe.hasMatch(value.origin)) {
      return null;
    }
    return value;
  }
}

typedef CollectionEntry = ({int slot, CollectionItem item});

/// 一条消息内的收藏请求。草稿变更必须产生新版本，回执按原件序号归属。
@immutable
final class CollectionMessage {
  CollectionMessage({
    required this.request,
    required this.revision,
    required Map<int, CollectionItem> items,
    required this.canDecide,
  }) : items = Map.unmodifiable(items) {
    if (request.scope.trim().isEmpty ||
        request.messageId.trim().isEmpty ||
        request.requestId.trim().isEmpty ||
        revision < 0 ||
        items.isEmpty ||
        items.keys.any((i) => i <= 0)) {
      throw const FormatException();
    }
  }

  final CollectionRequest request;
  final int revision;
  final Map<int, CollectionItem> items;
  final bool canDecide;
}
