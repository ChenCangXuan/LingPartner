/// 相册族（3 个工具，契约 `06` §6.3.5）。
///
/// 读的是 `MediaStore`（载体 `MediaReader`），不是文件系统——相册的语义单位是
/// 「一张媒体」，不是「一个路径」。所以 `mediaId` 是 `med_` 前缀的不透明串，
/// 不接受路径，也不返回可拼路径。
///
/// OCR 由原生侧给（`gallery_read` 的 `includeOcr`）。**默认开**：用户问「相册里
/// 那张发票多少钱」时，没有 OCR 的 `gallery_read` 等于只回了一个尺寸。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_carrier.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 构造相册三工具。
List<LocalTool> buildGalleryTools({required PhoneCarrier carrier}) {
  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.galleryList,
        family: PhoneToolFamilies.gallery,
        description: '按拍摄时间倒序列出相册里的图片与视频元数据（不含像素）。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'limit': param('integer', '返回条数，1-100，默认 20'),
          'cursor': param('string', '上一页返回的 nextCursor'),
          'from': param('string', 'ISO-8601 拍摄时间下界'),
          'to': param('string', 'ISO-8601 拍摄时间上界'),
        }),
      ),
      handler: (Map<String, Object?> args) async => carrierResult(
        await carrier.galleryList(
          limit: _limit(args, 20),
          cursor: ToolArgs.optString(args, 'cursor'),
          from: _iso(args, 'from'),
          to: _iso(args, 'to'),
        ),
      ),
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.galleryRead,
        family: PhoneToolFamilies.gallery,
        description: '读一张媒体的详情，可选带上 OCR 出的文字。本机未开文字识别时返回 gallery_ocr_unavailable，图片本身仍可正常查看。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'mediaId': param('string', '媒体 ID，前缀 med_，取自 gallery_list / gallery_search'),
            'includeOcr': param('boolean', '是否返回 OCR 文本，默认 true'),
            'maxTextChars': param('integer', 'OCR 文本最多字符数，1-2000，默认 2000'),
          },
          required: <String>['mediaId'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String mediaId = ToolArgs.needString(args, 'mediaId');
        if (!mediaId.startsWith('med_')) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'mediaId 必须以前缀 med_ 开头',
          );
        }
        final int maxChars = ToolArgs.optInt(args, 'maxTextChars') ?? 2000;
        if (maxChars < 1 || maxChars > 2000) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'maxTextChars 必须在 1-2000',
          );
        }
        final bool includeOcr = ToolArgs.optBool(args, 'includeOcr', true);
        final CarrierResult result = await carrier.galleryRead(
          mediaId: mediaId,
          includeOcr: includeOcr,
          maxTextChars: maxChars,
        );
        // `06` §6.3.5 表后注：要了 OCR 却拿不到时，工具层必须附一句可执行说明，
        // 不许只回空字符串——模型看到 text:"" 会以为「这张图没字」，而真相是
        // 「本机没有文字识别能力」，两者下一步动作完全不同。
        // 载体自己知道能力有无（`ocrAvailable`），所以判据用它的字段，不猜。
        if (includeOcr &&
            result is CarrierOk &&
            result.payload['ocrAvailable'] == false) {
          return ToolResult.softFail(
            '${PhoneToolCodes.galleryOcrUnavailable}:'
            '这张图没有可读文字层或本机未开文字识别，图片本身可正常查看',
            result.payload,
          );
        }
        return carrierResult(result);
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.gallerySearch,
        family: PhoneToolFamilies.gallery,
        description: '按关键词搜相册：只匹配相簿名与文件名，不是全文搜索，也不做图片文字识别。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'query': param('string', '关键词，1-200 字符'),
            'album': param('string', '限定相簿名，最长 120 字符'),
            'from': param('string', 'ISO-8601 拍摄时间下界'),
            'to': param('string', 'ISO-8601 拍摄时间上界'),
            'limit': param('integer', '返回条数，1-100，默认 20'),
          },
          required: <String>['query'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String query = ToolArgs.needString(args, 'query');
        if (query.length > 200) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'query 最长 200 字符',
          );
        }
        final String? album = ToolArgs.optString(args, 'album');
        if (album != null && album.length > 120) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'album 最长 120 字符',
          );
        }
        return carrierResult(
          await carrier.gallerySearch(
            query: query,
            album: album,
            from: _iso(args, 'from'),
            to: _iso(args, 'to'),
            limit: _limit(args, 20),
          ),
        );
      },
    ),
  ];
}

int _limit(Map<String, Object?> args, int fallback) {
  final int? raw = ToolArgs.optInt(args, 'limit');
  if (raw == null) return fallback;
  if (raw < 1 || raw > 100) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'limit 必须在 1-100',
    );
  }
  return raw;
}

String? _iso(Map<String, Object?> args, String name) {
  final DateTime? at = ToolArgs.optIso(args, name);
  return at?.toUtc().toIso8601String();
}
