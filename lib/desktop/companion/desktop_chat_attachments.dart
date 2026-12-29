import '../../remote/partner_link/partner_chat_attachment.dart';
import 'desktop_documents.dart';

/// 由已认证窗口或配对对话完成校验后在后台进程内创建。外部 JSON 不能提供授权回调。
/// 每次上传独占不可变原件，交给这一轮对话后随任务释放，不写临时目录或资料库。
final class DesktopChatUpload {
  const DesktopChatUpload({
    required this.digest,
    required this.files,
    required this.recheck,
    required this.authorizeReply,
  });

  final String digest;
  final List<PartnerChatAttachment> files;
  final Future<void> Function() recheck;
  final Future<void> Function() authorizeReply;

  Future<DesktopChatInputs> prepare() async {
    await recheck();
    final source = StringBuffer();
    final notice = StringBuffer();
    final images = <PartnerChatAttachment>[];
    // 留出原件名称和读取范围。超过上限的文件只报告受限，不悄悄截断表格。
    var remaining = 30000;
    for (final file in files) {
      final label = '${file.name}（${file.bytes.length} 字节）';
      notice.write('\n电脑已收到 · $label');
      if (file.isImage) {
        images.add(file);
        source.writeln('图片 ${images.length} · $label');
        continue;
      }
      try {
        final text = await DesktopDocuments.readAttachment(
          file.bytes,
          workbook: file.mime == PartnerChatAttachment.workbookMime,
        );
        if (text.trim().isEmpty || text.length > remaining) {
          throw const FormatException();
        }
        remaining -= text.length;
        final part = file.mime == PartnerChatAttachment.workbookMime
            ? ' · 首张工作表'
            : '';
        notice.write(part);
        source.writeln('$label$part\n$text');
      } on FormatException {
        notice.write(' · 读取受限，请精简后重发');
        source.writeln('$label · 读取受限，未提供正文，不能推断内容。');
      }
    }
    return (
      notice: notice.toString(),
      source: source.toString(),
      images: List<PartnerChatAttachment>.unmodifiable(images),
    );
  }
}

typedef DesktopChatInputs = ({
  String notice,
  String source,
  List<PartnerChatAttachment> images,
});
