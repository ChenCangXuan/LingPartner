/// 手机端扫描电脑配对二维码：支持实时相机、相册选图与粘贴配对串。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';

/// 打开扫码面板，返回扫到的原始配对串；取消返回 null。
Future<String?> showPartnerLinkScanDialog(
  BuildContext context, {
  MobileScannerController? controller,
  Future<String?> Function()? galleryPicker,
}) => AppCenterDialog.showBuilder<String>(
  context,
  builder: (BuildContext _) => _PartnerLinkScanDialog(
    controller: controller,
    galleryPicker: galleryPicker,
  ),
);

class _PartnerLinkScanDialog extends StatefulWidget {
  const _PartnerLinkScanDialog({this.controller, this.galleryPicker});

  final MobileScannerController? controller;
  final Future<String?> Function()? galleryPicker;

  @override
  State<_PartnerLinkScanDialog> createState() => _PartnerLinkScanDialogState();
}

class _PartnerLinkScanDialogState extends State<_PartnerLinkScanDialog> {
  MobileScannerController? _ownedController;
  bool _handled = false;
  bool _picking = false;

  MobileScannerController get _scanner =>
      widget.controller ?? (_ownedController ??= MobileScannerController());

  @override
  void dispose() {
    _ownedController?.dispose();
    super.dispose();
  }

  void _accept(String? raw) {
    if (_handled || !mounted) return;
    final String value = (raw ?? '').trim();
    if (value.isEmpty) return;
    _handled = true;
    Navigator.of(context).pop(value);
  }

  Future<void> _pickFromGallery() async {
    if (_picking || _handled) return;
    setState(() => _picking = true);
    String? raw;
    try {
      if (widget.galleryPicker != null) {
        raw = await widget.galleryPicker!();
      } else {
        final XFile? image = await ImagePicker().pickImage(
          source: ImageSource.gallery,
        );
        if (image != null) {
          final MobileScannerController analyzer = widget.controller == null
              ? MobileScannerController(autoStart: false)
              : _scanner;
          try {
            final BarcodeCapture? capture = await analyzer.analyzeImage(
              image.path,
            );
            raw = capture?.barcodes.firstOrNull?.rawValue;
          } finally {
            if (widget.controller == null) await analyzer.dispose();
          }
        }
      }
    } on Object {
      raw = null;
    } finally {
      if (mounted) setState(() => _picking = false);
    }
    if (!mounted) return;
    if (raw == null || raw.trim().isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('这张图片里没有识别到配对码。')));
      return;
    }
    _accept(raw);
  }

  Future<void> _pasteCode() async {
    if (_handled) return;
    final String? result = await AppCenterDialog.showBuilder<String>(
      context,
      builder: (BuildContext dialogContext) {
        return const _PasteCodeDialog();
      },
    );
    if (!mounted || result == null) return;
    _accept(result);
  }

  Future<void> _readClipboard() async {
    final ClipboardData? data = await Clipboard.getData('text/plain');
    final String text = data?.text?.trim() ?? '';
    if (text.isNotEmpty) _accept(text);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return AppCenterDialog(
      title: '扫描电脑上的配对码',
      subtitle: '对准电脑屏幕上的二维码，也可以从相册选择或直接粘贴',
      maxHeightFraction: AppCenterDialog.heightTall,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(context.shape.radiusLg),
            child: AspectRatio(
              aspectRatio: 1,
              child: MobileScanner(
                controller: _scanner,
                onDetect: (BarcodeCapture capture) {
                  _accept(capture.barcodes.firstOrNull?.rawValue);
                },
                errorBuilder: (BuildContext ctx, MobileScannerException error) {
                  return ColoredBox(
                    color: tokens.surfaceSunken,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.lg),
                        child: Text(
                          '相机暂时打不开，请允许相机权限，或改用相册与粘贴。',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: tokens.textSecondary),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          AppDialogActions(
            confirmLabel: '从相册选择',
            cancelLabel: '取消',
            confirmLoading: _picking,
            confirmLoadingLabel: '识别中',
            confirmKey: const ValueKey<String>('settings.partnerLink.gallery'),
            onConfirm: _pickFromGallery,
            onCancel: () => Navigator.of(context).pop(),
          ),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: <Widget>[
              Expanded(
                child: AppButton(
                  key: const ValueKey<String>('settings.partnerLink.paste'),
                  variant: AppButtonVariant.neutralText,
                  label: '粘贴配对串',
                  onPressed: _pasteCode,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          AppButton(
            key: const ValueKey<String>('settings.partnerLink.clipboard'),
            variant: AppButtonVariant.neutralText,
            label: '直接读剪贴板',
            onPressed: _readClipboard,
          ),
        ],
      ),
    );
  }
}

class _PasteCodeDialog extends StatefulWidget {
  const _PasteCodeDialog();

  @override
  State<_PasteCodeDialog> createState() => _PasteCodeDialogState();
}

class _PasteCodeDialogState extends State<_PasteCodeDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppCenterDialog(
      title: '粘贴配对串',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppInput(
            key: const ValueKey<String>('settings.partnerLink.pasteInput'),
            label: '电脑上的配对串',
            hint: '粘贴电脑配对窗口里的配对串',
            controller: _controller,
            maxLines: 4,
            minLines: 3,
          ),
          const SizedBox(height: AppSpacing.lg),
          AppDialogActions(
            confirmLabel: '使用配对串',
            onConfirm: () {
              final String trimmed = _controller.text.trim();
              if (trimmed.isEmpty) return;
              Navigator.of(context).pop(trimmed);
            },
            confirmKey: const ValueKey<String>(
              'settings.partnerLink.pasteSubmit',
            ),
          ),
        ],
      ),
    );
  }
}
