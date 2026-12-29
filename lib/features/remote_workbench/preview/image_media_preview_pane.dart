/// 暗房图片画廊（128 MiB SHA-256 轮次快照冻结）与本地回环 206 音视频预览面板（总方案 §2.1 #4）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../remote_detail_widgets.dart';
import 'image_snapshots.dart';
import 'native_media_player_client.dart';
import 'page_server.dart';
import 'preview_format_classifier.dart';
import 'remote_file_preview_error.dart' show describeRemotePreviewError;
import 'webview_guard.dart';

/// 暗房图片画廊预览面板（浅色/深色主题下画布恒定深炭色 `#111214`，接管 128 MiB SHA-256 轮次快照冻结）。
class DarkroomImagePreviewPane extends StatefulWidget {
  const DarkroomImagePreviewPane({
    super.key,
    required this.client,
    required this.hostId,
    required this.sessionId,
    required this.paths,
    this.initialIndex = 0,
    this.turn = 0,
    this.initialLocalFile,
    this.snapshots,
    this.onCurrentFileReady,
  });

  /// 暗房画布恒定深炭底色（浅色/深色主题下保持一致，避免白底泛光）。
  static const Color kDarkroomBackground = Color.fromARGB(255, 17, 18, 20); // token-exempt: 暗房画布恒定深炭色，浅深双主题一致防白底泛光

  final RemoteFilePreviewClient client;
  final String hostId;
  final String sessionId;
  final List<String> paths;
  final int initialIndex;
  final int turn;
  final File? initialLocalFile;
  final ImageSnapshots? snapshots;
  final ValueChanged<File>? onCurrentFileReady;

  @override
  State<DarkroomImagePreviewPane> createState() =>
      _DarkroomImagePreviewPaneState();
}

class _DarkroomImagePreviewPaneState extends State<DarkroomImagePreviewPane> {
  late final PageController _pageController = PageController(
    initialPage: widget.initialIndex.clamp(
      0,
      math.max(0, widget.paths.length - 1),
    ),
  );
  late int _currentIndex = widget.initialIndex.clamp(
    0,
    math.max(0, widget.paths.length - 1),
  );
  final Map<int, File> _files = <int, File>{};
  final Map<int, String> _errors = <int, String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_loadIndex(_currentIndex));
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _loadIndex(int index) async {
    if (index < 0 || index >= widget.paths.length) return;
    if (_files.containsKey(index)) {
      if (index == _currentIndex) {
        widget.onCurrentFileReady?.call(_files[index]!);
      }
      return;
    }
    if (index == widget.initialIndex && widget.initialLocalFile != null) {
      final File f = widget.initialLocalFile!;
      setState(() => _files[index] = f);
      widget.onCurrentFileReady?.call(f);
      return;
    }
    final ImageSnapshots store = widget.snapshots ?? ImageSnapshots.shared;
    try {
      final File file = await store.get(
        host: widget.hostId,
        sessionId: widget.sessionId,
        turn: widget.turn,
        path: widget.paths[index],
        load: () => widget.client.readWholeBytes(
          widget.sessionId,
          widget.paths[index],
          maxBytes: ImageSnapshots.kDefaultSingleImageMaxBytes,
        ),
      );
      if (!mounted) return;
      setState(() {
        _files[index] = file;
        _errors.remove(index);
      });
      if (index == _currentIndex) widget.onCurrentFileReady?.call(file);
    } on ImageSnapshotMissing {
      if (!mounted) return;
      setState(() => _errors[index] = '这轮历史图片已从本机缓存清理');
    } on ImageSnapshotTooLarge {
      if (!mounted) return;
      setState(() => _errors[index] = '图片体积过大，建议保存后查看');
    } on Object catch (error) {
      if (!mounted) return;
      setState(
        () => _errors[index] = describeRemotePreviewError(
          error,
          fallback: '图片加载失败，请检查电脑连接后重试',
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: DarkroomImagePreviewPane.kDarkroomBackground,
      child: Stack(
        children: <Widget>[
          PhotoViewGallery.builder(
            pageController: _pageController,
            itemCount: widget.paths.length,
            backgroundDecoration: const BoxDecoration(
              color: DarkroomImagePreviewPane.kDarkroomBackground,
            ),
            onPageChanged: (int index) {
              setState(() => _currentIndex = index);
              unawaited(_loadIndex(index));
            },
            builder: (BuildContext context, int index) {
              final File? file = _files[index];
              if (file != null) {
                return PhotoViewGalleryPageOptions(
                  imageProvider: FileImage(file),
                  minScale: PhotoViewComputedScale.contained,
                  maxScale: PhotoViewComputedScale.covered * 4,
                );
              }
              final String? err = _errors[index];
              final Color darkFg = PartnerTokenColors.dark.textSecondary;
              return PhotoViewGalleryPageOptions.customChild(
                child: Center(
                  child: err != null
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              AppIcons.imageBroken,
                              color: darkFg,
                              size: AppSpacing.section,
                            ),
                            const SizedBox(height: AppSpacing.sm),
                            Text(
                              err,
                              style: PartnerTypography.fieldValue.copyWith(
                                color: darkFg,
                              ),
                            ),
                          ],
                        )
                      : CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: darkFg,
                        ),
                ),
              );
            },
          ),
          if (widget.paths.length > 1)
            Positioned(
              left: 0,
              right: 0,
              bottom: AppSpacing.lg,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                    vertical: AppSpacing.xs,
                  ),
                  decoration: BoxDecoration(
                    color: DarkroomImagePreviewPane.kDarkroomBackground
                        .withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(
                      PaletteShape.of(context).radiusLg,
                    ),
                  ),
                  child: Text(
                    '${_currentIndex + 1} / ${widget.paths.length}',
                    style: PartnerTypography.fieldValue.copyWith(
                      color: PartnerTokenColors.dark.textPrimary,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 音视频原位预览面板：Android 优先原生纹理播放 + 后台单飞首帧抽帧，不支持时平滑回退本地回环 206 流（零 JS 桥）。
class MediaPreviewPane extends StatefulWidget {
  const MediaPreviewPane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.path,
    required this.isVideo,
    this.initialLocalFile,
    this.onLocalFileReady,
    this.onSaveToDownloads,
    this.onOpenExternal,
    this.nativeMediaClient,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String path;
  final bool isVideo;
  final File? initialLocalFile;
  final ValueChanged<File>? onLocalFileReady;
  final VoidCallback? onSaveToDownloads;
  final VoidCallback? onOpenExternal;
  final NativeMediaPlayerClient? nativeMediaClient;

  @override
  State<MediaPreviewPane> createState() => _MediaPreviewPaneState();
}

class _MediaPreviewPaneState extends State<MediaPreviewPane> {
  static const int _kMaxMediaBytes = 128 * 1024 * 1024;
  static const List<double> _kSpeeds = <double>[1.0, 1.25, 1.5, 2.0];

  late final NativeMediaPlayerClient _nativeClient =
      widget.nativeMediaClient ?? NativeMediaPlayerClient.shared;

  PageServer? _server;
  Uri? _mediaUri;
  NativeMediaHandle? _nativeHandle;
  NativeMediaPlaybackState _playback = NativeMediaPlaybackState.empty;
  Uint8List? _posterBytes;
  bool _hasStartedNative = false;
  int _speedIndex = 0;
  Timer? _stateTimer;
  bool _loading = true;
  String? _statusText;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    unawaited(_prepare());
  }

  @override
  void dispose() {
    _stateTimer?.cancel();
    _stateTimer = null;
    final NativeMediaHandle? handle = _nativeHandle;
    _nativeHandle = null;
    if (handle != null) {
      unawaited(_nativeClient.close(handle.textureId));
    }
    unawaited(_server?.close());
    super.dispose();
  }

  Future<void> _prepare() async {
    setState(() {
      _loading = true;
      _errorText = null;
      _statusText = '正在缓冲媒体文件...';
    });
    try {
      final File file;
      if (widget.initialLocalFile != null) {
        file = widget.initialLocalFile!;
      } else {
        final Directory base = await getTemporaryDirectory();
        final Directory cacheDir = Directory(
          '${base.path}/dshpartner_preview_media',
        );
        file = await widget.client.materializeToFile(
          widget.sessionId,
          widget.path,
          cacheDir: cacheDir,
          maxBytes: _kMaxMediaBytes,
          onProgress: (int got, int? total) {
            if (!mounted) return;
            final String p = total != null && total > 0
                ? '${((got * 100) / total).clamp(0, 100).round()}%'
                : formatPreviewFileSize(got);
            setState(() => _statusText = '正在读取媒体 ($p)...');
          },
        );
      }
      widget.onLocalFileReady?.call(file);

      if (_nativeClient.isSupported) {
        if (widget.isVideo) {
          unawaited(_loadFirstFramePoster(file.path));
        }
        final NativeMediaHandle? handle = await _nativeClient.open(
          file.path,
          isAudio: !widget.isVideo,
        );
        if (!mounted) {
          if (handle != null) unawaited(_nativeClient.close(handle.textureId));
          return;
        }
        if (handle != null) {
          setState(() {
            _nativeHandle = handle;
            _playback = NativeMediaPlaybackState(
              positionMs: 0,
              durationMs: handle.durationMs,
              playing: false,
              completed: false,
            );
            _loading = false;
          });
          return;
        }
      }

      final String virtualPath = '/media/${previewBaseName(widget.path)}';
      final PageServer server = await PageServer.start((
        String requestedPath,
      ) async {
        if (requestedPath != virtualPath) {
          throw const RemoteFilePreviewException('MEDIA_NOT_FOUND', '媒体资源不存在');
        }
        return file;
      }, siteRoot: '/media');
      if (!mounted) {
        await server.close();
        return;
      }
      setState(() {
        _server = server;
        _mediaUri = server.urlOf(virtualPath);
        _loading = false;
      });
    } on RemoteFilePreviewException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = error.message;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = '媒体文件暂时无法播放，可保存到下载或用其他应用打开。';
      });
    }
  }

  Future<void> _loadFirstFramePoster(String localPath) async {
    final Uint8List? bytes = await _nativeClient.extractFirstFrame(localPath);
    if (!mounted || bytes == null || bytes.isEmpty) return;
    setState(() => _posterBytes = bytes);
  }

  Future<void> _toggleNativePlayPause() async {
    final NativeMediaHandle? handle = _nativeHandle;
    if (handle == null) return;
    if (_playback.playing) {
      await _nativeClient.pause(handle.textureId);
      _stopPolling();
      await _syncNativeState();
    } else {
      await _nativeClient.play(handle.textureId);
      if (mounted && !_hasStartedNative) {
        setState(() => _hasStartedNative = true);
      }
      await _syncNativeState();
      _startPolling();
    }
  }

  Future<void> _seekNative(int positionMs) async {
    final NativeMediaHandle? handle = _nativeHandle;
    if (handle == null) return;
    await _nativeClient.seek(handle.textureId, positionMs);
    await _syncNativeState();
  }

  Future<void> _cycleNativeSpeed() async {
    final NativeMediaHandle? handle = _nativeHandle;
    if (handle == null) return;
    final int next = (_speedIndex + 1) % _kSpeeds.length;
    await _nativeClient.setSpeed(handle.textureId, _kSpeeds[next]);
    if (mounted) setState(() => _speedIndex = next);
  }

  void _startPolling() {
    _stateTimer?.cancel();
    _stateTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => unawaited(_syncNativeState()),
    );
  }

  void _stopPolling() {
    _stateTimer?.cancel();
    _stateTimer = null;
  }

  Future<void> _syncNativeState() async {
    final NativeMediaHandle? handle = _nativeHandle;
    if (handle == null || !mounted) return;
    final NativeMediaPlaybackState? next = await _nativeClient.state(
      handle.textureId,
    );
    if (next == null || !mounted) return;
    if (!next.playing) _stopPolling();
    setState(() => _playback = next);
  }

  static String _formatMediaTime(int ms) {
    final int totalSeconds = (ms < 0 ? 0 : ms) ~/ 1000;
    final int minutes = totalSeconds ~/ 60;
    final int seconds = totalSeconds % 60;
    final String mm = minutes.toString().padLeft(2, '0');
    final String ss = seconds.toString().padLeft(2, '0');
    return '$mm:$ss';
  }

  Widget _buildNativePlayerBody(
    BuildContext context,
    PartnerTokenColors tokens,
    NativeMediaHandle handle,
  ) {
    final int durationMs = math.max(handle.durationMs, _playback.durationMs);
    final int positionMs = _playback.positionMs.clamp(
      0,
      math.max(1, durationMs),
    );
    final double speed = _kSpeeds[_speedIndex];
    final double aspect = handle.width > 0 && handle.height > 0
        ? handle.width / handle.height
        : 16 / 9;

    return Column(
      children: <Widget>[
        Expanded(
          child: ColoredBox(
            color: DarkroomImagePreviewPane.kDarkroomBackground,
            child: Center(
              child: handle.hasVideoSurface
                  ? AspectRatio(
                      aspectRatio: aspect,
                      child: Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          RotatedBox(
                            quarterTurns: (handle.rotation ~/ 90) % 4,
                            child: Texture(textureId: handle.textureId),
                          ),
                          if (!_hasStartedNative && _posterBytes != null)
                            Image.memory(_posterBytes!, fit: BoxFit.contain),
                        ],
                      ),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          AppIcons.audio,
                          size: AppSpacing.section + AppSpacing.md,
                          color: PartnerTokenColors.dark.textPrimary,
                        ),
                        const SizedBox(height: AppSpacing.md),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.lg,
                          ),
                          child: Text(
                            previewBaseName(widget.path),
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: PartnerTypography.fieldValue.copyWith(
                              color: PartnerTokenColors.dark.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.md,
            AppSpacing.sm,
            AppSpacing.md,
            AppSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: tokens.surfaceCard,
            border: Border(top: BorderSide(color: tokens.dividerLine)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                children: <Widget>[
                  RemoteIconAction(
                    key: const ValueKey<String>(
                      'preview.media.native.play_toggle',
                    ),
                    label: _playback.playing ? '暂停' : '播放',
                    icon: _playback.playing ? AppIcons.pause : AppIcons.play,
                    onPressed: () => unawaited(_toggleNativePlayPause()),
                  ),
                  Text(
                    _formatMediaTime(positionMs),
                    style: PartnerTypography.monoLabel(tokens.textSecondary),
                  ),
                  Expanded(
                    child: Slider(
                      activeColor: tokens.primary,
                      inactiveColor: tokens.dividerLine,
                      semanticFormatterCallback: (value) =>
                          _formatMediaTime(value.round()),
                      value: durationMs > 0 ? positionMs.toDouble() : 0.0,
                      max: durationMs > 0 ? durationMs.toDouble() : 1.0,
                      onChanged: durationMs > 0
                          ? (double v) => unawaited(_seekNative(v.round()))
                          : null,
                    ),
                  ),
                  Text(
                    _formatMediaTime(durationMs),
                    style: PartnerTypography.monoLabel(tokens.textSecondary),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  AppButton(
                    key: const ValueKey<String>(
                      'preview.media.native.speed_toggle',
                    ),
                    variant: AppButtonVariant.text,
                    size: AppButtonSize.small,
                    label:
                        '${speed == speed.roundToDouble() ? speed.toStringAsFixed(0) : speed}x',
                    onPressed: () => unawaited(_cycleNativeSpeed()),
                  ),
                ],
              ),
              if (widget.onSaveToDownloads != null ||
                  widget.onOpenExternal != null) ...<Widget>[
                const SizedBox(height: AppSpacing.xs),
                Row(
                  children: <Widget>[
                    if (widget.onSaveToDownloads != null)
                      Expanded(
                        child: AppButton(
                          variant: AppButtonVariant.secondary,
                          label: '保存到下载',
                          icon: AppIcons.download,
                          onPressed: widget.onSaveToDownloads,
                        ),
                      ),
                    if (widget.onSaveToDownloads != null &&
                        widget.onOpenExternal != null)
                      const SizedBox(width: AppSpacing.sm),
                    if (widget.onOpenExternal != null)
                      Expanded(
                        child: AppButton(
                          variant: AppButtonVariant.primary,
                          label: '用其他应用打开',
                          icon: AppIcons.externalLink,
                          onPressed: widget.onOpenExternal,
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  String _playerHtml(Uri mediaUri) {
    final String src = const HtmlEscape(HtmlEscapeMode.attribute)
        .convert(mediaUri.toString());
    const String full = '100%';
    const String audioSpan = '92%';
    final String tag = widget.isVideo
        ? '<video controls playsinline preload="metadata" style="width:$full;max-height:$full;background:#000;" src="$src"></video>'
        : '<audio controls preload="metadata" style="width:$audioSpan;" src="$src"></audio>';
    return '''
<!doctype html>
<html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
html,body{margin:0;height:$full;background:#111214;display:flex;align-items:center;justify-content:center;}
</style></head><body>$tag</body></html>''';
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (_loading) {
      return AppLoadingState(message: _statusText ?? '正在加载媒体...');
    }
    if (_nativeHandle != null) {
      return _buildNativePlayerBody(context, tokens, _nativeHandle!);
    }
    if (_errorText != null || _mediaUri == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: widget.isVideo ? AppIcons.video : AppIcons.audio,
            title: '无法直接播放',
            description: _errorText ?? '可保存到下载或用其他应用打开。',
            primaryActionLabel: widget.onOpenExternal != null
                ? '用其他应用打开'
                : '重新加载',
            onPrimaryAction: widget.onOpenExternal ?? _prepare,
            secondaryActionLabel: widget.onSaveToDownloads != null
                ? '保存到下载'
                : null,
            onSecondaryAction: widget.onSaveToDownloads,
          ),
        ),
      );
    }

    return Column(
      children: <Widget>[
        Expanded(
          child: WebViewGuard(
            viewKeyPrefix: 'dshp-media-fallback',
            pageServer: _server,
            initialData: InAppWebViewInitialData(
              data: _playerHtml(_mediaUri!),
              baseUrl: WebUri.uri(_mediaUri!),
            ),
            settings: buildGuardedWebViewSettings(
              javaScriptEnabled: false,
              supportZoom: false,
              mediaPlaybackRequiresUserGesture: false,
              allowsInlineMediaPlayback: true,
            ),
            shouldOverrideUrlLoading: (_, _) async =>
                NavigationActionPolicy.CANCEL,
          ),
        ),
        Container(
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: tokens.surfaceCard,
            border: Border(top: BorderSide(color: tokens.dividerLine)),
          ),
          child: Row(
            children: <Widget>[
              if (widget.onSaveToDownloads != null)
                Expanded(
                  child: AppButton(
                    variant: AppButtonVariant.secondary,
                    label: '保存到下载',
                    icon: AppIcons.download,
                    onPressed: widget.onSaveToDownloads,
                  ),
                ),
              if (widget.onSaveToDownloads != null &&
                  widget.onOpenExternal != null)
                const SizedBox(width: AppSpacing.sm),
              if (widget.onOpenExternal != null)
                Expanded(
                  child: AppButton(
                    variant: AppButtonVariant.primary,
                    label: '用其他应用打开',
                    icon: AppIcons.externalLink,
                    onPressed: widget.onOpenExternal,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
