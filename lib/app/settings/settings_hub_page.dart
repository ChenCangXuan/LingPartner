/// 设置首页：伙伴、设备与协作、本机与偏好三组同一种行。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/config/appearance_settings.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/settings_home_tokens.dart';
import '../../core/partner/companion_profile.dart' show activeCompanionNotifier;
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../devtest/automation_keys.dart';
import '../runtime/app_runtime_container.dart';
import '../../present/pack_loader.dart' show LoadedPack;
import '../../present/pack_paths.dart'
    show InstalledPackInfo, listInstalledPacks;
import '../../present/pack_prefs.dart'
    show currentCompanionPackId, partnerPackConfigNotifier;
import '../../present/pack_validator.dart' show SeatViewport;
import '../../router/tools/host_kit_probe.dart' show HostKitProbePort;
import '../../widgets/common/companion_portrait.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'readiness_snapshot.dart';

import '../../widgets/common/app_input.dart';

import '../phone_schedule_binding.dart';
import 'settings_index.dart';
import 'settings_home_parts.dart';
import 'settings_layout.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 设置 hub 页。
class SettingsHubPage extends StatefulWidget {
  const SettingsHubPage({
    super.key,
    required this.onOpen,
    this.refreshToken = 0,
  });

  /// 打开某个二级页。
  final ValueChanged<SettingsPageId> onOpen;

  /// 宿主从二级页返回 hub 时递增的刷新令牌，驱动重读就绪条与端口状态。
  final int refreshToken;

  /// 测试注入：五项授权的读取与点击入口（生产为 null）。
  @visibleForTesting
  static SystemPermissionProbe? readinessProbeOverride;

  /// 测试注入：插件探针（生产为 null，按运行时客户端装配）。
  @visibleForTesting
  static HostKitProbePort? readinessHostKitOverride;

  @override
  State<SettingsHubPage> createState() => _SettingsHubPageState();
}

class _SettingsHubPageState extends State<SettingsHubPage>
    with WidgetsBindingObserver {
  String? _avatarPath;
  String? _avatarPackKey;
  String? _avatarPersonaKey;
  SeatViewport _avatarViewport = const SeatViewport();
  SettingsReadinessSnapshot? _readiness;
  final ScrollController _reader = ScrollController();
  final GlobalKey _readerViewport = GlobalKey();
  final Map<SettingsPageId, GlobalKey> _rowLayouts =
      <SettingsPageId, GlobalKey>{};
  int _anchorRound = 0;

  /// 就绪读数序号：晚到的旧回包不许盖掉新回包。
  int _readinessRound = 0;
  int _avatarRound = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_readReadiness());
    partnerPackConfigNotifier.addListener(_onPackChanged);
    // 切换独立伙伴后头像要跟着新人格换（W2-1）：只挂包配置的监听时，
    // 换人不会触发重解析，hub 会一直显示上一个人的头像。
    activeCompanionNotifier.addListener(_onActiveCompanionChanged);
    _seedAvatarFromCoordinator();
    unawaited(_resolveAvatar());
  }

  @override
  void didUpdateWidget(covariant SettingsHubPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refreshToken != oldWidget.refreshToken) {
      unawaited(_resolveAvatar());
      unawaited(_readReadiness(forceRefresh: true));
    }
  }

  String? get _selectedPackId => currentCompanionPackId;

  void _seedAvatarFromCoordinator() {
    final LoadedPack? loaded =
        AppRuntimeContainer.instance.presenceCoordinator?.pack;
    if (loaded == null || loaded.isPlaceholder) return;
    final String? pack = _selectedPackId;
    if (pack == null || pack != loaded.manifest.packId) return;
    if (loaded.avatarPath.isNotEmpty) {
      _avatarPackKey = pack;
      _avatarPersonaKey = activeCompanionNotifier.value.activePersonaKey;
      _avatarPath = loaded.avatarPath;
      _avatarViewport = loaded.manifest.seatViewport;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    partnerPackConfigNotifier.removeListener(_onPackChanged);
    activeCompanionNotifier.removeListener(_onActiveCompanionChanged);
    _reader.dispose();
    super.dispose();
  }

  /// 从后台回到前台：连接可能换过，权限也可能刚在系统设置里改过。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_readReadiness(forceRefresh: true));
    }
  }

  /// 读一次就绪摘要；读数期间连接可能已变，用序号丢弃旧回包。
  Future<void> _readReadiness({bool forceRefresh = false}) async {
    final int round = ++_readinessRound;
    if (forceRefresh && _readiness != null) {
      _retainReaderAnchor();
      setState(() => _readiness = null);
    }
    SettingsReadinessSnapshot? next;
    try {
      next = await SettingsReadinessSnapshot.read(
        computerOnline: false,
        probe: SettingsHubPage.readinessProbeOverride,
        hostKitProbe: SettingsHubPage.readinessHostKitOverride,
        forceRefresh: forceRefresh,
      );
    } catch (_) {
      // 读不到就不显示条：宁可少一块，也不摆一条错的。
      next = null;
    }
    if (!mounted || round != _readinessRound) return;
    _retainReaderAnchor();
    setState(() => _readiness = next);
  }

  RenderBox? _rowBox(SettingsPageId id) {
    final render = _rowLayouts[id]?.currentContext?.findRenderObject();
    return render is RenderBox && render.attached && render.hasSize
        ? render
        : null;
  }

  /// Stable pages already keep their scroll offset in SettingsHost. If a real
  /// status change moves a row or wraps its copy, hold the first persistent
  /// entry at the same visual position instead of holding the old pixel count.
  void _retainReaderAnchor({Set<SettingsPageId> avoiding = const {}}) {
    if (!_reader.hasClients || _reader.offset <= 0) return;
    final int round = ++_anchorRound;
    final double oldOffset = _reader.offset;
    final viewport = _readerViewport.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;
    final double viewportY = viewport.localToGlobal(Offset.zero).dy;
    SettingsPageId? anchor;
    double anchorY = double.infinity;
    for (final SettingsPageId id in _rowLayouts.keys) {
      if (avoiding.contains(id)) continue;
      final RenderBox? box = _rowBox(id);
      if (box == null) continue;
      final double y = box.localToGlobal(Offset.zero).dy - viewportY;
      if (y + box.size.height <= 0 ||
          y >= viewport.size.height ||
          y >= anchorY) {
        continue;
      }
      anchor = id;
      anchorY = y;
    }
    if (anchor == null) return;
    final SettingsPageId stableId = anchor;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || round != _anchorRound || !_reader.hasClients) return;
      final position = _reader.position;
      final double expected = oldOffset
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if (position.isScrollingNotifier.value ||
          (position.pixels - expected).abs() > AppSpacing.hairline) {
        return;
      }
      final RenderBox? box = _rowBox(stableId);
      final current = _readerViewport.currentContext?.findRenderObject();
      if (box == null || current is! RenderBox || !current.hasSize) return;
      final double y =
          box.localToGlobal(Offset.zero).dy -
          current.localToGlobal(Offset.zero).dy;
      final double corrected = (position.pixels + y - anchorY)
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if ((position.pixels - corrected).abs() > AppSpacing.half / 4) {
        _reader.jumpTo(corrected);
      }
    });
  }

  void _onPackChanged() => unawaited(_resolveAvatar());

  /// 活跃伙伴变了：重解析一次头像（复用同一条 [_resolveAvatar]）。
  void _onActiveCompanionChanged() {
    if (mounted) setState(() {});
    unawaited(_resolveAvatar());
  }

  /// 从当前角色包解析头像路径；读不到就留 null，由首字兜底。
  Future<void> _resolveAvatar() async {
    final int round = ++_avatarRound;
    final String? pack = _selectedPackId;
    final String persona = activeCompanionNotifier.value.activePersonaKey;
    if (pack != _avatarPackKey || persona != _avatarPersonaKey) {
      // 先撤掉另一位伙伴的头像，资源未就绪时显示当前名字的首字。
      setState(() {
        _avatarPackKey = pack;
        _avatarPersonaKey = persona;
        _avatarPath = null;
        _avatarViewport = const SeatViewport();
      });
    }
    try {
      if (pack == null) return;
      final String support = (await getApplicationSupportDirectory()).path;
      final List<InstalledPackInfo> packs = await listInstalledPacks(
        support,
        includeTotalBytes: false,
      );
      InstalledPackInfo? chosen;
      for (final InstalledPackInfo item in packs) {
        if (item.packId != pack) continue;
        chosen = item;
        break;
      }
      if (!mounted ||
          round != _avatarRound ||
          pack != _selectedPackId ||
          persona != activeCompanionNotifier.value.activePersonaKey) {
        return;
      }
      setState(() {
        _avatarPath = chosen?.avatarPath;
        _avatarViewport = chosen?.seatViewport ?? const SeatViewport();
      });
    } catch (_) {
      if (!mounted ||
          round != _avatarRound ||
          pack != _selectedPackId ||
          persona != activeCompanionNotifier.value.activePersonaKey) {
        return;
      }
      setState(() {
        _avatarPath = null;
        _avatarViewport = const SeatViewport();
      });
    }
  }

  /// 清除上次权限读数，避免本轮读取失败或等待期间继续显示旧结论。
  void _refresh() {
    unawaited(_resolveAvatar());
    unawaited(_readReadiness(forceRefresh: true));
    if (mounted) setState(() {});
  }

  Widget _partnerAvatar(PartnerTokenColors tokens) => DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      border: Border.all(
        color: tokens.dividerLine,
        width: AppSpacing.dividerWidth,
      ),
    ),
    child: CompanionPortrait(
      key: ValueKey<String>('$_avatarPersonaKey/$_avatarPackKey/$_avatarPath'),
      size: SettingsHomeTokens.leadingSlot,
      path: _avatarPath,
      viewport: _avatarViewport,
    ),
  );

  GlobalKey _rowLayout(SettingsPageId id) =>
      _rowLayouts.putIfAbsent(id, GlobalKey.new);

  Widget _partnerRow(PartnerTokenColors tokens) => SettingsHomeTile(
    key: AutomationKeys.settingsHubPartnerAnchor,
    rowKey: const ValueKey<String>('settingsEntry_persona'),
    title: '伙伴形象',
    note: '形象、人格与语音',
    leading: _partnerAvatar(tokens),
    onTap: () => widget.onOpen(SettingsPageId.persona),
  );

  Widget _entry(SettingsPageId id, SettingsReadinessSnapshot? readiness) {
    final tokens = context.tokenColors;
    String note = SettingsPageBlurb.of(id);
    String? count;
    if (readiness != null && id == SettingsPageId.permissions) {
      final int unknown = readiness.unknownPermissions;
      final int denied =
          readiness.totalPermissions - readiness.grantedPermissions - unknown;
      note = <String>[
        '授权与信任',
        if (denied > 0) '$denied 项未开',
        if (unknown > 0) '$unknown 项未读取',
      ].join(' · ');
      if (unknown < readiness.totalPermissions) {
        count = '${readiness.grantedPermissions}/${readiness.totalPermissions}';
      }
    }
    Widget tile(String reading) => SettingsHomeTile(
      key: _rowLayout(id),
      rowKey: ValueKey<String>('settingsEntry_${id.wire}'),
      leading: Icon(id.icon, size: AppIconSize.lg, color: tokens.iconSecondary),
      title: id.label,
      note: reading,
      counter: id == SettingsPageId.permissions ? count : null,
      onTap: () => widget.onOpen(id),
    );
    if (id == SettingsPageId.appearance) {
      return ValueListenableBuilder<AppearanceSettings>(
        valueListenable: appearanceNotifier,
        builder: (_, value, _) => tile(value.themeMode.label),
      );
    }
    return tile(note);
  }

  Widget _group({
    required Key key,
    required String title,
    required List<Widget> rows,
  }) => SettingsSection(
    key: key,
    title: title,
    children: [
      for (int i = 0; i < rows.length; i++) ...[
        if (i > 0)
          const SettingsRule(
            indent:
                SettingsHomeTokens.rowInset +
                SettingsHomeTokens.leadingSlot +
                AppSpacing.md,
          ),
        rows[i],
      ],
    ],
  );

  Widget _phoneAutomationRow(PartnerTokenColors tokens) => SettingsHomeTile(
    rowKey: const ValueKey<String>('settings.phoneAutomation'),
    leading: Icon(
      AppIcons.clock,
      size: AppIconSize.lg,
      color: tokens.iconSecondary,
    ),
    title: '手机自动化',
    note: '定时安排与今晚安睡',
    onTap: () => openPhoneSchedules(context),
  );

  String? _query;
  double _beforeSearch = 0;
  Widget _readerBody(BoxConstraints constraints, PartnerTokenColors tokens) {
    final SettingsReadinessSnapshot? readiness = _readiness;
    const SettingsGroup partner = SettingsGroup.myPartner;
    const SettingsGroup device = SettingsGroup.computerConnection;
    const SettingsGroup local = SettingsGroup.appAndSystem;
    final query = (_query ?? '').trim().toLowerCase();
    final hits = <SettingsPageId>[
      for (final id in [
        SettingsPageId.persona,
        for (final group in SettingsGroup.values) ...group.pages,
      ])
        if ('${id.label} ${SettingsPageBlurb.of(id)}'.toLowerCase().contains(
          query,
        ))
          id,
    ];
    final schedules =
        supportsPhoneSchedules && '手机自动化 定时安排 今晚安睡'.contains(query);
    return ListView(
      key: const PageStorageKey<String>('settingsHub'),
      controller: _reader,
      padding: const EdgeInsets.fromLTRB(
        SettingsHomeTokens.pageInset,
        AppSpacing.sm,
        SettingsHomeTokens.pageInset,
        AppSpacing.lg,
      ),
      children: <Widget>[
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: SettingsHomeTokens.maxCompactWidth,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (query.isNotEmpty) ...[
                  for (final id in hits)
                    if (id == SettingsPageId.persona)
                      _partnerRow(tokens)
                    else
                      _entry(id, readiness),
                  if (schedules) _phoneAutomationRow(tokens),
                  if (hits.isEmpty && !schedules)
                    const Center(child: Text('没有匹配的设置')),
                ] else ...[
                  _group(
                    key: ValueKey<String>('settings.group.${partner.name}'),
                    title: partner.label,
                    rows: <Widget>[
                      _partnerRow(tokens),
                      for (final SettingsPageId id in partner.pages)
                        _entry(id, readiness),
                    ],
                  ),
                  _group(
                    key: ValueKey<String>('settings.group.${device.name}'),
                    title: device.label,
                    rows: <Widget>[
                      for (final SettingsPageId id in device.pages)
                        _entry(id, readiness),
                      if (supportsPhoneSchedules) _phoneAutomationRow(tokens),
                    ],
                  ),
                  _group(
                    key: ValueKey<String>('settings.group.${local.name}'),
                    title: local.label,
                    rows: <Widget>[
                      for (final SettingsPageId id in local.pages)
                        _entry(id, readiness),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      children: <Widget>[
        AppTopBar(
          title: '设置',
          leading: AppTopBarButton(
            icon: _query == null ? AppIcons.search : AppIcons.close,
            tooltip: _query == null ? '搜索设置' : '关闭搜索',
            liftSurface: true,
            onPressed: () {
              if (_query == null) {
                _beforeSearch = _reader.hasClients ? _reader.offset : 0;
                if (_reader.hasClients) _reader.jumpTo(0);
                setState(() => _query = '');
              } else {
                setState(() => _query = null);
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _reader.hasClients) {
                    _reader.jumpTo(
                      _beforeSearch.clamp(
                        0.0,
                        _reader.position.maxScrollExtent,
                      ),
                    );
                  }
                });
              }
            },
          ),
          titleWidget: _query == null
              ? null
              : AppInput(
                  key: const ValueKey('settings.find'),
                  autofocus: true,
                  isDense: true,
                  hint: '搜索设置',
                  onChanged: (value) => setState(() => _query = value),
                ),
          centerTitleWhenPossible: true,
          liftMenuSurface: true,
          menuItems: <AppOverflowMenuItem>[
            AppOverflowMenuItem(
              icon: AppIcons.refresh,
              label: '刷新',
              onTap: _refresh,
            ),
          ],
        ),
        Expanded(
          child: LayoutBuilder(
            key: _readerViewport,
            builder: (_, constraints) =>
                PageListEdge(child: _readerBody(constraints, tokens)),
          ),
        ),
      ],
    );
  }
}
