import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/partner_model_picker.dart';
import '../../../widgets/common/partner_model_usage_row.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../application/lead_identity_watch.dart';
import '../application/lead_scope_resolver.dart';
import '../data/partner_lead_registry.dart';
import '../domain/lead_models.dart';
import '../domain/lead_palette.dart';
import 'lead_avatar_picker.dart';
import '../../../core/config/keystore_secret_store.dart';
import '../../../core/config/router_settings.dart';
import '../../../router/process_model_client.dart';
import '../application/lead_profile_generator.dart';
import '../domain/lead_profile.dart';
import 'lead_profile_fields.dart';
import 'lead_editor_support.dart';
import 'lead_model_entry.dart';
import 'lead_status_section.dart';

part 'lead_editor_form.dart';

class LeadEditorPage extends StatefulWidget {
  const LeadEditorPage({
    super.key,
    required LeadScope this.scope,
    required LeadRegistry this.registry,
    this.generate,
    this.lead,
    this.existingLeads = const <Lead>[],
    this.nextInt,
    this.watchIdentity = false,
    this.scopeResolver,
    this.modelTarget,
    this.onModelClosed,
    this.desktop = false,
    this.folderLabel,
  }) : workspace = null,
       appoint = null,
       onAppointed = null,
       onCancel = null,
       tools = const [],
       names = const [];

  const LeadEditorPage.workspace({
    super.key,
    required String this.workspace,
    required LeadGenerate this.generate,
    required Future<LeadDraft> Function(LeadDraft) this.appoint,
    required this.tools,
    required this.names,
    this.onAppointed,
    this.onCancel,
  }) : scope = null,
       registry = null,
       lead = null,
       existingLeads = const [],
       nextInt = null,
       watchIdentity = false,
       scopeResolver = null,
       modelTarget = null,
       onModelClosed = null,
       desktop = false,
       folderLabel = null;

  final ValueChanged<LeadDraft>? onAppointed;
  final VoidCallback? onCancel;
  final String? workspace;
  final List<String> tools, names;
  final LeadGenerate? generate;
  final Future<LeadDraft> Function(LeadDraft)? appoint;

  final PartnerModelTarget? modelTarget;
  final VoidCallback? onModelClosed;
  final bool desktop;

  /// Registered folders stay distinct from editable free-form labels.
  final String? Function(String ref)? folderLabel;
  final LeadScope? scope;
  final LeadRegistry? registry;
  final Lead? lead;
  final List<Lead> existingLeads;
  final int Function(int max)? nextInt;
  final bool watchIdentity;
  final LeadScopeResolver? scopeResolver;

  @override
  State<LeadEditorPage> createState() => _LeadEditorPageState();
}

class _LeadEditorPageState extends State<LeadEditorPage> {
  final _profile = LeadProfileFields();
  String? _notice;
  String? _impact;
  Future<void> _loadImpact(Lead lead) async {
    final epoch = _identityEpoch;
    String? message;
    try {
      final open = await widget.registry!.inspectHandover(
        widget.scope!,
        lead.id,
      );
      final work = open
          .where((item) => item.kind == LeadHandoverKind.work)
          .length;
      if (open.isNotEmpty) {
        message =
            '在办 $work 件 · 待答 ${open.length - work} 条。修改分工会影响后续处理，原事项仍归这位负责人。';
      }
    } on Object {
      message = '未能核对在办事项和待答问询，请在修改分工前确认。';
    }
    if (message != null && _stillSameIdentity(epoch)) {
      setState(() => _impact = message);
    }
  }

  final TextEditingController _name = TextEditingController();
  final TextEditingController _mandate = TextEditingController();
  final TextEditingController _exclusions = TextEditingController();
  final TextEditingController _workspaces = TextEditingController();
  final TextEditingController _skills = TextEditingController();

  late final int Function(int max) _nextInt;
  late final String _appointActionId;
  String? _reviseActionId;
  String? _avatarActionId;
  late String _avatarKey;
  late LeadAvatarSource _avatarSource;
  bool _avatarDirty = false;
  bool _busy = false;
  bool _changed = false;
  bool _paletteExpanded = false;
  String? _paletteOriginalKey;
  LeadAvatarSource? _paletteOriginalSource;
  bool _paletteOriginalDirty = false;
  bool _identityInvalidated = false;
  int _identityEpoch = 0;
  LeadIdentityWatch? _identityWatch;
  late final LeadScopeResolver _resolver;
  String? _defaultEngine;
  String? _error;
  String? _nameError;
  String? _mandateError;
  Lead? _current;

  bool get _isNew => widget.lead == null;

  bool get _canEdit => !(_current?.isRetired ?? false) && !_busy;

  bool _canUseContext(int epoch) =>
      mounted && !_identityInvalidated && epoch == _identityEpoch;

  NavigatorState? _navigatorFor(int epoch) =>
      _canUseContext(epoch) ? Navigator.of(context) : null;

  @override
  void initState() {
    super.initState();
    _nextInt = widget.nextInt ?? math.Random.secure().nextInt;
    _resolver =
        widget.scopeResolver ??
        LeadScopeResolver(
          personaOverride: widget.scope?.persona,
          portProvider: () => AppRuntimeContainer.instance.remoteSessionPort,
        );
    _appointActionId = const Uuid().v4();
    _current = widget.lead;
    final Lead? lead = widget.lead;
    if (lead != null) {
      if (!lead.isRetired) unawaited(_loadImpact(lead));
      _name.text = lead.name;
      final profile = LeadProfile.read(lead.mandate);
      _mandate.text = profile.mandate;
      _profile.load(profile);
      _exclusions.text = lead.exclusions;
      _workspaces.text = lead.workspaceRefs
          .where((ref) => widget.folderLabel?.call(ref) == null)
          .join('，');
      _skills.text = lead.skillRefs.join('，');
      _defaultEngine = lead.defaultEngine;
      _avatarKey = lead.avatarKey;
      _avatarSource = lead.avatarSource;
    } else {
      _avatarKey = LeadPaletteCatalog.suggestKey(
        leads: widget.existingLeads,
        nextInt: _nextInt,
      );
      _avatarSource = LeadAvatarSource.suggested;
    }
    if (widget.watchIdentity) {
      _identityWatch = LeadIdentityWatch(
        watchRemote: !widget.scope!.isLocal,
        onChanged: _onIdentityChanged,
      )..start();
    }
  }

  @override
  void dispose() {
    _identityWatch?.dispose();
    _profile.dispose();
    _name.dispose();
    _mandate.dispose();
    _exclusions.dispose();
    _workspaces.dispose();
    _skills.dispose();
    super.dispose();
  }

  void _onProfileChanged() {
    _reviseActionId = null;
    if (_error != null) {
      setState(() => _error = null);
    }
  }

  void _onIdentityChanged(LeadIdentityChange change) {
    if (!mounted || _identityInvalidated) return;
    if (change == LeadIdentityChange.companion) {
      _invalidateForIdentity();
      return;
    }
    if (widget.scope!.isLocal) return;
    unawaited(_scopeStillValid());
  }

  Iterable<String> _personas() =>
      AppRuntimeContainer.instance.partnerDataLayer?.personaKeys ??
      CompanionProfileStore.builtInPersonas;

  Future<bool> _scopeStillValid() async {
    if (_identityInvalidated || !mounted) return false;
    if (!widget.watchIdentity) return true;
    if (widget.scope!.isLocal) return true;
    final int epoch = _identityEpoch;
    LeadScope? current;
    try {
      current = await _resolver.resolve(_personas());
    } on Object {
      current = null;
    }
    if (!mounted || _identityInvalidated || epoch != _identityEpoch) {
      return false;
    }
    if (current != widget.scope) {
      _invalidateForIdentity();
      return false;
    }
    return true;
  }

  bool _avatarChanged(Lead? current) {
    if (_isNew || current == null) return true;
    return current.avatarKey != _avatarKey ||
        current.avatarSource != _avatarSource;
  }

  void _openPalette() {
    if (!_canEdit || _paletteExpanded) return;
    setState(() {
      _paletteOriginalKey = _avatarKey;
      _paletteOriginalSource = _avatarSource;
      _paletteOriginalDirty = _avatarDirty;
      _paletteExpanded = true;
    });
  }

  void _togglePalette() {
    if (_paletteExpanded) {
      _confirmPalette();
    } else {
      _openPalette();
    }
  }

  void _confirmPalette() {
    if (!_paletteExpanded) return;
    setState(() {
      _paletteExpanded = false;
      _paletteOriginalKey = null;
      _paletteOriginalSource = null;
    });
  }

  void _cancelPalette() {
    if (!_paletteExpanded) return;
    setState(() {
      if (_paletteOriginalKey != null) {
        _avatarKey = _paletteOriginalKey!;
        _avatarSource = _paletteOriginalSource ?? LeadAvatarSource.suggested;
        _avatarDirty = _paletteOriginalDirty;
        _avatarActionId = null;
      }
      _paletteExpanded = false;
      _paletteOriginalKey = null;
      _paletteOriginalSource = null;
    });
  }

  void _pickAvatar(LeadAvatarChoice choice) {
    if (!_canEdit) return;
    setState(() {
      _avatarKey = choice.paletteKey;
      _avatarSource = choice.source;
      _avatarDirty = _avatarChanged(_current);
      _avatarActionId = null;
      _error = null;
    });
  }

  void _rerollAvatar() {
    if (!_canEdit) return;
    final String next = LeadPaletteCatalog.suggestKey(
      leads: widget.existingLeads,
      excludeKey: _avatarKey,
      nextInt: _nextInt,
    );
    setState(() {
      _avatarKey = next;
      _avatarSource = LeadAvatarSource.suggested;
      _avatarDirty = _avatarChanged(_current);
      _avatarActionId = null;
      _error = null;
    });
  }

  void _invalidateForIdentity() {
    if (!mounted) return;
    _identityEpoch++;
    _profile.description.clear();
    _profile.load(const LeadProfile(''));
    _name.clear();
    _mandate.clear();
    _exclusions.clear();
    _workspaces.clear();
    _skills.clear();
    setState(() {
      _identityInvalidated = true;
      _paletteExpanded = false;
      _paletteOriginalKey = null;
      _paletteOriginalSource = null;
      _avatarDirty = false;
      _busy = false;
      _changed = false;
      _current = null;
      _error = null;
      _nameError = null;
      _mandateError = null;
      _defaultEngine = null;
    });
  }

  Future<void> _generate() async {
    final epoch = _identityEpoch;
    final result = await AppCenterDialog.showBuilder<LeadDraft>(
      context,
      useRootNavigator: true,
      builder: (_) => LeadDraftDialog(
        initial: _profile.description.text,
        workspace: widget.workspace,
        onInput: (s) {
          if (_stillSameIdentity(epoch)) _profile.description.text = s;
        },
        generate: (description) async {
          Future<void> guard() async {
            if (!_stillSameIdentity(epoch) || !await _scopeStillValid()) {
              throw StateError('identity');
            }
          }

          await guard();
          if (widget.generate case final generate?) {
            return generate(description);
          }
          return generateLeadProfile(
            description: description,
            guard: guard,
            client: await ProcessModelClient.ensure(
              RouterSettings(secrets: KeystoreSecretStore()),
            ),
          );
        },
      ),
    );
    if (result == null || !_stillSameIdentity(epoch)) return;
    setState(() {
      _name.text = result['name'] as String;
      _mandate.text = result['mandate'] as String;
      _exclusions.text = result['exclusions'] as String;
      _profile.load(
        LeadProfile(
          _mandate.text,
          method: result['method'] as String,
          preference: result['preference'] as String,
          context: result['context'] as String,
          report: result['report'] as String,
          reportEnabled: _profile.enabled,
        ),
      );
      if (widget.tools.contains(result['tool'])) {
        _defaultEngine = result['tool'] as String;
      }
      _reviseActionId = null;
      _nameError = _mandateError = _error = null;
      _notice = result['unavailable'] == true
          ? '建议的工具当前不可用，已保留原选择。'
          : '草稿已填入，可继续修改。';
    });
  }

  Future<void> _save() async {
    if (_busy || _identityInvalidated) return;
    final int epoch = _identityEpoch;
    if (!await _scopeStillValid() || !_stillSameIdentity(epoch)) return;
    final String name = _name.text.trim();
    final String mandate = _profile.read(_mandate.text.trim()).encode();
    if (name.length > 80 ||
        mandate.length > 1200 ||
        _exclusions.text.trim().length > 1200) {
      setState(() => _error = '姓名最多 80 字，职责与偏好合计最多 1200 字，边界最多 1200 字。');
      return;
    }
    final String exclusions = _exclusions.text.trim();
    final labels = parseLeadList(_workspaces.text);
    if (labels.any((ref) => widget.folderLabel?.call(ref) != null)) {
      setState(() => _error = '请到工作区选择已登记的目录。');
      return;
    }
    final workspaces = <String>[
      for (final ref in _current?.workspaceRefs ?? const <String>[])
        if (widget.folderLabel?.call(ref) != null) ref,
      ...labels,
    ];
    final List<String> skills = parseLeadList(_skills.text);
    final String? engine = normalizeLeadEngine(_defaultEngine);
    if (name.isEmpty || _mandate.text.trim().isEmpty) {
      setState(() {
        _nameError = name.isEmpty ? '请填写姓名' : null;
        _mandateError = _mandate.text.trim().isEmpty ? '请填写职责' : null;
        _error = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _nameError = null;
      _mandateError = null;
      _error = null;
    });
    try {
      if (widget.appoint case final appoint?) {
        final saved = await appoint({
          'actionId': _appointActionId,
          'name': name,
          'mandate': mandate,
          'exclusions': exclusions,
          'avatarKey': _avatarKey,
          'picked': _avatarSource == LeadAvatarSource.picked,
          'tool': engine,
        });
        if (!mounted || !_stillSameIdentity(epoch)) return;
        if (saved['error'] case final String message) {
          setState(() => _error = message);
          return;
        }
        if (saved['id'] is! String) throw const FormatException();
        if (widget.onAppointed case final complete?) {
          complete(saved);
        } else {
          Navigator.of(context).pop(saved);
        }
        return;
      }
      if (_isNew) {
        final LeadCommandResult result = await widget.registry!.appointLead(
          widget.scope!,
          actionId: _appointActionId,
          name: name,
          mandate: mandate,
          exclusions: exclusions,
          workspaceRefs: workspaces,
          skillRefs: skills,
          defaultEngine: engine,
          avatar: LeadAvatarChoice(
            paletteKey: _avatarKey,
            source: _avatarSource,
          ),
        );
        if (!_stillSameIdentity(epoch)) return;
        if (!result.isSuccess) {
          setState(() => _error = leadFailureMessage(result));
          return;
        }
        _navigatorFor(epoch)?.pop(true);
        return;
      }
      Lead current = _current!;
      if (current.isRetired) {
        setState(() => _error = '已退休的负责人只保留历史，不能再修改。');
        return;
      }
      bool wrote = false;
      if (leadProfileChanged(
        current,
        name: _name.text,
        mandate: mandate,
        exclusions: _exclusions.text,
        workspaces: workspaces,
        skills: skills,
        defaultEngine: _defaultEngine,
      )) {
        _reviseActionId ??= const Uuid().v4();
        final LeadCommandResult revised = await widget.registry!.reviseLead(
          widget.scope!,
          leadId: current.id,
          actionId: _reviseActionId!,
          expectedMandateRev: current.mandateRev,
          name: name,
          mandate: mandate,
          exclusions: exclusions,
          workspaceRefs: workspaces,
          skillRefs: skills,
          defaultEngine: engine,
        );
        if (!_stillSameIdentity(epoch)) return;
        if (!revised.isSuccess) {
          setState(() {
            _current = revised.lead ?? current;
            _error = leadFailureMessage(revised);
          });
          return;
        }
        current = revised.lead!;
        _current = current;
        wrote = true;
      }
      if (_avatarDirty &&
          (current.avatarKey != _avatarKey ||
              current.avatarSource != _avatarSource)) {
        _avatarActionId ??= const Uuid().v4();
        final LeadCommandResult recolored = await widget.registry!
            .setLeadAvatar(
              widget.scope!,
              leadId: current.id,
              actionId: _avatarActionId!,
              expectedAvatarRev: current.avatarRev,
              paletteKey: _avatarKey,
              source: _avatarSource,
            );
        if (!_stillSameIdentity(epoch)) return;
        if (!recolored.isSuccess) {
          final Lead latest = recolored.lead ?? current;
          setState(() {
            _current = latest;
            _avatarKey = latest.avatarKey;
            _avatarSource = latest.avatarSource;
            _avatarDirty = false;
            _error = wrote
                ? '资料已保存，但颜色没有更新。${leadFailureMessage(recolored)}'
                : leadFailureMessage(recolored);
          });
          return;
        }
        current = recolored.lead!;
        _current = current;
        wrote = true;
      }
      _navigatorFor(epoch)?.pop(wrote);
    } on Object {
      if (!_stillSameIdentity(epoch)) return;
      setState(() => _error = '没有保存成功，请稍后再试。');
    } finally {
      if (_stillSameIdentity(epoch)) {
        setState(() => _busy = false);
      }
    }
  }

  bool _stillSameIdentity(int epoch) =>
      mounted && !_identityInvalidated && epoch == _identityEpoch;

  Future<void> _changeStatus(LeadStatusAction action) async {
    if (_busy || _identityInvalidated) return;
    final int guardEpoch = _identityEpoch;
    if (!await _scopeStillValid() || !_stillSameIdentity(guardEpoch)) return;
    final Lead current = _current!;
    if (current.isRetired) return;
    final int epoch = _identityEpoch;
    LeadStatusAction effective = action;
    List<LeadHandoverItem> handover = const <LeadHandoverItem>[];
    if (action == LeadStatusAction.retire) {
      setState(() {
        _busy = true;
        _error = null;
      });
      try {
        handover = await widget.registry!.inspectHandover(
          widget.scope!,
          current.id,
        );
      } on Object {
        if (!_stillSameIdentity(epoch)) return;
        setState(() {
          _busy = false;
          _error = '没有核对到未结事项，请稍后再试。';
        });
        return;
      }
      if (!_stillSameIdentity(epoch)) return;
      setState(() => _busy = false);
      if (handover.isNotEmpty) {
        effective = LeadStatusAction.transferPending;
      } else {
        final bool? confirmed = await _confirmDirectRetire(epoch);
        if (confirmed != true || !_stillSameIdentity(epoch)) return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final LeadCommandResult result = await widget.registry!.setLeadStatus(
        widget.scope!,
        leadId: current.id,
        actionId: const Uuid().v4(),
        expectedMandateRev: current.mandateRev,
        action: effective,
        handoverItems: handover,
      );
      if (!_stillSameIdentity(epoch)) return;
      if (!result.isSuccess) {
        setState(() {
          _current = result.lead ?? current;
          _error = leadFailureMessage(result);
        });
        return;
      }
      final Lead next = result.lead!;
      _current = next;
      _changed = true;
      final String message = switch (effective) {
        LeadStatusAction.pause => '已暂停',
        LeadStatusAction.resume =>
          current.status == LeadStatus.transferPending ? '已继续在任，待移交已取消' : '已恢复',
        LeadStatusAction.retire =>
          next.status == LeadStatus.transferPending
              ? '仍有未结事项，已列为待移交，尚未退休'
              : '已标记退休',
        LeadStatusAction.transferPending => '已列为待移交，尚未退休',
      };
      AppToast.show(_canUseContext(epoch) ? context : null, message: message);
      if (_stillSameIdentity(epoch)) setState(() {});
    } on Object {
      if (!_stillSameIdentity(epoch)) return;
      setState(() => _error = '没有更新状态，请稍后再试。');
    } finally {
      if (_stillSameIdentity(epoch)) {
        setState(() => _busy = false);
      }
    }
  }

  Future<bool?> _confirmDirectRetire(int epoch) {
    if (!_canUseContext(epoch)) return Future<bool?>.value();
    return showDirectRetireConfirmation(context);
  }

  void _refreshProfile() {
    _onProfileChanged();
    setState(() {});
  }

  void _selectEngine(String value) {
    if (!_canEdit || _identityInvalidated) return;
    _reviseActionId = null;
    setState(() => _defaultEngine = value.isEmpty ? null : value);
  }

  @override
  Widget build(BuildContext context) {
    final Lead? current = _current;
    final bool canEdit = _canEdit && !_identityInvalidated;
    final String title = _isNew ? '新建负责人' : '负责人资料';
    return PrimaryPageScaffold(
      title: title,
      contentPadding: PageInset.pageMargin,
      topBar: AppTopBar(
        title: title,
        leading: AppTopBarButton.back(context, onPressed: widget.onCancel),
      ),
      bottomNavigationBar: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.sm,
              AppSpacing.pageMargin,
              AppSpacing.md,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: AppButton(
                    variant: AppButtonVariant.secondary,
                    width: AppButtonWidth.fill,
                    label: current?.isRetired == true || _identityInvalidated
                        ? '返回'
                        : '取消',
                    onPressed: _busy
                        ? null
                        : widget.onCancel ??
                              () => Navigator.of(context).pop<Object?>(
                                widget.workspace != null
                                    ? null
                                    : _identityInvalidated
                                    ? false
                                    : _changed,
                              ),
                  ),
                ),
                if (!_identityInvalidated &&
                    current?.isRetired != true) ...<Widget>[
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: AppButton(
                      key: const ValueKey<String>('leads.editor.save'),
                      width: AppButtonWidth.fill,
                      label: widget.workspace != null
                          ? '确认任命'
                          : _isNew
                          ? '创建负责人'
                          : '保存修改',
                      loading: _busy,
                      onPressed: canEdit ? _save : null,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      body: _identityInvalidated
          ? const LeadIdentityLostView()
          : _buildForm(context, current, canEdit),
    );
  }
}
