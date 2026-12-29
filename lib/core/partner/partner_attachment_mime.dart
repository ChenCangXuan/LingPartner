/// 聊天附件在两端共用的标准类型及系统选择器返回的别名。
/// 只判断文件名和选择器的声明是否相容，原件仍须逐项验证。
abstract final class PartnerAttachmentMime {
  static const workbookMime =
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  static const byExtension = {
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'xlsx': workbookMime,
    'csv': 'text/csv',
    'tsv': 'text/tab-separated-values',
    'txt': 'text/plain',
    'md': 'text/markdown',
    'markdown': 'text/markdown',
  };

  static bool accepts(String expected, String mime) {
    final declared = mime.split(';').first.trim().toLowerCase();
    return declared.isEmpty ||
        declared == expected ||
        declared == 'application/octet-stream' ||
        (expected.startsWith('text/') && declared == 'text/plain') ||
        (expected == 'text/csv' && declared == 'application/vnd.ms-excel') ||
        (expected == 'image/jpeg' && declared == 'image/jpg') ||
        (expected == workbookMime && declared == 'application/zip');
  }
}
