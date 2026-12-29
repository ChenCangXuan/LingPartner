part of 'partner_model_picker.dart';

/// 非伙伴入口只接收当前目标的展示数据和受限回调，不接受伙伴的 ModelCommand。
enum ModelTargetKind { phone, lead }

typedef ModelTargetId = ({ModelTargetKind kind, String id});
typedef ModelChoice = ({String sourceId, String modelId, String? effort});

/// 由上层根据本机授权、网络和验证结果明确提供，不能根据模型名或地址推断。
enum ModelConnection {
  phoneDirect('手机直连 · 需联网'),
  computer('需电脑在线'),
  unchecked('连接待检测');

  const ModelConnection(this.label);
  final String label;
}

/// 一条目录展示项。来源和型号以不可变标识区分，显示名不参与写入。
final class ModelPickerOption {
  const ModelPickerOption({
    required this.sourceId,
    required this.sourceName,
    required this.revision,
    required this.modelId,
    required this.label,
    required this.connection,
    this.authorized = false,
    this.unavailableReason,
    this.efforts = const [],
    this.defaultEffort,
    this.images = false,
    this.tools = false,
  });

  final String sourceId, sourceName, modelId, label;
  final int revision;
  final ModelConnection connection;
  final bool authorized, images, tools;
  final String? unavailableReason, defaultEffort;
  final List<String> efforts;

  String? get restriction {
    if (unavailableReason?.trim().isNotEmpty == true) return unavailableReason;
    if (connection == ModelConnection.unchecked) return '连接待检测';
    if (!authorized) return '需要使用授权';
    return null;
  }

  ModelChoice choice(String? effort) =>
      (sourceId: sourceId, modelId: modelId, effort: effort);

  bool matches(ModelChoice? value) =>
      sourceId == value?.sourceId && modelId == value?.modelId;
}

/// 当前生效值来自负责端。跟随时 [selection] 和 [partner] 都是伙伴实际选择。
/// [version] 用于当前目标的并发检查。展示用文字由上层提供脱敏后的用户文案。
/// 负责人初始跟随由负责端明确返回 following=true，面板不根据空选择猜测。
final class ModelTargetSnapshot {
  const ModelTargetSnapshot({
    required this.target,
    required this.version,
    required this.options,
    required this.selection,
    this.following = false,
    this.partner,
    this.readOnlyReason,
  });

  final ModelTargetId target;
  final int version;
  final List<ModelPickerOption> options;
  final ModelChoice? selection, partner;
  final bool following;
  final String? readOnlyReason;
}

/// 只交出一次明确选择。跟随时 choice 是用户刚核对过的伙伴选择，
/// 负责端须复核目标、授权、版本、来源修订和伙伴选择，保存跟随关系。
typedef ModelTargetChange = ({
  ModelTargetId target,
  int expectedVersion,
  int sourceRevision,
  ModelChoice choice,
  bool followPartner,
});

typedef ModelTargetRead = Future<ModelTargetSnapshot> Function(ModelTargetId);

/// 即使别人刚好保存了同一个值，也必须区分本次应用成功和版本冲突。
typedef ModelTargetReceipt = ({bool applied, ModelTargetSnapshot snapshot});
typedef ModelTargetApply = Future<ModelTargetReceipt> Function(
  ModelTargetChange,
);
typedef ModelTargetManage = Future<void> Function(BuildContext, ModelTargetId);

/// [read]、[apply] 应绑定打开时的账号、设备和工作区，拒绝过期授权。
/// [apply] 成功时返回 applied=true 和版本递增的最新状态。
/// 冲突时返回 applied=false 和对方的状态，权限变化请同时给出只读原因，失败抛错。
/// 不提供 [apply] 时只读，不提供 [manage] 时不开放供应商管理。
final class PartnerModelTarget {
  const PartnerModelTarget.phone({
    required String deviceId,
    required this.read,
    this.apply,
    this.manage,
  }) : kind = ModelTargetKind.phone,
       id = deviceId,
       name = null;

  /// leadId 应在账号内唯一。工作区内的局部编号需带工作区标识。
  const PartnerModelTarget.lead({
    required String leadId,
    required String leadName,
    required this.read,
    this.apply,
    this.manage,
  }) : kind = ModelTargetKind.lead,
       id = leadId,
       name = leadName;

  final ModelTargetKind kind;
  final String id;
  final String? name;
  final ModelTargetRead read;
  final ModelTargetApply? apply;
  final ModelTargetManage? manage;

  ModelTargetId get identity => (kind: kind, id: id);
  bool get isLead => kind == ModelTargetKind.lead;
  String get title => isLead ? '$name用的模型' : '手机办事模型';
  String get scope =>
      isLead ? '只影响这位负责人接下来的工作，伙伴和其他人保持原设置。' : '只用于这部手机新的智能步骤。定时和固定动作无需模型。';
}

/// 同名判断始终使用未筛选的目录。显示用的渠道前缀不参与模型匹配或提交。
typedef _ModelName = ({String provider, String label, String id});

typedef _ModelCaption = ({
  String provider,
  String title,
  String? origin,
  String? fullId,
});

extension _DistinctName on _ModelName {
  String? get _channel {
    final end = id.indexOf(RegExp(r'[/:]'));
    if (end <= 0 || end == id.length - 1) return null;
    return id.substring(0, end);
  }

  _ModelCaption caption(Iterable<_ModelName> directory) {
    final peers = directory.where((other) => other.label == label).toList();
    if (peers.length < 2) {
      return (provider: provider, title: label, origin: null, fullId: null);
    }
    // 不同供应商已能区分时，只有输入栏需要额外显示供应商。
    if (peers.where((other) => other.provider == provider).length == 1) {
      return (provider: provider, title: label, origin: provider, fullId: id);
    }
    final channel = _channel;
    if (channel != null &&
        channel != label &&
        !peers.any((other) => other.provider == channel) &&
        peers.where((other) => other._channel == channel).length == 1) {
      return (provider: provider, title: label, origin: channel, fullId: id);
    }
    // 前缀仍然相同，直接用完整标识替代名称，避免重复显示型号。
    return (provider: provider, title: id, origin: null, fullId: id);
  }
}

extension _CaptionText on _ModelCaption {
  String get besideProvider =>
      origin == null || origin == provider ? title : '$origin · $title';
}

extension _OptionName on ModelPickerOption {
  _ModelName get name => (provider: this.sourceName, label: label, id: modelId);
}

final class _PickerBook {
  _PickerBook._({
    required this.version,
    required this.options,
    required this.selection,
    this.partner,
    this.following = false,
    this.readOnly,
    this.localMagpie,
    this.partnerConfig,
  }) {
    final ids = <(String, String)>{};
    final revisions = <String, int>{};
    if (version < 0) throw const FormatException();
    for (final item in options) {
      if (item.sourceId.trim().isEmpty ||
          item.modelId.trim().isEmpty ||
          item.revision < 0 ||
          !ids.add((item.sourceId, item.modelId)) ||
          (revisions[item.sourceId] ??= item.revision) != item.revision) {
        throw const FormatException();
      }
    }
  }

  final int version;
  final List<ModelPickerOption> options;
  final ModelChoice? selection, partner;
  final bool following;
  final String? readOnly;
  final Uri? localMagpie;
  final RouterModelConfig? partnerConfig;

  ModelPickerOption? find(ModelChoice? value) =>
      options.where((m) => m.matches(value)).firstOrNull;

  factory _PickerBook.target(
    PartnerModelTarget target,
    ModelTargetSnapshot data,
  ) {
    if (data.target != target.identity ||
        (data.following &&
            (!target.isLead || data.selection != data.partner))) {
      throw const FormatException();
    }
    return _PickerBook._(
      version: data.version,
      options: List.unmodifiable(data.options),
      selection: data.selection,
      partner: target.isLead ? data.partner : null,
      following: data.following,
      readOnly:
          data.readOnlyReason ??
          (target.apply == null ? '目前只能查看，请联系设备机主确认修改权限。' : null),
    );
  }

  factory _PickerBook.partner(ModelValues data) {
    if (data['error'] != null ||
        data['version'] is! int ||
        data['sources'] is! List) {
      throw const FormatException();
    }
    final selected = RouterModelConfig.tryParse(data['selected']);
    if ((data['selected'] != null && selected == null) ||
        (selected == null) != (data['current'] == null)) {
      throw const FormatException();
    }
    return _PickerBook._(
      version: data['version']! as int,
      selection: selected == null
          ? null
          : (
              sourceId: data['current']! as String,
              modelId: selected.defaultModelId,
              effort: selected.reasoningEffort,
            ),
      partnerConfig: selected,
      localMagpie: data['localMagpie'] is String
          ? Uri.tryParse(data['localMagpie']! as String)
          : null,
      options: [
        for (final source in sourcesOf(data))
          for (final m in modelsOf(source))
            ModelPickerOption(
              sourceId: source['id']! as String,
              sourceName: sourceName(source),
              revision: source['revision']! as int,
              modelId: m.config.defaultModelId,
              label: m.label,
              connection: ModelConnection.computer,
              authorized: true,
              efforts: m.config.supportedEfforts,
              defaultEffort: m.config.reasoningEffort,
              images: m.config.multimodal,
              tools: m.config.supportsTools == true,
            ),
      ],
    );
  }

  String describeSelection({bool identify = false}) =>
      '${following ? '跟随伙伴 · ' : ''}${describe(selection, identify: identify)}';

  String describe(ModelChoice? choice, {bool identify = false}) {
    if (choice == null) return '尚未选择模型';
    final item = find(choice);
    if (item == null) return '原模型已不在目录中';
    final caption = item.name.caption(options.map((m) => m.name));
    return [
      item.sourceName,
      if (identify && caption.origin != item.sourceName)
        caption.fullId ?? caption.title
      else
        caption.besideProvider,
      if (choice.effort != null)
        _level(choice.effort!)
      else if (item.efforts.isNotEmpty)
        '自动',
      if (identify &&
          caption.origin == item.sourceName &&
          item.label != item.modelId)
        item.modelId,
    ].join(' · ');
  }
}

/// 只指向已提供的管理能力。供应商设置可以核对连接，授权仍需实际持有人确认。
extension _RestrictionHint on ModelPickerOption {
  String? hintFor({required bool canManage, required bool phone}) {
    if (unavailableReason?.trim().isNotEmpty == true) return unavailableReason;
    if (connection == ModelConnection.unchecked) {
      if (canManage) return '请在「供应商」中检查连接';
      return phone ? '请联系供应商检查这部手机的连接' : '请联系机主检查供应商连接';
    }
    if (authorized) return null;
    if (connection == ModelConnection.computer) {
      return phone ? '请电脑机主授权这部手机使用此来源' : '请联系电脑机主取得使用授权';
    }
    return '请联系供应商确认此设备的使用授权';
  }
}
