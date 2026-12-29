/// 两端（伙伴对话页 / 远控输入栏）共用的相册选图入口。
///
/// 只做一件事：把「一次选多张」这件事的**上限、画质、失败与截断口径**收在一处，
/// 两端各自把自己的附件模型（ChatStagedAttachment / RemoteAttachmentDraft）接上去，
/// 不在这里合并模型、也不在这里落库。
library;

import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';

/// 一次选图的硬上限与画质口径。
abstract final class AttachmentPickLimits {
  /// 一次最多收几张：超过就只保留前面的，后面的丢弃并明确告知。
  static const int maxImages = 9;

  /// 单张原图字节上限 32MB：超过这张不收，其余照收。
  static const int maxImageBytes = 32 * 1024 * 1024;

  /// 保留原件时单张的字节上限。
  ///
  /// 手机相册原图常见 5-20MB，高像素相机偶有 40MB 以上。取 48MB：足以覆盖
  /// 常见原件，又低于电脑端附件库的单图上限，不会出现「传上去却被拒」。
  static const int maxOriginalImageBytes = 48 * 1024 * 1024;

  /// 压缩画质：两端同一口径，避免同一张图在两边大小不一。
  static const int imageQuality = 88;

  /// 解码前的最大边长：长边超过这个值就等比缩，省内存也省上行带宽。
  static const double maxImageWidth = 2048;
}

/// 选图时对像素的处理口径。
enum AttachmentPickFidelity {
  /// 压到长边 2048、质量 88：伙伴聊天用的省流口径。
  compressed,

  /// 原样读取，不动尺寸与质量：远控要的是能取回清晰原件的那一张。
  original,
}

/// 选到的一张图（字节 + 文件名）。
class PickedImage {
  const PickedImage({required this.bytes, required this.name});

  final Uint8List bytes;
  final String name;
}

/// 一次选图的结果：收下的、以及为什么没收。
class PickedImageBatch {
  const PickedImageBatch({
    this.accepted = const <PickedImage>[],
    this.droppedTooLarge = 0,
    this.droppedOverLimit = 0,
    this.failed = false,
    this.fidelity = AttachmentPickFidelity.compressed,
  });

  final List<PickedImage> accepted;

  /// 这一批是按哪种口径读进来的。
  final AttachmentPickFidelity fidelity;

  /// 因为单张超过本次口径上限被丢掉的张数。
  final int droppedTooLarge;

  /// 因为超出一次 9 张上限被丢掉的张数。
  final int droppedOverLimit;

  /// 选图通道本身失败（权限被拒、系统相册异常等）。
  final bool failed;

  bool get isEmpty => accepted.isEmpty;

  /// 需要让用户知道的说明；没什么可说的时候返回 null，不弹无用提示。
  String? get notice {
    if (failed) {
      return '没能打开相册，稍后再试一次';
    }
    if (droppedOverLimit > 0) {
      return '一次最多 ${AttachmentPickLimits.maxImages} 张，已保留前 ${AttachmentPickLimits.maxImages} 张';
    }
    if (droppedTooLarge > 0) {
      final int ceilingMb =
          (fidelity == AttachmentPickFidelity.original
              ? AttachmentPickLimits.maxOriginalImageBytes
              : AttachmentPickLimits.maxImageBytes) ~/
          (1024 * 1024);
      return '有 $droppedTooLarge 张超过 ${ceilingMb}MB，没有收进来';
    }
    return null;
  }
}

/// 相册选图（可注入替身，测试不碰平台通道）。
class AttachmentPickService {
  const AttachmentPickService({this.picker});

  /// 固定使用的相册通道；为空时每次现建一个真实 [ImagePicker]。
  ///
  /// 有了它，测试可以构造一份「用户一次选了 N 张」的现场，
  /// 连同上限截断一起走真实分支，而不是另写一套假逻辑。
  final ImagePicker? picker;

  /// 一次选多张。
  ///
  /// [alreadyStaged] 是当前已经挂上的张数：剩余额度按「上限 - 已挂」算，
  /// 这样连着点两次相册也不会突破 9 张。
  Future<PickedImageBatch> pickImages({
    ImagePicker? picker,
    int alreadyStaged = 0,
    AttachmentPickFidelity fidelity = AttachmentPickFidelity.compressed,
  }) async {
    final int room = AttachmentPickLimits.maxImages - alreadyStaged;
    if (room <= 0) {
      return const PickedImageBatch(droppedOverLimit: 1);
    }
    final bool keepOriginal = fidelity == AttachmentPickFidelity.original;
    List<XFile> files;
    try {
      // 保留原件时两个参数都不传：平台选择器原样交付像素，不缩放不重编码。
      files = await (picker ?? this.picker ?? ImagePicker()).pickMultiImage(
        imageQuality: keepOriginal ? null : AttachmentPickLimits.imageQuality,
        maxWidth: keepOriginal ? null : AttachmentPickLimits.maxImageWidth,
      );
    } on Object {
      return const PickedImageBatch(failed: true);
    }
    if (files.isEmpty) {
      return const PickedImageBatch();
    }

    final List<PickedImage> accepted = <PickedImage>[];
    int tooLarge = 0;
    int overLimit = 0;
    for (final XFile file in files) {
      if (accepted.length >= room) {
        overLimit += 1;
        continue;
      }
      Uint8List bytes;
      try {
        bytes = await file.readAsBytes();
      } on Object {
        tooLarge += 1;
        continue;
      }
      if (bytes.isEmpty) {
        continue;
      }
      final int ceiling = keepOriginal
          ? AttachmentPickLimits.maxOriginalImageBytes
          : AttachmentPickLimits.maxImageBytes;
      if (bytes.length > ceiling) {
        tooLarge += 1;
        continue;
      }
      accepted.add(PickedImage(bytes: bytes, name: _normalizeName(file.name)));
    }
    return PickedImageBatch(
      accepted: accepted,
      droppedTooLarge: tooLarge,
      droppedOverLimit: overLimit,
      fidelity: fidelity,
    );
  }

  /// 文件名归一：空名字补一个可读的默认名，扩展名统一小写。
  static String _normalizeName(String raw) {
    final String trimmed = raw.trim();
    final String base = trimmed.isEmpty
        ? 'image_${DateTime.now().millisecondsSinceEpoch}.jpg'
        : trimmed;
    final int dot = base.lastIndexOf('.');
    if (dot <= 0 || dot == base.length - 1) {
      return base;
    }
    return base.substring(0, dot) + base.substring(dot).toLowerCase();
  }
}
