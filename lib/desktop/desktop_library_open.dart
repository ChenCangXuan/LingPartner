part of 'desktop_library.dart';

const _collectionListLimit = 100;
const _collectionPageLimit = 500;
final _collectionReceiptId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _collectionReceiptDigest = RegExp(r'^[a-f0-9]{64}$');

/// 从桌面收藏回执打开资料库里精确对应的原件。
///
/// 只读：按稳定编号分页核对目录，缺件、已删、来源不符或摘要、大小、版本
/// 不一致时不会按同名资料替代。验证通过后复用 [_SavedPreview] 的实际预览、
/// 分段读取与内容验真，并放在共用弹窗里；关闭后回到原对话。每个异步点及
/// 打开前都会复核 [current]。
Future<CollectionOpenResult> openDesktopCollectionDetail(
  BuildContext context,
  CollectionOriginal target,
  bool Function() current, {
  required DesktopNotesConnection connection,
}) async {
  if (target.request.source != PresentSource.desktop ||
      !_validCollectionReceipt(target) ||
      !context.mounted ||
      !current()) {
    return CollectionOpenResult.denied;
  }

  _SavedMaterial? match;
  var offset = 0;
  for (var page = 0; page < _collectionPageLimit; page++) {
    final RpcValues reply;
    try {
      reply = await connection.request('library.list', {
        'cursor': offset,
        'limit': _collectionListLimit,
      });
    } on Object catch (error) {
      if (!context.mounted || !current()) return CollectionOpenResult.denied;
      return _collectionLookupFailure(error);
    }
    if (!context.mounted || !current()) return CollectionOpenResult.denied;
    final rows = reply['items'];
    final next = reply['cursor'];
    if (rows is! List ||
        rows.length > _collectionListLimit ||
        (next != null && (next is! int || next <= offset))) {
      return CollectionOpenResult.failed;
    }
    for (final raw in rows) {
      if (raw is! RpcValues || raw['attachmentId'] is! String) {
        return CollectionOpenResult.failed;
      }
      if (raw['attachmentId'] != target.id) continue;
      final checked = _checkCollectionRow(raw, target);
      final failure = checked.result;
      if (failure != null) return failure;
      match = checked.item;
      break;
    }
    if (match != null) break;
    if (next == null) return CollectionOpenResult.missing;
    offset = next as int;
  }
  final item = match;
  if (item == null) return CollectionOpenResult.failed;
  if (!context.mounted || !current()) return CollectionOpenResult.denied;

  final window =
      MediaQuery.sizeOf(context).height -
      MediaQuery.paddingOf(context).vertical;
  const chrome =
      PartnerTheme.sizeTouchTarget +
      AppSpacing.md +
      AppSpacing.sm +
      AppSpacing.xl;
  final available = window * AppCenterDialog.heightTall - chrome;
  final height = available < AppSpacing.xl * 16
      ? AppSpacing.xl * 16
      : available;
  await AppCenterDialog.showWithTitle<void>(
    context,
    title: '资料预览',
    maxHeightFraction: AppCenterDialog.heightTall,
    child: SizedBox(
      height: height,
      child: _SavedPreview(
        key: ObjectKey(item),
        connection: connection,
        item: item,
        onBack: null,
        current: current,
      ),
    ),
  );
  if (!context.mounted || !current()) return CollectionOpenResult.denied;
  return CollectionOpenResult.closed;
}

bool _validCollectionReceipt(CollectionOriginal target) {
  final request = target.request;
  return target.slot > 0 &&
      _collectionReceiptId.hasMatch(target.id) &&
      _collectionReceiptDigest.hasMatch(target.sha256) &&
      FileLibrarySource.visible.contains(target.librarySource) &&
      request.scope.trim().isNotEmpty &&
      request.messageId.trim().isNotEmpty &&
      request.requestId.trim().isNotEmpty;
}

({_SavedMaterial? item, CollectionOpenResult? result}) _checkCollectionRow(
  RpcValues raw,
  CollectionOriginal target,
) {
  if (raw.containsKey('deletedAt') && raw['deletedAt'] != null) {
    return (item: null, result: CollectionOpenResult.missing);
  }
  if (raw['deleted'] == true) {
    return (item: null, result: CollectionOpenResult.missing);
  }
  final source = raw['source'];
  if (source != null) {
    if (source is! String) {
      return (item: null, result: CollectionOpenResult.failed);
    }
    if (!FileLibrarySource.visible.contains(source) ||
        source != target.librarySource) {
      return (item: null, result: CollectionOpenResult.denied);
    }
  }
  final archive = raw['archiveStatus'];
  if (archive != null) {
    if (archive is! String) {
      return (item: null, result: CollectionOpenResult.failed);
    }
    if (archive != 'hot') {
      return (item: null, result: CollectionOpenResult.unavailable);
    }
  }
  if (raw.containsKey('version')) {
    final version = raw['version'];
    if (version is! int || version < 1) {
      return (item: null, result: CollectionOpenResult.failed);
    }
  }
  final item = _SavedMaterial.parse(raw);
  if (item == null) {
    return (item: null, result: CollectionOpenResult.failed);
  }
  final file = item.file;
  if (file.id != target.id) {
    return (item: null, result: CollectionOpenResult.missing);
  }
  if (file.size <= 0 || file.hash.isEmpty) {
    return (item: null, result: CollectionOpenResult.missing);
  }
  if (file.size > DesktopNoteFile.maxBytes) {
    return (item: null, result: CollectionOpenResult.unavailable);
  }
  if (file.hash != target.sha256) {
    return (item: null, result: CollectionOpenResult.missing);
  }
  return (item: item, result: null);
}

CollectionOpenResult _collectionLookupFailure(Object error) => switch (error) {
  LocalRpcError.denied ||
  LocalRpcError.forbidden ||
  LocalRpcError.identity => CollectionOpenResult.denied,
  LocalRpcError.disconnected ||
  LocalRpcError.timeout ||
  LocalRpcError.unavailable => CollectionOpenResult.offline,
  _ => CollectionOpenResult.failed,
};
