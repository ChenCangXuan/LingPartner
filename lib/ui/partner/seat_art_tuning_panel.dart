/// 席位素材调参面板（用户 2026-11-06 要求；仅 debug）。
///
/// ## 它做什么
///
/// 三个旋钮 + 一个保存按钮，**参数按素材分别存**：
///
/// 1. **选素材**——六槽一行横向滚动、动作池两行横向滚动，点一条就停在它上面。
/// 2. **缩放 / 上下左右挪**——改的是**当前选中那条素材**的参数。
/// 3. **保存**——写进 App 私有目录的 `seat_art_tuning.json`。
///
/// ## 布局原则（2026-11-06 用户要求）
///
/// 用户原话：「放大一些，下边的动作以两行且横向滚动形式给出按钮，
/// 保证我使用的时候一屏就解决了，现在我要反复上下滚动找动作」。
///
/// 所以：
/// - **不再纵向长列表**：槽位一行横滑、动作两行横滑，纵向高度固定；
/// - **方向盘压成一行**：← ↑ 归零 ↓ →，省掉三行；
/// - 面板尽量高、宽，一屏装完所有控件。
///
/// ## 为什么参数要「跟着素材」
///
/// 每张素材构图不同（趴桌 / 搬东西 / 蜷着），同一组缩放套到所有素材上
/// 必然只有一两张对。用户原话：「这些数据全都直接跟随着每一个指定的素材」。
///
/// ## 为什么选中要「停住」
///
/// 待机轮播每 3 秒换一条。手动校准偏移时若图一直变，人没法判断
/// 「刚才往右 1dp 是不是对了」——用户原话：「我选了某一个动作，
/// 它别给我自动切走就行」。
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../present/pack_loader.dart';
import '../../present/pack_projection.dart';
import '../../present/pack_validator.dart';
import '../../present/presentation_state.dart';
import '../../present/seat_art_tuning.dart';
import '../../present/short_event_bus.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_button.dart';
import '../../core/extensions/context_extension.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 调试面板本体。
class SeatArtTuningPanel extends StatefulWidget {
  const SeatArtTuningPanel({super.key, this.pack});

  /// 当前 pack（动作池列表的来源）。为 null 时只列六槽。
  final LoadedPack? pack;

  @override
  State<SeatArtTuningPanel> createState() => _SeatArtTuningPanelState();
}

class _SeatArtTuningPanelState extends State<SeatArtTuningPanel> {
  /// 保存后的提示。
  String? _saveMessage;

  /// 精确缩放输入框（用户要求「再给一个可填数值」）。
  ///
  /// **为什么不与滑杆双向绑定**：双向同步会在打字中间态（"1." "1.3"）
  /// 触发来回改写光标，输入体验很差。这里只在「填入」或回车时才写进 store，
  /// 切换素材时用当前值刷新它。
  final TextEditingController _scaleController = TextEditingController();

  /// 上一次同步进输入框的键与值（避免每帧覆盖用户正在输入的内容）。
  String? _inputSyncedKey;
  double? _inputSyncedScale;

  @override
  void dispose() {
    _scaleController.dispose();
    super.dispose();
  }

  /// 把当前素材的缩放同步进输入框（只在「换素材」或「值被别处改掉」时）。
  void _syncScaleInput(String key, double scale) {
    if (_inputSyncedKey == key && _inputSyncedScale == scale) return;
    _inputSyncedKey = key;
    _inputSyncedScale = scale;
    final String text = scale.toStringAsFixed(2);
    if (_scaleController.text != text) {
      _scaleController.text = text;
      _scaleController.selection = TextSelection.collapsed(offset: text.length);
    }
  }

  @override
  Widget build(BuildContext context) {
    final SeatArtTuningStore store = SeatArtTuningStore.instance;
    final Map<String, Map<String, Object?>> pool =
        PackProjection.extraAnimationSpecs(widget.pack);
    final List<String> actions = pool.keys.toList()..sort();

    return ValueListenableBuilder<String?>(
      valueListenable: store.manualArtKey,
      builder: (BuildContext context, String? manualKey, Widget? _) {
        // 没选素材时默认指向 idle 槽——否则面板开着却「没有可调对象」。
        final String activeKey =
            manualKey ?? ArtKeys.forSlot(ArtSlot.idle.wire);
        return ValueListenableBuilder<Map<String, ArtPlacement>>(
          valueListenable: store.placements,
          builder:
              (BuildContext context, Map<String, ArtPlacement> all, Widget? _) {
                final ArtPlacement p = all[activeKey] ?? const ArtPlacement();
                // 换素材或滑杆改动时刷新精确输入框。
                _syncScaleInput(activeKey, p.scale);
                final ColorScheme cs = Theme.of(context).colorScheme;
                final TextStyle hintStyle = TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: cs.onSurfaceVariant,
                );

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    // ---- 当前在调谁 ----
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            '正在调：${ArtKeys.display(activeKey)}',
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: context.tokenColors.primaryText,
                            ),
                          ),
                        ),
                        if (manualKey != null)
                          TextButton(
                            key: const ValueKey<String>(
                              'dev.seatTuning.backToAuto',
                            ),
                            onPressed: () {
                              store.backToAuto();
                              setState(() => _saveMessage = null);
                            },
                            child: const Text('恢复自动'),
                          ),
                      ],
                    ),

                    // ---- 缩放：数字 + 左右按钮（2026-11-06 用户裁定）----
                    //
                    // 用户原话：「缩放不要用拖动了，改为数字配合左右按钮，
                    // 更好用」。滑杆拖不准（0.05 一格还是对不上心里的数），
                    // 数字 + 步进才是校准工具该有的形态。
                    Row(
                      children: <Widget>[
                        const Text('缩放'),
                        const SizedBox(width: AppSpacing.sm),
                        IconButton(
                          key: const ValueKey<String>(
                            'dev.seatTuning.scaleDown',
                          ),
                          icon: const Icon(AppIcons.minus),
                          tooltip: '减 0.05×',
                          onPressed: () => store.setScale(
                            activeKey,
                            p.scale - SeatArtTuningStore.scaleStep,
                          ),
                        ),
                        SizedBox(
                          width: 84,
                          child: AppInput(
                            key: const ValueKey<String>(
                              'dev.seatTuning.scaleInput',
                            ),
                            controller: _scaleController,
                            textAlign: TextAlign.center,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            hint: '',
                            isDense: true,
                            suffixText: '" + MUL + "',
                            onSubmitted: (String raw) {
                              final double? v = double.tryParse(
                                raw.trim().replaceAll('" + MUL + "', ''),
                              );
                              if (v == null) return;
                              store.setScale(activeKey, v);
                            },
                          ),
                        ),
                        IconButton(
                          key: const ValueKey<String>('dev.seatTuning.scaleUp'),
                          icon: const Icon(AppIcons.add),
                          tooltip: '加 0.05×',
                          onPressed: () => store.setScale(
                            activeKey,
                            p.scale + SeatArtTuningStore.scaleStep,
                          ),
                        ),
                        TextButton(
                          key: const ValueKey<String>(
                            'dev.seatTuning.resetScale',
                          ),
                          onPressed: () => store.resetScale(activeKey),
                          child: const Text('复位'),
                        ),
                        const Spacer(),
                        // ---- 应用到全部 ----
                        //
                        // 用户原话：「可以应用到全部。这样我一个参数好用
                        // 我就可以复制了」。只复制缩放，不动 offset——
                        // 每张图的角色位置不同，批量套偏移会全部错位。
                        OutlinedButton(
                          key: const ValueKey<String>(
                            'dev.seatTuning.applyScaleToAll',
                          ),
                          onPressed: () {
                            final List<String> targets = <String>[
                              for (final String s in PackContract.slots)
                                ArtKeys.forSlot(s),
                              for (final String a in actions)
                                ArtKeys.forAction(a),
                            ];
                            store.applyScaleToAll(activeKey, targets);
                            setState(
                              () => _saveMessage =
                                  '已把 ${p.scale.toStringAsFixed(2)}× 应用到 '
                                  '${targets.length} 项',
                            );
                          },
                          child: const Text('应用到全部'),
                        ),
                      ],
                    ),

                    // ---- 位置（正常十字方向盘；2026-11-06 用户裁定）----
                    //
                    // 首版把 ← ↑ 归零 ↓ → 挤成一行，用户否掉：「明明落盘完全有
                    // 余地让我上下左右按正常位置放置」。竖向空间足够，就用
                    // 直觉的十字：上在顶、下在底、左右分居两侧，中心归零。
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Padding(
                          padding: EdgeInsets.only(top: AppSpacing.sm),
                          child: Text('位置'),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              'x ${p.offsetX.toStringAsFixed(0)}  '
                              'y ${p.offsetY.toStringAsFixed(0)} dp',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                color: context.tokenColors.primaryText,
                              ),
                            ),
                            _nudgeCross(activeKey),
                          ],
                        ),
                        const Spacer(),
                        TextButton(
                          key: const ValueKey<String>(
                            'dev.seatTuning.resetOffset',
                          ),
                          onPressed: () => store.resetOffset(activeKey),
                          child: const Text('复位'),
                        ),
                      ],
                    ),

                    // ---- 保存 ----
                    Row(
                      children: <Widget>[
                        FilledButton.icon(
                          key: const ValueKey<String>('dev.seatTuning.save'),
                          onPressed: () async {
                            final String? path = await store.save();
                            if (!mounted) return;
                            setState(() {
                              _saveMessage = path == null
                                  ? '保存失败（写盘出错）'
                                  : '已保存';
                            });
                          },
                          icon: const Icon(
                            AppIcons.save,
                            size: AppIconSize.md,
                          ),
                          label: const Text('保存参数'),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        AppButton(
                          key: const ValueKey<String>(
                            'dev.seatTuning.resetAll',
                          ),
                          variant: AppButtonVariant.neutralText,
                          label: '清空全部',
                          onPressed: () {
                            store.resetAll();
                            setState(() => _saveMessage = '已清空');
                          },
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        if (_saveMessage != null)
                          Text(
                            _saveMessage!,
                            key: const ValueKey<String>(
                              'dev.seatTuning.saveMessage',
                            ),
                            style: TextStyle(
                              fontSize: PartnerTypography.caption,
                              color: context.tokenColors.primaryText,
                            ),
                          ),
                      ],
                    ),
                    // ---- 叠底参考开关（用户 2026-11-07 要求）----
                    //
                    // 打开：动作图盖在席位图上，两层**各按自己的参数**变换。
                    // 已有表情包是参考基准，新表情包是要校准成标准素材的那个；
                    // 叠在一起才能看出「新素材与旧基准差在哪」。
                    //
                    // 关闭（默认）：只画动作图。`vanish` 末帧全透明，垫着席位图
                    // 会把它透出来——那是用户报的「两层叠着」bug。
                    ValueListenableBuilder<bool>(
                      valueListenable: store.underlayEnabled,
                      builder: (BuildContext context, bool on, Widget? _) {
                        return Row(
                          children: <Widget>[
                            Checkbox(
                              key: const ValueKey<String>(
                                'dev.seatTuning.underlay',
                              ),
                              value: on,
                              onChanged: (bool? v) =>
                                  store.underlayEnabled.value = v ?? false,
                            ),
                            Expanded(
                              child: Text(
                                '叠底参考（旧素材垫在下方，两层各按自己的参数）',
                                style: TextStyle(
                                  fontSize: PartnerTypography.caption,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                    const Divider(height: AppSpacing.md),

                    // ---- 槽位：一行横向滚动 ----
                    Text('槽位', style: hintStyle),
                    _rail(
                      height: 44,
                      children: <Widget>[
                        for (final String slot in PackContract.slots)
                          _chip(
                            key: ValueKey<String>('dev.seatTuning.slot.$slot'),
                            label: '槽:$slot',
                            selected:
                                manualKey != null &&
                                activeKey == ArtKeys.forSlot(slot),
                            onTap: () => store.selectSlot(slot),
                          ),
                      ],
                    ),

                    // ---- 动作：两行横向滚动（用户指定形态）----
                    Text('动作（${actions.length} 条）', style: hintStyle),
                    if (actions.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.xs),
                        child: Text(
                          widget.pack == null
                              ? 'pack 未加载，动作池为空'
                              : '该 pack 没有声明任何动作池条目',
                          style: hintStyle,
                        ),
                      )
                    else
                      _TwoRowRail(
                        items: <Widget>[
                          for (final String action in actions)
                            _chip(
                              key: ValueKey<String>(
                                'dev.seatTuning.play.$action',
                              ),
                              label: action,
                              selected:
                                  manualKey != null &&
                                  activeKey == ArtKeys.forAction(action),
                              onTap: () {
                                // 走生产同一条通路（席位订阅 `actionCues`）。
                                ShortEventBus.instance.emitAction(action);
                                store.selectAction(action);
                                setState(() => _saveMessage = null);
                              },
                            ),
                        ],
                      ),
                  ],
                );
              },
        );
      },
    );
  }

  /// 十字方向盘（上 / 下 / 左 / 右 + 中心归零）。
  Widget _nudgeCross(String key_) => _NudgePad(key_: key_);

  /// 单个 chip（选中态用 primaryContainer 高亮）。
  Widget _chip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ActionChip(
      key: key,
      label: Text(label),
      backgroundColor: selected
          ? Theme.of(context).colorScheme.primaryContainer
          : null,
      onPressed: onTap,
    );
  }

  /// 一行横向滚动的轨道。
  Widget _rail({required double height, required List<Widget> children}) {
    return SizedBox(
      height: height,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: children.length,
        separatorBuilder: (BuildContext _, int _) =>
            const SizedBox(width: AppSpacing.sm),
        itemBuilder: (BuildContext _, int i) => Center(child: children[i]),
      ),
    );
  }
}

/// 两行横向滚动的按钮区（用户 2026-11-06 指定的形态）。
/// **为什么两行而不是一行**：动作池 23 条，一行横滑要滑很远才找得到；
/// 两行把路程砍半，同时纵向只占 2×44dp。
///
/// **两行怎么分**：前半段第一行、后半段第二行（顺序不变），
/// 这样「往右滑」在两行里的含义一致。
class _TwoRowRail extends StatelessWidget {
  const _TwoRowRail({required this.items});

  final List<Widget> items;

  @override
  Widget build(BuildContext context) {
    final int half = (items.length + 1) ~/ 2;
    final List<Widget> row1 = items.sublist(0, half);
    final List<Widget> row2 = items.sublist(half);

    Widget rail(List<Widget> row) => SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: row.length,
        separatorBuilder: (BuildContext _, int _) =>
            const SizedBox(width: AppSpacing.sm),
        itemBuilder: (BuildContext _, int i) => Center(child: row[i]),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[rail(row1), if (row2.isNotEmpty) rail(row2)],
    );
  }
}

/// 十字方向盘（上 / 下 / 左 / 右 + 中心归零）。
///
/// **为什么是十字而不是一排**（2026-11-06 用户裁定）：首版把
/// ← ↑ 归零 ↓ → 压成一行省高度，用户否掉——「明明落盘完全有余地让我
/// 上下左右按正常位置放置」。方向盘的直觉来自方位本身，压平就没了。
class _NudgePad extends StatelessWidget {
  const _NudgePad({required this.key_});

  /// 当前正在调的素材键（方向键只影响这一条参数）。
  final String key_;

  @override
  Widget build(BuildContext context) {
    final SeatArtTuningStore store = SeatArtTuningStore.instance;
    const double step = SeatArtTuningStore.step;

    Widget btn(IconData icon, double dx, double dy, String suffix, String tip) {
      return IconButton(
        key: ValueKey<String>('dev.seatTuning.nudge.$suffix'),
        icon: Icon(icon),
        tooltip: tip,
        onPressed: () => store.nudge(key_, dx, dy),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        btn(AppIcons.chevronUp, 0, -step, 'up', '上移 1dp'),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            btn(AppIcons.chevronLeft, -step, 0, 'left', '左移 1dp'),
            IconButton(
              key: const ValueKey<String>('dev.seatTuning.nudge.center'),
              icon: const Icon(AppIcons.crosshair),
              tooltip: '位置归零',
              onPressed: () => store.resetOffset(key_),
            ),
            btn(AppIcons.chevronRight, step, 0, 'right', '右移 1dp'),
          ],
        ),
        btn(AppIcons.chevronDown, 0, step, 'down', '下移 1dp'),
      ],
    );
  }
}
