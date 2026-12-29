import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/config/router_model_config.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import 'app_bottom_sheet.dart';
import 'app_button.dart';
import 'app_center_dialog.dart';
import 'app_dialog_actions.dart';
import 'app_input.dart';
import 'app_loading_state.dart';
import 'app_pill.dart';
import 'app_sheet_content.dart';
import 'partner_model_manager.dart';

part 'partner_model_target.dart';
part 'partner_model_choices.dart';

String _level(String value) => switch (value) {
  'off' || 'none' => '关闭',
  'minimal' => '最少',
  'low' => '低',
  'medium' => '中',
  'high' => '高',
  'xhigh' => '极高',
  'max' => '最高',
  _ => value,
};

/// 入口显示电脑已确认的选择。选择和同步都不触碰输入框的草稿。
class PartnerModelButton extends StatefulWidget {
  const PartnerModelButton({
    super.key,
    required this.command,
    required this.desktop,
    this.magpie,
  });
  final ModelCommand command;
  final bool desktop;
  final Uri? magpie;
  @override
  State<PartnerModelButton> createState() => _ModelButtonState();
}

class _ModelButtonState extends State<PartnerModelButton> {
  ({int version, String? effort, _ModelCaption? caption})? _book;
  Timer? _refresh;
  bool _opening = false, _reading = false, _disconnected = false;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _read();
    _refresh = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted &&
          !_opening &&
          TickerMode.valuesOf(context).enabled &&
          (WidgetsBinding.instance.lifecycleState == null ||
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed)) {
        _read();
      }
    });
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(PartnerModelButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.command != widget.command) {
      _epoch++;
      _book = null;
      _reading = false;
      _read();
    }
  }

  Future<void> _read() async {
    if (_reading) return;
    _reading = true;
    final epoch = _epoch;
    try {
      final data = await widget.command({
        'action': 'read',
        if (_book != null && !_disconnected) 'ifVersion': _book!.version,
      });
      if (!mounted || epoch != _epoch) return;
      final version = data['version'];
      if (version is! int) throw const FormatException();
      if (_disconnected || version != _book?.version) {
        final selected = RouterModelConfig.tryParse(data['selected']);
        final caption = selected == null
            ? null
            : _selectedCaption(data, selected);
        setState(() {
          _book = (
            version: version,
            effort: selected?.reasoningEffort,
            caption: caption,
          );
          _disconnected = false;
        });
      }
    } catch (_) {
      if (mounted && epoch == _epoch) setState(() => _disconnected = true);
    } finally {
      if (epoch == _epoch) _reading = false;
    }
  }

  Future<void> _open() async {
    if (_opening) return;
    _opening = true;
    final current = widget.command;
    try {
      await PartnerModelPicker.open(
        context,
        current,
        desktop: widget.desktop,
        magpie: widget.magpie,
      );
      if (mounted && current == widget.command) {
        ++_epoch;
        _reading = false;
        await _read();
      }
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final caption = _book?.caption;
    final origin = caption?.origin;
    final label = caption?.title ?? '选择模型';
    final effort = _book?.effort;
    final hint = [
      '选择伙伴模型和思考档位',
      if (caption != null) caption.provider,
      caption?.fullId ?? label,
      if (effort != null) '推理强度 ${_level(effort)}',
      if (_disconnected) '暂未连接',
    ].join(' · ');
    final title = Text(
      label,
      maxLines: caption?.fullId != null && origin == null ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: context.textTheme.bodySmall?.copyWith(
        color: context.tokenColors.textSecondary,
        fontWeight: FontWeight.w400,
        fontVariations: const [FontVariation('wght', 400)],
      ),
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: Tooltip(
        message: '$hint\n应用后，手机和电脑的伙伴及跟随伙伴的负责人共用这一选择。',
        child: InkWell(
          key: const ValueKey('partner.model.switch'),
          onTap: _open,
          borderRadius: BorderRadius.circular(context.shape.radius2xl),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: caption?.fullId == null || widget.desktop
                  ? AppSpacing.sm
                  : AppSpacing.xs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_disconnected) ...[
                  const Icon(AppIcons.cloudOff, size: 16),
                  const SizedBox(width: AppSpacing.xs),
                ],
                Flexible(
                  child: origin == null
                      ? title
                      : Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: AppSpacing.sm,
                          children: [
                            title,
                            Text(
                              origin,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.textTheme.labelMedium?.copyWith(
                                color: context.tokenColors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                ),
                if (effort != null) ...[
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    _level(effort),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(width: AppSpacing.xs),
                const Icon(AppIcons.chevronDown, size: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

_ModelCaption _selectedCaption(ModelValues data, RouterModelConfig selected) {
  _ModelName? current;
  final names = <_ModelName>[];
  for (final source in sourcesOf(data)) {
    final provider = sourceName(source);
    for (final m in modelsOf(source)) {
      final name = (
        provider: provider,
        label: m.label,
        id: m.config.defaultModelId,
      );
      names.add(name);
      if (source['id'] == data['current'] &&
          name.id == selected.defaultModelId) {
        current = name;
      }
    }
  }
  if (current == null) {
    final id = selected.defaultModelId;
    return (
      provider: selected.providerDisplayName,
      title: id,
      origin: null,
      fullId: null,
    );
  }
  return current.caption(names);
}

/// 设置页在名称前已显示供应商。
String selectedName(ModelValues data, RouterModelConfig selected) =>
    _selectedCaption(data, selected).besideProvider;

/// 在输入框旁选择。所有已连接来源同时可选，浏览分类不修改任何配置。
class PartnerModelPicker extends StatefulWidget {
  const PartnerModelPicker({
    super.key,
    required ModelCommand this.command,
    required this.desktop,
    this.magpie,
  }) : target = null;

  const PartnerModelPicker.forTarget({
    super.key,
    required PartnerModelTarget this.target,
    this.desktop = false,
  }) : command = null,
       magpie = null;

  final ModelCommand? command;
  final PartnerModelTarget? target;
  final bool desktop;
  final Uri? magpie;
  static Future<bool> open(
    BuildContext context,
    ModelCommand command, {
    required bool desktop,
    Uri? magpie,
  }) async {
    final panel = PartnerModelPicker(
      command: command,
      desktop: desktop,
      magpie: magpie,
    );
    return _show(context, panel);
  }

  static Future<bool> openTarget(
    BuildContext context,
    PartnerModelTarget target, {
    bool desktop = false,
  }) => _show(
    context,
    PartnerModelPicker.forTarget(target: target, desktop: desktop),
  );

  static Future<bool> _show(
    BuildContext context,
    PartnerModelPicker panel,
  ) async {
    if (!panel.desktop) {
      return await AppBottomSheet.showEditor<bool>(
            context,
            builder: (_) => panel,
          ) ??
          false;
    }
    final anchor = context.findRenderObject();
    final box = anchor is RenderBox && anchor.hasSize ? anchor : null;
    final point = box?.localToGlobal(Offset.zero);
    final atButton = box != null && box.size.height < 100;
    return await AppCenterDialog.showBuilder<bool>(
          context,
          builder: (context) {
            final size = MediaQuery.sizeOf(context);
            final w = math.min(472.0, size.width - 2 * AppSpacing.md);
            const gap = AppSpacing.sm;
            if (point == null || !atButton || point.dy < 510) {
              return Center(
                child: SizedBox(width: w, child: panel),
              );
            }
            final left = point.dx.clamp(
              AppSpacing.md,
              math.max(AppSpacing.md, size.width - w - AppSpacing.md),
            );
            return Stack(
              children: [
                Positioned(
                  left: left.toDouble(),
                  bottom: math.max(AppSpacing.md, size.height - point.dy + gap),
                  width: w,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: point.dy - 2 * AppSpacing.md,
                    ),
                    child: panel,
                  ),
                ),
              ],
            );
          },
        ) ??
        false;
  }

  @override
  State<PartnerModelPicker> createState() => _PickerState();
}

class _PickerState extends State<PartnerModelPicker> {
  final _query = TextEditingController();
  final _scroll = ScrollController();
  _PickerBook? _book;
  ModelChoice? _draft;
  String? _filter, _problem;
  bool _follow = false, _edited = false, _loading = false, _saving = false;
  bool _needsRead = false, _expandedFilters = false, _conflict = false;
  int _epoch = 0;

  bool get _busy => _loading || _saving;
  bool get _canManage => widget.target == null || widget.target!.manage != null;
  bool get _editable =>
      !_busy && !_needsRead && _book != null && _book!.readOnly == null;

  bool get _changed =>
      _draft != _book?.selection || _follow != _book?.following;

  // 筛选只改变可见范围，不代选第一项，也不允许提交藏在列表外的草稿。
  bool _matchesFilter(ModelPickerOption item) {
    if (_filter != null && item.sourceId != _filter) return false;
    return _matchesQuery(item, _query.text.trim().toLowerCase());
  }

  bool _matchesQuery(ModelPickerOption item, String query) {
    return query.isEmpty ||
        [
          item.label,
          item.modelId,
          item.sourceName,
        ].any((text) => text.toLowerCase().contains(query));
  }

  bool get _canApply {
    if (!_editable || !_edited || _draft == null) return false;
    final choice = _draft!;
    final item = _book!.find(choice);
    if (item == null || item.restriction != null || !_matchesFilter(item)) {
      return false;
    }
    if (_conflict && !_changed) return false;
    if (_follow &&
        (widget.target?.isLead != true || choice != _book!.partner)) {
      return false;
    }
    return choice.effort == null ||
        item.efforts.contains(choice.effort) ||
        choice.effort == item.defaultEffort;
  }

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void didUpdateWidget(PartnerModelPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.command == widget.command &&
        oldWidget.target == widget.target) {
      return;
    }
    _epoch++;
    _expandedFilters = _conflict = _needsRead = false;
    _book = null;
    _draft = null;
    _filter = null;
    _query.clear();
    _edited = _follow = _saving = _loading = false;
    _read();
  }

  @override
  void dispose() {
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<_PickerBook> _load() async {
    final target = widget.target;
    if (target == null) {
      return _PickerBook.partner(await widget.command!({'action': 'read'}));
    }
    if (target.id.trim().isEmpty ||
        (target.isLead && target.name!.trim().isEmpty)) {
      throw const FormatException();
    }
    return _PickerBook.target(target, await target.read(target.identity));
  }

  void _adopt(_PickerBook book, {bool rejected = false}) {
    final before = _book;
    final draft = _draft;
    final item = book.find(draft);
    final keep =
        _edited &&
        draft != null &&
        item != null &&
        item.restriction == null &&
        book.readOnly == null &&
        before?.find(draft)?.revision == item.revision &&
        (!_follow || book.partner == draft) &&
        (draft.effort == null ||
            item.efforts.contains(draft.effort) ||
            item.defaultEffort == draft.effort);
    _book = book;
    if (!book.options.any((m) => m.sourceId == _filter)) _filter = null;
    if (!keep) {
      _draft = book.selection;
      _follow = book.following;
      _edited = false;
    }
    _needsRead = false;
    if (before == null) return;
    final remoteChanged =
        book.selection != before.selection ||
        book.following != before.following ||
        book.partnerConfig != before.partnerConfig;
    // 重新读取、改动档位和迟到的失败都不能解除冲突保护。
    _conflict =
        keep &&
        (_conflict ||
            remoteChanged ||
            rejected && book.version > before.version);
    if (_conflict || book.readOnly != null) return;
    if (remoteChanged) {
      _problem = '另一端已更改选择为 ${book.describeSelection()}。请重新选择。';
    } else if (before.partner != book.partner &&
        widget.target?.isLead == true) {
      _problem = '伙伴现在使用 ${book.describe(book.partner)}，请核对后再决定。';
    } else if (!keep && draft != null && draft != book.selection) {
      _problem = '可选模型或授权有变化，请重新选择。';
    }
  }

  Future<void> _read() async {
    if (_busy) return;
    final epoch = _epoch;
    setState(() {
      _loading = true;
      _problem = null;
    });
    try {
      final book = await _load();
      if (!mounted || epoch != _epoch) return;
      if (book.version < (_book?.version ?? 0)) throw const FormatException();
      setState(() => _adopt(book));
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _needsRead = true;
        _problem = widget.target == null
            ? '无法读取电脑上的模型，请检查连接后重试。'
            : '无法读取模型，请检查连接和授权后重试。';
      });
    } finally {
      if (mounted && epoch == _epoch) setState(() => _loading = false);
    }
  }

  Future<void> _manage() async {
    if (_busy || _conflict || !_canManage) return;
    final epoch = _epoch;
    final target = widget.target;
    FocusScope.of(context).unfocus();
    try {
      if (target != null) {
        await target.manage!(context, target.identity);
      } else {
        await PartnerModelManager.open(
          context,
          widget.command!,
          localMagpie:
              widget.magpie ?? (widget.desktop ? _book?.localMagpie : null),
        );
      }
      if (!mounted || epoch != _epoch) return;
      _resetFilter();
      await _read();
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _problem = '无法打开供应商设置，请检查管理权限。');
    }
  }

  Future<(bool, _PickerBook?)> _submit(
    _PickerBook book,
    ModelPickerOption item,
    ModelChoice choice,
  ) async {
    final target = widget.target;
    if (target != null) {
      final result = await target.apply!((
        target: target.identity,
        expectedVersion: book.version,
        sourceRevision: item.revision,
        choice: choice,
        followPartner: _follow,
      ));
      return (result.applied, _PickerBook.target(target, result.snapshot));
    }
    final result = await widget.command!({
      'action': 'select',
      'model': choice.modelId,
      'version': book.version,
      'source': choice.sourceId,
      'revision': item.revision,
      if (choice.effort != null && item.efforts.contains(choice.effort))
        'effort': choice.effort,
      if (choice.effort == null &&
          (item.defaultEffort != null ||
              item.matches(book.selection) && book.selection?.effort != null))
        'automatic': true,
    });
    if (result['error'] != null) return (false, null);
    return (true, _PickerBook.partner(result));
  }

  Future<void> _apply({bool useMine = false}) async {
    if (_conflict != useMine || !_canApply) return;
    final epoch = _epoch;
    final book = _book!;
    final choice = _draft!;
    final item = book.find(choice)!;
    final changed = _changed;
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _problem = null;
    });
    try {
      // 已选项只重读。写入使用打开时看到的版本，冲突后绝不自动重发。
      final (accepted, reply) = changed
          ? await _submit(book, item, choice)
          : (true, await _load());
      if (!mounted || epoch != _epoch) return;
      final next = reply ?? await _load();
      if (!mounted || epoch != _epoch) return;
      if (next.version < book.version) throw const FormatException();
      final confirmed =
          accepted &&
          next.readOnly == null &&
          next.selection == choice &&
          next.following == _follow &&
          next.find(choice)?.revision == item.revision &&
          next.find(choice)?.restriction == null &&
          (changed
              ? next.version > book.version
              : next.version >= book.version &&
                    next.partnerConfig == book.partnerConfig);
      if (confirmed && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(true);
        return;
      }
      setState(() {
        _adopt(next, rejected: !accepted);
        _needsRead =
            next.version <= book.version || (!_conflict && _problem == null);
        if (_needsRead && next.readOnly == null) {
          _problem ??= '还未确认这次选择，请重新读取后再试。';
        }
      });
    } catch (_) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _problem = '未收到确认，请检查连接和授权后重新读取。';
        _needsRead = true;
      });
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _saving = false);
        if (_problem != null || _book?.readOnly != null) _toTop();
      }
    }
  }

  void _cancel() {
    if (!_saving) Navigator.of(context).pop(false);
  }

  void _choose(ModelPickerOption item, {bool follow = false}) {
    if (!_editable || _conflict || item.restriction != null) return;
    if (!follow && !_matchesFilter(item)) return;
    if (follow) _resetFilter();
    FocusScope.of(context).unfocus();
    final book = _book!;
    setState(() {
      if (follow) {
        _draft = book.partner;
      } else if (_follow || !item.matches(_draft)) {
        _draft = item.matches(book.selection)
            ? book.selection
            : item.choice(item.defaultEffort);
      }
      _follow = follow;
      _edited = true;
      _problem = null;
    });
  }

  void _effort(String? value) {
    final item = _book?.find(_draft);
    if (!_editable ||
        _conflict ||
        _follow ||
        item == null ||
        !_matchesFilter(item) ||
        item.restriction != null ||
        value != null && !item.efforts.contains(value)) {
      return;
    }
    setState(() {
      _draft = item.choice(value);
      _edited = true;
      _problem = null;
    });
  }

  void _toTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _filterBy(String? id) {
    setState(() {
      _filter = id;
      _expandedFilters = false;
    });
    _toTop();
  }

  void _toggleFilters() {
    FocusScope.of(context).unfocus();
    setState(() => _expandedFilters = !_expandedFilters);
  }

  void _resetFilter() {
    _query.clear();
    _filterBy(null);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final radius = Radius.circular(context.shape.radius3xl);
    return PopScope<bool>(
      canPop: !_saving,
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: Material(
          color: context.colorScheme.surface,
          clipBehavior: Clip.antiAlias,
          borderRadius: BorderRadius.vertical(
            top: radius,
            bottom: widget.desktop ? radius : Radius.zero,
          ),
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: math.max(
                  0.0,
                  math.min(
                    widget.desktop ? 640.0 : size.height * .90,
                    size.height - keyboard - AppSpacing.xl,
                  ),
                ),
              ),
              child: LayoutBuilder(
                builder: (context, box) => _layout(box.maxHeight),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
