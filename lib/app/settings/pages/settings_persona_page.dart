/// 「形象与人格」二级页：她是谁的锚点、角色包与人格资产重读。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../core/partner/partner_copy.dart';
import '../../../core/partner/persona_keys.dart' show PartnerPersonaKeys;
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../data/partner_data_layer.dart' show PartnerDataLayer;
import '../../../devtest/automation_keys.dart';
import '../../runtime/app_runtime_container.dart';
import '../../../partner/persona_prompt.dart';
import '../../../present/pack_loader.dart'
    show LoadedPack, PackLoadResult, PackLoader;
import '../../../present/pack_projection.dart';
import '../../../present/pack_paths.dart'
    show InstalledPackInfo, listInstalledPacks, packImageProvider;
import '../../../present/pack_prefs.dart';
import '../../../present/pack_validator.dart' show SeatViewport;
import '../../../router/session_registry.dart' show PartnerSessionIds;
import '../../../router/session_rotation.dart' show SessionRotationPolicy;
import '../../../router/session_window_session.dart'
    show PartnerSessionWindowSession, partnerSessionWindowCache;
import '../../../ui/partner/seat_viewport_frame.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_choice_field.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../partner_packs_page.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import 'persona_extra_cards.dart';
import 'tts_settings_card.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 从伙伴主页或系统浮窗打开同一张设置页，由入口选择所在的导航栈。
Future<void> openPersonaSettings(NavigatorState navigator) => navigator.push<void>(
  MaterialPageRoute<void>(
    builder: (_) => const Scaffold(body: SettingsPersonaPage()),
  ),
);

/// 人格页。[readAsset] 仅供测试注入；缺省按资产路径读取人格提示词。
/// [loadPacks] 同样仅供测试注入；缺省从应用支持目录扫描已装角色包清单。
class SettingsPersonaPage extends StatefulWidget {
  const SettingsPersonaPage({super.key, this.readAsset, this.loadPacks});

  final Future<String?> Function(String path)? readAsset;

  /// 已装角色包清单的取数入口（测试注入用）。
  final Future<List<InstalledPackInfo>> Function()? loadPacks;

  @override
  State<SettingsPersonaPage> createState() => _SettingsPersonaPageState();
}

class _SettingsPersonaPageState extends State<SettingsPersonaPage> {
  late String _personaWord;
  String? _avatarPath;
  String? _animatedAvatar;
  String? _avatarIdentity;
  int _avatarGeneration = 0;
  late final AppLifecycleListener _avatarLifecycle;
  AppLifecycleState? _appState;
  String? get _expectedAvatarPack => currentCompanionPackId;
  SeatViewport _avatarViewport = const SeatViewport();

  /// 已装角色包清单；null 表示尚未加载完成（首帧用中性占位，不回显内部 id）。
  List<InstalledPackInfo>? _packs;

  @override
  void initState() {
    super.initState();
    _appState = WidgetsBinding.instance.lifecycleState;
    _avatarLifecycle = AppLifecycleListener(
      onStateChange: (AppLifecycleState next) {
        if (mounted) setState(() => _appState = next);
      },
    );
    _personaWord = _displayPersona(_personaKey());
    partnerPackConfigNotifier.addListener(_onPackChanged);
    activeCompanionNotifier.addListener(_onCompanionChanged);
    if (widget.loadPacks == null) {
      _seedAvatarFromCoordinator();
    }
    unawaited(_resolvePacks());
  }

  void _seedAvatarFromCoordinator() {
    final LoadedPack? loaded =
        AppRuntimeContainer.instance.presenceCoordinator?.pack;
    if (loaded == null || loaded.isPlaceholder) return;
    if (_expectedAvatarPack != loaded.manifest.packId) {
      return;
    }
    if (loaded.avatarPath.isNotEmpty) {
      _avatarPath = loaded.avatarPath;
      _avatarIdentity = loaded.manifest.contentHash;
      _animatedAvatar = PackProjection.slotAssetKeys(loaded)['idle'];
      _avatarViewport = loaded.manifest.seatViewport;
    }
  }

  @override
  void dispose() {
    _avatarLifecycle.dispose();
    partnerPackConfigNotifier.removeListener(_onPackChanged);
    activeCompanionNotifier.removeListener(_onCompanionChanged);
    super.dispose();
  }

  void _onCompanionChanged() {
    if (!mounted) return;
    setState(() {
      _personaWord = _displayPersona(_personaKey());
      _avatarPath = null;
      _animatedAvatar = null;
      _avatarIdentity = null;
    });
    unawaited(_resolvePacks());
  }

  void _onPackChanged() {
    if (!mounted) return;
    // 先置空再加载：避免拿旧清单去匹配新 id，中途闪出内部 id。
    setState(() {
      _packs = null;
      _avatarPath = null;
      _animatedAvatar = null;
      _avatarIdentity = null;
    });
    unawaited(_resolvePacks());
  }

  static String _displayPersona(String? key) => key == null
      ? '读不到'
      : PartnerPersonaKeys.displayNameOf(PartnerPersonaKeys.resolve(key));

  String? _personaKey() {
    final Iterable<String> keys =
        AppRuntimeContainer.instance.partnerDataLayer?.personaKeys ??
        const <String>[];
    if (keys.isEmpty) return null;
    return CompanionProfileStore.resolveActiveKey(keys);
  }

  /// 缺省取数：从应用支持目录扫描已装角色包清单。
  Future<List<InstalledPackInfo>> _defaultLoadPacks() async {
    final String support = (await getApplicationSupportDirectory()).path;
    return listInstalledPacks(support, includeTotalBytes: false);
  }

  /// 一次加载同时更新已装包清单与当前包头像路径；读不到就留 null，由首字兜底。
  Future<void> _resolvePacks() async {
    final int generation = ++_avatarGeneration;
    final String? active = _expectedAvatarPack;
    try {
      final List<InstalledPackInfo> packs =
          await (widget.loadPacks ?? _defaultLoadPacks)();
      InstalledPackInfo? chosen;
      if (active != null) {
        for (final InstalledPackInfo item in packs) {
          if (item.packId == active) {
            chosen = item;
            break;
          }
        }
      }
      final String? path = chosen?.avatarPath;
      final SeatViewport viewport =
          chosen?.seatViewport ?? const SeatViewport();
      if (!mounted ||
          generation != _avatarGeneration ||
          active != _expectedAvatarPack) {
        return;
      }
      setState(() {
        _packs = packs;
        _avatarPath = path;
        _avatarIdentity = chosen?.contentHash;
        _avatarViewport = viewport;
      });
      if (chosen == null || widget.loadPacks != null) return;
      final PackLoadResult art = await PackLoader.loadDirectory(chosen.rootDir);
      if (!mounted ||
          generation != _avatarGeneration ||
          active != _expectedAvatarPack) {
        return;
      }
      setState(
        () => _animatedAvatar = PackProjection.slotAssetKeys(art.pack)['idle'],
      );
    } catch (_) {
      // 测试/启动早期拿不到目录：按「清单为空」处理，头像保持首字兜底。
      if (!mounted) return;
      if (generation != _avatarGeneration) return;
      setState(() => _packs = const <InstalledPackInfo>[]);
    }
  }

  Future<void> _reload() async {
    final String? key = _personaKey();
    if (key == null) {
      setState(() => _personaWord = '读不到');
      return;
    }
    setState(() => _personaWord = '正在重读…');
    try {
      final PersonaParseResult result = await PersonaPromptParser.parse(
        personaKey: key,
        readAsset:
            widget.readAsset ?? (String path) => rootBundle.loadString(path),
      );
      if (!mounted) return;
      if (result.ok) {
        final PartnerDataLayer? layer =
            AppRuntimeContainer.instance.partnerDataLayer;
        final String? key = _personaKey();
        if (layer != null && key != null) {
          final PartnerSessionWindowSession window =
              await partnerSessionWindowCache.acquire(
                db: layer.partnerDatabase,
                sessionId: PartnerSessionIds.mainConversationFor(key),
                personaKey: key,
              );
          window.generationState.markInvalidated(
            reason: SessionRotationPolicy.reasonPersonaReload,
          );
        }
        if (!mounted) return;
        setState(() => _personaWord = '已重读人格资产，下一轮生效');
      } else {
        setState(() => _personaWord = '没读成：${result.code}');
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _personaWord = '没读成');
    }
  }

  Future<void> _openPacks() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const PartnerPacksPage()),
    );
    if (mounted) setState(() {});
  }

  Future<void> _openRenameDialog() async {
    final CompanionProfile profile = CompanionProfileStore.activeProfile;
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '换装与改名',
      subtitle: '只调整称呼、代词和补充设定，完整保留当前伙伴的记忆与聊天记录',
      child: _RenameCompanionDialog(profile: profile),
    );
  }

  Future<void> _confirmSwitchPartner(String targetKey) async {
    final String resolved = PartnerPersonaKeys.resolve(targetKey);
    final CompanionProfile existing = activeCompanionNotifier.value.profileFor(
      resolved,
    );
    bool syncSharedBackground = existing.includeSharedUserBackground;
    final String targetName = existing.displayName;
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '切换为 $targetName',
      subtitle: '独立伙伴模式：将启用新伙伴的专属记忆与独立主对话',
      child: StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setLocalState) {
          final PartnerTokenColors tokens = ctx.tokenColors;
          return Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.sm,
              AppSpacing.lg,
              AppSpacing.lg,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '原先伙伴的记忆与聊天记录会完好保留，随时可以切回。',
                  style: Theme.of(ctx).textTheme.bodyMedium
                      ?.copyWith(color: tokens.textSecondary),
                ),
                const SizedBox(height: AppSpacing.md),
                AppCheckRow(
                  key: const ValueKey<String>('settingsPersonaSyncBgToggle'),
                  value: syncSharedBackground,
                  onChanged: (value) =>
                      setLocalState(() => syncSharedBackground = value),
                  title: const Text('同步我的基础背景给新伙伴'),
                  subtitle: const Text('包含你填写的个人画像与共享关系认识'),
                ),
                const SizedBox(height: AppSpacing.lg),
                AppDialogActions(
                  confirmLabel: '确认切换',
                  confirmKey: const ValueKey<String>(
                    'settingsPersonaConfirmSwitch',
                  ),
                  cancelLabel: '先不换',
                  onConfirm: () async {
                    await CompanionProfileStore.switchActivePartner(
                      resolved,
                      includeSharedBackground: syncSharedBackground,
                    );
                    await CompanionProfileStore.setSharedBackgroundEnabled(
                      resolved,
                      syncSharedBackground,
                    );
                    if (ctx.mounted) Navigator.of(ctx).pop();
                  },
                  onCancel: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _fallbackAvatar(String initial, PartnerTokenColors tokens) => SizedBox(
    width: AppSpacing.space12,
    height: AppSpacing.space12,
    child: Center(
      child: Text(
        initial,
        style: Theme.of(context).textTheme.titleMedium
            ?.copyWith(color: tokens.primaryText, fontWeight: FontWeight.w600),
      ),
    ),
  );

  Widget _avatar(PartnerTokenColors tokens) {
    final String name = PartnerCopy.name;
    final String initial = name.trim().isEmpty
        ? '伙'
        : name.trim().characters.first;
    final String? path = _avatarPath;
    final bool hasAvatar = path != null && path.isNotEmpty;
    final bool motion =
        _appState == AppLifecycleState.resumed &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    final String? animated = motion ? _animatedAvatar : null;
    final int targetPx =
        (AppSpacing.space12 *
                MediaQuery.devicePixelRatioOf(context) *
                _avatarViewport.scale)
            .ceil()
            .clamp(48, 360);
    // 尺寸、圆形裁切与 0.5dp 发丝描边与设置中心首页保持严格一致；
    // 兜底首字不参与 seatViewport 缩放，以免放大溢出。
    return SizedBox(
      width: AppSpacing.space12,
      height: AppSpacing.space12,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: tokens.dividerLine,
            width: AppSpacing.dividerWidth,
          ),
        ),
        child: ClipOval(
          child: ColoredBox(
            color: hasAvatar ? tokens.surfaceCard : tokens.primaryTint1,
            child: SeatViewportFrame.avatar(
              viewport: hasAvatar ? _avatarViewport : null,
              child: hasAvatar
                  ? Image(
                      key: ValueKey((
                        'settings-avatar',
                        _avatarIdentity,
                        animated,
                        path,
                      )),
                      image: ResizeImage.resizeIfNeeded(
                        targetPx,
                        null,
                        packImageProvider(animated ?? path),
                      ),
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => animated != null
                          ? Image(
                              image: ResizeImage.resizeIfNeeded(
                                targetPx,
                                null,
                                packImageProvider(path),
                              ),
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  _fallbackAvatar(initial, tokens),
                            )
                          : _fallbackAvatar(initial, tokens),
                    )
                  : _fallbackAvatar(initial, tokens),
            ),
          ),
        ),
      ),
    );
  }

  /// 角色包的对外说法：优先用已装包 manifest 的 displayName，不把 packId 摊给用户看。
  String _packWord(PartnerPackConfig config) {
    final String? packId = currentCompanionPackId;
    if (packId == null || packId.isEmpty) return '未选择形象';
    final List<InstalledPackInfo>? packs = _packs;
    if (packs == null) return '读取中…'; // 首帧还没拿到清单：中性占位，绝不回显内部 id
    for (final InstalledPackInfo item in packs) {
      if (item.packId == packId) {
        final String name = item.displayName.trim();
        if (name.isNotEmpty) return name;
        break;
      }
    }
    if (packId == PartnerPersonaKeys.defaultPackId) return '极其猫 · 默认角色包';
    return packId; // 兜底：找不到 / 清单为空 / 读盘失败 / 名称为空
  }

  /// 首部锚点：她是哪位、现在跑的是哪个角色包对应的人格。
  Widget _anchor(
    PartnerTokenColors tokens,
    PartnerPackConfig config,
    String packWord,
  ) {
    final String? key = _personaKey();
    final String persona = _displayPersona(key);
    return Padding(
      key: AutomationKeys.settingsPersonaAnchor,
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Row(
        children: <Widget>[
          _avatar(tokens),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  PartnerCopy.name,
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.titleMedium,
                  ),
                ),
                const SizedBox(height: AppSpacing.half),
                Text(
                  '当前人格：$persona · $packWord',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: tokens.textSecondary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final PartnerPackConfig config = partnerPackConfigNotifier.value;
    final String packWord = _packWord(config);
    final CompanionRegistrySnapshot registry = activeCompanionNotifier.value;
    final CompanionProfile activeProfile = registry.activeProfile;
    final List<String> availableKeys =
        (AppRuntimeContainer
                .instance
                .partnerDataLayer
                ?.personaKeys
                .isNotEmpty ??
            false)
        ? AppRuntimeContainer.instance.partnerDataLayer!.personaKeys.toList(
            growable: false,
          )
        : PartnerPersonaKeys.productionPersonas.toList(growable: false);
    return SettingsPageShell(
      title: '形象与人格',
      child: SettingsPageBody(
        children: <Widget>[
          _anchor(tokens, config, packWord),
          SettingsCard(
            key: const ValueKey<String>('partnerSettingsPersona'),
            title: '换装与改名（保留当前记忆与会话）',
            rows: <Widget>[
              SettingsRow(
                icon: AppIcons.edit,
                title: '称呼与设定',
                subtitle: '改名、代词与补充设定',
                value:
                    '${activeProfile.displayName} · ${activeProfile.pronoun}',
                rowKey: const ValueKey<String>('settingsPersonaRenameRow'),
                onTap: _openRenameDialog,
              ),
              SettingsRow(
                icon: AppIcons.aiSpark,
                title: '伙伴形象与大小',
                subtitle: '角色包、席位与浮窗大小',
                value: '$packWord · 浮窗${config.overlaySize.label}',
                rowKey: AutomationKeys.settingsPersonaOpenPacks,
                onTap: _openPacks,
              ),
              SettingsRow(
                icon: AppIcons.refresh,
                title: '重载人格',
                subtitle: '重读人格设定，不动记忆',
                value: _personaWord,
                showChevron: false,
                rowKey: AutomationKeys.settingsPersonaReload,
                onTap: _reload,
              ),
            ],
          ),
          SettingsCard(
            key: const ValueKey<String>('settingsPersonaSwitchCard'),
            title: '切换独立伙伴（启用独立记忆与主对话）',
            footnote: '原伙伴的记忆和历史消息都会保留，可随时切回。',
            rows: <Widget>[
              for (final String key in availableKeys)
                SettingsChoiceRow(
                  title: registry.profileFor(key).displayName,
                  subtitle: key == registry.activePersonaKey
                      ? '当前正在陪你对话的独立伙伴'
                      : '独立记忆线与全新私聊窗口',
                  selected: key == registry.activePersonaKey,
                  selectedLabel: '使用中',
                  rowKey: ValueKey<String>('settingsPersonaSwitch_$key'),
                  onTap: key == registry.activePersonaKey
                      ? null
                      : () => _confirmSwitchPartner(key),
                ),
            ],
          ),
          const TtsSettingsCard(),
          // 陪伴状态卡放最后：它比上面几张卡新，但不该把既有开关卡挤出首屏。
          const PersonaOverlayPresenceCard(),
        ],
      ),
    );
  }
}

class _RenameCompanionDialog extends StatefulWidget {
  const _RenameCompanionDialog({required this.profile});

  final CompanionProfile profile;

  @override
  State<_RenameCompanionDialog> createState() => _RenameCompanionDialogState();
}

class _RenameCompanionDialogState extends State<_RenameCompanionDialog> {
  late final TextEditingController _nameCtrl = TextEditingController(
    text: widget.profile.displayName,
  );
  late final TextEditingController _notesCtrl = TextEditingController(
    text: widget.profile.userNotes,
  );
  late String _pronoun = widget.profile.pronoun;
  bool _saving = false;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _notesCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    await CompanionProfileStore.updateProfile(
      widget.profile.personaKey,
      displayName: _nameCtrl.text,
      pronoun: _pronoun,
      userNotes: _notesCtrl.text,
    );
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.lg,
        AppSpacing.lg,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppInput(
            key: const ValueKey<String>('settingsPersonaRenameField'),
            controller: _nameCtrl,
            label: '伙伴称呼',
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            '人称代词',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: tokens.textSecondary),
          ),
          const SizedBox(height: AppSpacing.xs),
          AppSegmentedControl.single(
            placement: SegmentedPlacement.formField,
            selectedValue: _pronoun,
            onValueChanged: (String item) => setState(() => _pronoun = item),
            segments: <SegmentItem<String>>[
              for (final String item in const <String>['她', '他', '它'])
                SegmentItem<String>(value: item, label: item),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          AppInput(
            key: const ValueKey<String>('settingsPersonaNotesField'),
            controller: _notesCtrl,
            minLines: 2,
            maxLines: 3,
            label: '补充设定（可选）',
            hint: '例如：说话更偏口语、偏爱短句',
          ),
          const SizedBox(height: AppSpacing.lg),
          AppDialogActions(
            confirmLabel: '保存',
            confirmKey: const ValueKey<String>('settingsPersonaSaveRename'),
            onConfirm: _save,
            onCancel: () => Navigator.of(context).pop(),
            cancelEnabled: !_saving,
            confirmLoading: _saving,
          ),
        ],
      ),
    );
  }
}
