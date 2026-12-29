import 'package:flutter/material.dart';

import '../business/file_library_item.dart';
import '../services/file_library/file_storage_service.dart';
import 'file_library_detail_page.dart';

/// 资料库列表和本机收藏共用只读详情，沿用来源的存储实例和返回位置。
Future<void> openFileLibraryDetail(
  BuildContext context, {
  required FileLibraryItem item,
  required FileStorageService storage,
}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => FileLibraryDetailPage(item: item, storage: storage),
    ),
  );
}
