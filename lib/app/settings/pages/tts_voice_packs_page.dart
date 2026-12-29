/// 离线语音包页：下载、启用、移除、从本地导入（契约 `08` §8.20.4）。
///
/// ## 这一页为什么不在设置二级页的闭集里
///
/// 它不是新的设置页，是从「朗读」卡里点进来的详情页——和角色包页一样，
/// 属于某个设置项的展开。所以走 [SettingsPageShell] 拿到统一顶栏与返回，
/// 但不占用底栏与设置首页的十六个入口。
///
/// ## 一次只装一个
///
/// 下载是几十兆的流，同时装两个只会互相抢带宽、也让进度条说不清是哪一只。
/// 正在装的那一行显示进度，其余行的按钮暂不可点。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/tts/tts_models.dart';
import '../../../core/tts/tts_read_aloud_controller.dart';
import '../../../core/tts/voice_pack_installer.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_toast.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 本地文件选择用的原生通道名。
///
/// 用的是角色包导入那条既有的「把 zip 落到临时目录、回一个路径」的方法。
/// 它只负责挑文件与落盘，不绑定角色包语义，所以这里直接复用而不是新开
/// 一个原生方法——新方法要改 Android 侧，而这一波不动原生代码。
const MethodChannel _docPickerChannel = MethodChannel(
  'dshpartner/documentPicker',
);

String _formatMegabytes(int bytes) {
  if (bytes <= 0) return '大小未知';
  final double mb = bytes / (1024 * 1024);
  if (mb < 0.1) return '< 0.1 MB';
  return '${mb.toStringAsFixed(1)} MB';
}

/// 离线语音包管理页。
class TtsVoicePacksPage extends StatefulWidget {
  const TtsVoicePacksPage({super.key, this.installer, this.onPickZipPath});

  /// 仅供测试注入；缺省用真实安装器。
  final VoicePackInstaller? installer;

  /// 仅供测试注入；缺省走原生文件选择。
  final Future<String?> Function()? onPickZipPath;

  @override
  State<TtsVoicePacksPage> createState() => _TtsVoicePacksPageState();
}

class _TtsVoicePacksPageState extends State<TtsVoicePacksPage> {
  late final VoicePackInstaller _installer =
      widget.installer ?? VoicePackInstaller();

  List<InstalledVoicePack> _installed = const <InstalledVoicePack>[];
  VoicePackCatalog? _catalog;

  bool _loading = true;
  bool _catalogFailed = false;
  bool _importing = false;

  /// 这台设备上挑不了本地文件（原生通道没接上）。
  ///
  /// 不为它造假成功，也不假装按钮能点：把原因写在按钮旁边，
  /// 在线下载那条路照常可用。
  bool _pickerUnavailable = false;

  /// 正在下载的包 id；null 表示没有下载在跑。
  String? _busyPackId;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    TtsReadAloudController.shared.settings.addListener(_onTtsSettingsChanged);
    unawaited(TtsReadAloudController.shared.initialize());
    unawaited(_reload());
  }

  @override
  void dispose() {
    TtsReadAloudController.shared.settings.removeListener(
      _onTtsSettingsChanged,
    );
    // 自己造的安装器自己释放；注入的归调用方。
    if (widget.installer == null) _installer.dispose();
    super.dispose();
  }

  void _onTtsSettingsChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _reload() async {
    if (mounted) setState(() => _loading = true);
    final List<InstalledVoicePack> installed = await _installer.installed();
    final VoicePackCatalog? catalog = await _installer.fetchCatalog();
    if (!mounted) return;
    setState(() {
      _installed = installed;
      _catalog = catalog;
      _catalogFailed = catalog == null;
      _loading = false;
    });
  }

  Future<void> _install(VoicePackEntry entry) async {
    if (_busyPackId != null) return;
    setState(() {
      _busyPackId = entry.packId;
      _progress = 0;
    });
    final VoicePackInstallResult result = await _installer.install(
      entry,
      onProgress: (double value) {
        if (!mounted || _busyPackId != entry.packId) return;
        setState(() => _progress = value);
      },
    );
    if (!mounted) return;
    setState(() {
      _busyPackId = null;
      _progress = 0;
    });
    switch (result.outcome) {
      case VoicePackInstallOutcome.installed:
      case VoicePackInstallOutcome.upToDate:
        await _reload();
        if (!mounted) return;
        AppToast.show(
          context,
          message: '已装好${entry.label}',
          type: ToastType.success,
        );
      case VoicePackInstallOutcome.networkError:
        AppToast.show(context, message: '没连上，过一会儿再试', type: ToastType.warning);
      case VoicePackInstallOutcome.integrityError:
        AppToast.show(
          context,
          message: '下载的内容不完整，请重试',
          type: ToastType.warning,
        );
      case VoicePackInstallOutcome.invalidLayout:
        AppToast.show(
          context,
          message: '这个包里没有可用的声音文件',
          type: ToastType.warning,
        );
      case VoicePackInstallOutcome.busy:
        break;
    }
  }

  Future<void> _importLocal() async {
    if (_importing || _busyPackId != null) return;
    setState(() => _importing = true);
    try {
      String? pickedPath;
      if (widget.onPickZipPath != null) {
        pickedPath = await widget.onPickZipPath!();
      } else {
        try {
          final Map<dynamic, dynamic>? reply = await _docPickerChannel
              .invokeMapMethod<dynamic, dynamic>('pickPetZip');
          if (reply != null && reply['ok'] == true && reply['path'] is String) {
            pickedPath = reply['path'] as String;
          }
        } on MissingPluginException {
          if (mounted) setState(() => _pickerUnavailable = true);
          pickedPath = null;
        } on PlatformException {
          pickedPath = null;
        }
      }
      if (pickedPath == null || pickedPath.isEmpty) return;
      final VoicePackInstallResult result = await _installer.importZip(
        pickedPath,
      );
      if (!mounted) return;
      if (result.ok) {
        await _reload();
        if (!mounted) return;
        AppToast.show(context, message: '语音包已导入', type: ToastType.success);
      } else {
        AppToast.show(
          context,
          message: '这个压缩包里没有可用的声音文件',
          type: ToastType.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  /// 试听：用当前这套设置念一句，让用户先听听这个包是什么动静。
  ///
  /// 走的是和真实朗读同一条链路（同一个控制器、同一套回退），所以听到的
  /// 就是装好之后真念出来的样子，不是另配一段录音。
  Future<void> _preview(InstalledVoicePack pack) async {
    final TtsReadAloudController tts = TtsReadAloudController.shared;
    final String sourceId = 'voicepack:${pack.packId}';
    if (tts.isSpeakingSource(sourceId)) {
      await tts.stop();
      return;
    }
    // 试听要听的是这个包：先把启用项切到它，否则念的还是别的声音。
    final String? active = tts.settings.value.activeVoicePackId;
    if (active != pack.packId) {
      await tts.setActiveVoicePackId(pack.packId);
      if (mounted) setState(() {});
    }
    await tts.toggle(
      TtsPlayRequest(
        text: '你好，我是你的伙伴。这段话用来试听离线语音包的声音。',
        sourceId: sourceId,
        kind: TtsPlayKind.manual,
        origin: TtsPlayOrigin.partner,
        engineOverride: TtsEnginePreference.forceOffline,
      ),
    );
  }

  Future<void> _activate(String packId) async {
    await TtsReadAloudController.shared.setActiveVoicePackId(packId);
    if (!mounted) return;
    setState(() {});
    AppToast.show(context, message: '已改用这个声音', type: ToastType.success);
  }

  Future<void> _delete(InstalledVoicePack pack) async {
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '移除这个语音包',
      content: '移除后将无法用这个声音离线朗读。需要时可重新安装。',
      confirmLabel: '移除',
      cancelLabel: '先留着',
    );
    if (confirmed != true || !mounted) return;
    final bool removed = await _installer.delete(pack.packId);
    if (!mounted) return;
    if (!removed) {
      AppToast.show(context, message: '没能删掉，请稍后再试', type: ToastType.warning);
      return;
    }
    // 删掉的正是在用的那个：把启用项清空，否则离线朗读会指向不存在的包。
    final String? active =
        TtsReadAloudController.shared.settings.value.activeVoicePackId;
    if (active == pack.packId) {
      await TtsReadAloudController.shared.setActiveVoicePackId(null);
    }
    await _reload();
  }

  bool _isInstalled(String packId) =>
      _installed.any((InstalledVoicePack p) => p.packId == packId);

  @override
  Widget build(BuildContext context) {
    final String? active =
        TtsReadAloudController.shared.settings.value.activeVoicePackId;
    return SettingsPageShell(
      title: '离线语音包',
      child: SettingsPageBody(
        children: <Widget>[
          const SettingsHeading('已安装'),
          if (_loading)
            const SettingsCaption('正在看本地有哪些声音…', live: true)
          else if (_installed.isEmpty)
            AppEmptyState(
              compact: true,
              title: '还没有离线声音',
              description: _installer.hasCatalog
                  ? '下载或导入语音包，没网也能朗读。'
                  : '从下方导入语音包，没网也能朗读。',
            )
          else
            for (final pack in _installed)
              Column(
                key: ValueKey<String>('ttsPacks.installed.${pack.packId}'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SettingsInfoRowStacked(
                    label: _displayNameOf(pack),
                    value: _packFacts(pack),
                  ),
                  Wrap(
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      AppButton(
                        key: ValueKey<String>(
                          'ttsPacks.preview.${pack.packId}',
                        ),
                        label: '试听',
                        variant: AppButtonVariant.ghost,
                        size: AppButtonSize.small,
                        onPressed: () => unawaited(_preview(pack)),
                      ),
                      if (pack.packId == active)
                        Text(
                          '在用',
                          style: context.textTheme.bodySmall?.copyWith(
                            color: context.tokenColors.primaryText,
                          ),
                        )
                      else ...[
                        AppButton(
                          label: '启用',
                          size: AppButtonSize.small,
                          onPressed: () => unawaited(_activate(pack.packId)),
                        ),
                        AppButton(
                          label: '移除',
                          variant: AppButtonVariant.neutralText,
                          size: AppButtonSize.small,
                          onPressed: () => unawaited(_delete(pack)),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  const SettingsRule(),
                ],
              ),
          const SizedBox(height: AppSpacing.xl),
          Row(
            children: <Widget>[
              const Expanded(child: SettingsHeading('在线语音包')),
              if (_installer.hasCatalog)
                AppButton(
                  label: '刷新',
                  variant: AppButtonVariant.ghost,
                  size: AppButtonSize.small,
                  loading: _loading,
                  onPressed: () => unawaited(_reload()),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_loading)
            const SettingsCaption('正在取清单…', live: true)
          else if (_catalog == null || _catalogFailed)
            SettingsInfoRowStacked(
              label: _installer.hasCatalog ? '没取到清单' : '此版本没有在线语音目录',
              value: _installer.hasCatalog
                  ? '可能是网络不太稳，点上面的刷新再试一次。'
                  : '可以从本地导入语音包。',
            )
          else
            for (final VoicePackEntry entry in _catalog!.packs) ...<Widget>[
              _catalogEntry(entry, active),
              const SizedBox(height: AppSpacing.md),
            ],
          const SizedBox(height: AppSpacing.xl),
          const SettingsHeading('从本地导入'),
          SettingsCaption(
            _pickerUnavailable
                ? (_installer.hasCatalog
                      ? '这台设备上暂时挑不了文件，可以使用上方的在线下载。'
                      : '文件选择器不可用，请启用系统文件管理器后重试。')
                : '压缩包里要有声音文件和音色表，缺一个都装不上。',
          ),
          const SizedBox(height: AppSpacing.sm),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: AppButton(
              key: const ValueKey<String>('ttsPacks.importZip'),
              label: _pickerUnavailable ? '暂时不可用' : '选择压缩包',
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
              iconData: AppIcons.folderUp,
              loading: _importing,
              loadingLabel: '导入中',
              onPressed: _importing || _pickerUnavailable
                  ? null
                  : () => unawaited(_importLocal()),
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          const SettingsHeading('来源与许可'),
          SettingsCaption(_attributionLine()),
        ],
      ),
    );
  }

  Widget _catalogEntry(VoicePackEntry entry, String? active) {
    final tokens = context.tokenColors;
    final bool installed = _isInstalled(entry.packId);
    final bool downloading = _busyPackId == entry.packId;
    final bool blocked = _busyPackId != null && !downloading;
    return Column(
      key: ValueKey<String>('ttsPacks.catalog.${entry.packId}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsPair(
          label: Text(entry.label, style: context.textTheme.titleMedium),
          reading: installed
              ? Text(
                  entry.packId == active ? '在用' : '已下载',
                  style: context.textTheme.bodySmall?.copyWith(
                    color: tokens.primaryText,
                  ),
                )
              : AppButton(
                  key: ValueKey<String>('ttsPacks.download.${entry.packId}'),
                  label: '下载',
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  loading: downloading,
                  onPressed: blocked || downloading
                      ? null
                      : () => unawaited(_install(entry)),
                ),
        ),
        if (entry.description.isNotEmpty) SettingsCaption(entry.description),
        if (downloading) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          LinearProgressIndicator(
            value: _progress <= 0 ? null : _progress,
            color: tokens.primaryText,
            backgroundColor: tokens.dividerLine,
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            _progress <= 0 ? '正在下载…' : '已下载 ${(_progress * 100).round()}%',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: tokens.textSecondary),
          ),
        ],
        SettingsCaption(_entryFacts(entry)),
        const SizedBox(height: AppSpacing.sm),
        const SettingsRule(),
      ],
    );
  }

  /// 包在界面上的名字：已装的包只有 id，把它翻成人能读的样子。
  String _displayNameOf(InstalledVoicePack pack) {
    final VoicePackCatalog? catalog = _catalog;
    if (catalog != null) {
      for (final VoicePackEntry entry in catalog.packs) {
        if (entry.packId == pack.packId) return entry.label;
      }
    }
    return _humanizePackId(pack.packId);
  }

  String _packFacts(InstalledVoicePack pack) {
    final String size = _formatMegabytes(pack.bytes);
    if (pack.speakerCount > 0) {
      return '$size · ${pack.speakerCount} 个音色';
    }
    return size;
  }

  String _entryFacts(VoicePackEntry entry) {
    final List<String> parts = <String>[];
    if (entry.zipBytes > 0) parts.add(_formatMegabytes(entry.zipBytes));
    if (entry.speakers > 0) parts.add('${entry.speakers} 个音色');
    if (entry.sampleRate > 0) {
      parts.add('${(entry.sampleRate / 1000).toStringAsFixed(1)} kHz');
    }
    if (entry.license.isNotEmpty) parts.add(entry.license);
    return parts.isEmpty ? '大小未知' : parts.join(' · ');
  }

  String _attributionLine() {
    final VoicePackCatalog? catalog = _catalog;
    if (catalog == null || catalog.packs.isEmpty) {
      return '语音包由各自的作者发布，安装后在本地离线使用，不会把你的对话传出去。';
    }
    final List<String> sources = <String>[];
    for (final VoicePackEntry entry in catalog.packs) {
      if (entry.source.isEmpty) continue;
      sources.add(entry.source);
    }
    if (sources.isEmpty) {
      return '语音包由各自的作者发布，安装后在本地离线使用，不会把你的对话传出去。';
    }
    return '声音来自 ${sources.join('、')}，各自的许可写在下载页里。';
  }
}

/// 把 `vits-icefall-zh-aishell3` 这类 id 翻成人能读的样子。
///
/// 只做分隔符与大小写的整理，不猜中文名：猜错比留原名更让人困惑。
String _humanizePackId(String packId) {
  final String cleaned = packId.replaceAll('_', ' ').replaceAll('-', ' ');
  if (cleaned.isEmpty) return packId;
  return cleaned
      .split(' ')
      .where((String word) => word.isNotEmpty)
      .map((String word) => word[0].toUpperCase() + word.substring(1))
      .join(' ');
}
