enum LeadStatus {
  active('active', '在任'),
  paused('paused', '暂停'),
  transferPending('transferPending', '待移交'),
  retired('retired', '已退休');

  const LeadStatus(this.wireValue, this.label);

  final String wireValue;
  final String label;

  static LeadStatus fromWire(String? raw) {
    return LeadStatus.values.firstWhere(
      (LeadStatus value) => value.wireValue == raw,
      orElse: () => LeadStatus.active,
    );
  }
}

enum LeadAvatarSource {
  suggested('suggested'),
  picked('picked');

  const LeadAvatarSource(this.wireValue);

  final String wireValue;

  static LeadAvatarSource fromWire(String? raw) {
    return raw == picked.wireValue ? picked : suggested;
  }
}

enum LeadStatusAction {
  pause('pause'),
  resume('resume'),
  retire('retire'),
  transferPending('transferPending');

  const LeadStatusAction(this.wireValue);

  final String wireValue;
}

enum LeadHandoverKind {
  work('work'),
  inquiry('inquiry');

  const LeadHandoverKind(this.wireValue);

  final String wireValue;

  static LeadHandoverKind fromWire(String? raw) {
    return LeadHandoverKind.values.firstWhere(
      (LeadHandoverKind value) => value.wireValue == raw,
      orElse: () => LeadHandoverKind.work,
    );
  }
}

final class LeadHandoverItem {
  const LeadHandoverItem({required this.kind, required this.ref});

  final LeadHandoverKind kind;
  final String ref;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.wireValue,
    'ref': ref,
  };

  static LeadHandoverItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String ref = '${raw['ref'] ?? ''}'.trim();
    if (ref.isEmpty || ref.length > 240) return null;
    return LeadHandoverItem(
      kind: LeadHandoverKind.fromWire('${raw['kind'] ?? ''}'),
      ref: ref,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LeadHandoverItem && other.kind == kind && other.ref == ref;

  @override
  int get hashCode => Object.hash(kind, ref);
}

enum LeadCommandStatus { applied, duplicate, stale, conflict, denied }

final class LeadScope {
  const LeadScope({required this.account, required this.persona});

  final String account;
  final String persona;

  bool get isValid => account.trim().isNotEmpty && persona.trim().isNotEmpty;
  bool get isLocal => account.startsWith('local:');
  bool get isAccount => account.startsWith('account:');

  @override
  bool operator ==(Object other) =>
      other is LeadScope &&
      other.account == account &&
      other.persona == persona;

  @override
  int get hashCode => Object.hash(account, persona);
}

final class LeadAvatarChoice {
  const LeadAvatarChoice({required this.paletteKey, required this.source});

  final String paletteKey;
  final LeadAvatarSource source;
}

final class Lead {
  Lead({
    required this.id,
    required this.name,
    required this.mandate,
    required this.exclusions,
    required Iterable<String> workspaceRefs,
    required Iterable<String> skillRefs,
    required this.defaultEngine,
    required this.mandateRev,
    required this.status,
    required this.avatarKey,
    required this.avatarSource,
    required this.avatarRev,
    Iterable<LeadHandoverItem> handoverItems = const <LeadHandoverItem>[],
    required this.createdAt,
    required this.updatedAt,
  }) : workspaceRefs = List.unmodifiable(workspaceRefs),
       skillRefs = List.unmodifiable(skillRefs),
       handoverItems = List.unmodifiable(handoverItems);

  final String id;
  final String name;
  final String mandate;
  final String exclusions;
  final List<String> workspaceRefs;
  final List<String> skillRefs;
  final String? defaultEngine;
  final int mandateRev;
  final LeadStatus status;
  final String avatarKey;
  final LeadAvatarSource avatarSource;
  final int avatarRev;
  final List<LeadHandoverItem> handoverItems;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isRetired => status == LeadStatus.retired;

  Lead copyWith({
    String? name,
    String? mandate,
    String? exclusions,
    Iterable<String>? workspaceRefs,
    Iterable<String>? skillRefs,
    String? defaultEngine,
    bool clearDefaultEngine = false,
    int? mandateRev,
    LeadStatus? status,
    String? avatarKey,
    LeadAvatarSource? avatarSource,
    int? avatarRev,
    Iterable<LeadHandoverItem>? handoverItems,
    DateTime? updatedAt,
  }) {
    return Lead(
      id: id,
      name: name ?? this.name,
      mandate: mandate ?? this.mandate,
      exclusions: exclusions ?? this.exclusions,
      workspaceRefs: workspaceRefs ?? this.workspaceRefs,
      skillRefs: skillRefs ?? this.skillRefs,
      defaultEngine: clearDefaultEngine
          ? null
          : defaultEngine ?? this.defaultEngine,
      mandateRev: mandateRev ?? this.mandateRev,
      status: status ?? this.status,
      avatarKey: avatarKey ?? this.avatarKey,
      avatarSource: avatarSource ?? this.avatarSource,
      avatarRev: avatarRev ?? this.avatarRev,
      handoverItems: handoverItems ?? this.handoverItems,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'mandate': mandate,
    'exclusions': exclusions,
    'workspaceRefs': workspaceRefs,
    'skillRefs': skillRefs,
    'defaultEngine': defaultEngine,
    'mandateRev': mandateRev,
    'status': status.wireValue,
    'avatarKey': avatarKey,
    'avatarSource': avatarSource.wireValue,
    'avatarRev': avatarRev,
    'handoverItems': handoverItems
        .map((LeadHandoverItem item) => item.toJson())
        .toList(growable: false),
    'createdAt': createdAt.microsecondsSinceEpoch,
    'updatedAt': updatedAt.microsecondsSinceEpoch,
  };

  static Lead? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String id = '${raw['id'] ?? ''}'.trim();
    final String name = '${raw['name'] ?? ''}'.trim();
    final String mandate = '${raw['mandate'] ?? ''}'.trim();
    final Object? created = raw['createdAt'];
    final Object? updated = raw['updatedAt'];
    if (id.isEmpty ||
        name.isEmpty ||
        mandate.isEmpty ||
        created is! int ||
        updated is! int) {
      return null;
    }
    return Lead(
      id: id,
      name: name,
      mandate: mandate,
      exclusions: '${raw['exclusions'] ?? ''}',
      workspaceRefs: _stringList(raw['workspaceRefs']),
      skillRefs: _stringList(raw['skillRefs']),
      defaultEngine: _nullableText(raw['defaultEngine']),
      mandateRev: _positiveInt(raw['mandateRev']),
      status: LeadStatus.fromWire(raw['status'] as String?),
      avatarKey: '${raw['avatarKey'] ?? ''}'.trim(),
      avatarSource: LeadAvatarSource.fromWire(raw['avatarSource'] as String?),
      avatarRev: _positiveInt(raw['avatarRev']),
      handoverItems: _handoverItems(raw['handoverItems']),
      createdAt: DateTime.fromMicrosecondsSinceEpoch(created, isUtc: true),
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(updated, isUtc: true),
    );
  }

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const <String>[];
    return raw
        .whereType<String>()
        .map((String value) => value.trim())
        .where((String value) => value.isNotEmpty)
        .toList(growable: false);
  }

  static List<LeadHandoverItem> _handoverItems(Object? raw) {
    if (raw is! List) return const <LeadHandoverItem>[];
    final Set<LeadHandoverItem> seen = <LeadHandoverItem>{};
    final List<LeadHandoverItem> items = <LeadHandoverItem>[];
    for (final Object? entry in raw) {
      final LeadHandoverItem? item = LeadHandoverItem.fromJson(entry);
      if (item != null && seen.add(item)) items.add(item);
      if (items.length == 64) break;
    }
    return items;
  }

  static String? _nullableText(Object? raw) {
    final String value = '${raw ?? ''}'.trim();
    return value.isEmpty ? null : value;
  }

  static int _positiveInt(Object? raw) {
    if (raw is int && raw > 0) return raw;
    return 1;
  }
}

final class LeadCommandResult {
  const LeadCommandResult(this.status, {this.lead, this.reason});

  const LeadCommandResult.applied(Lead value)
    : status = LeadCommandStatus.applied,
      lead = value,
      reason = null;

  const LeadCommandResult.duplicate(Lead value)
    : status = LeadCommandStatus.duplicate,
      lead = value,
      reason = null;

  const LeadCommandResult.stale(Lead? current)
    : status = LeadCommandStatus.stale,
      lead = current,
      reason = 'stale';

  const LeadCommandResult.conflict()
    : status = LeadCommandStatus.conflict,
      lead = null,
      reason = 'action-conflict';

  const LeadCommandResult.denied(String code, {Lead? current})
    : status = LeadCommandStatus.denied,
      lead = current,
      reason = code;

  final LeadCommandStatus status;
  final Lead? lead;
  final String? reason;

  bool get isSuccess =>
      status == LeadCommandStatus.applied ||
      status == LeadCommandStatus.duplicate;
}
