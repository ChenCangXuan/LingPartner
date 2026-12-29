import '../features/leads/domain/lead_models.dart';
import '../features/leads/domain/lead_palette.dart';
import 'desktop_lead_registry.dart';
import 'windows_launch.dart';

/// The window never chooses the account. The registry ignores this scope and
/// the background binds the verified storage owner of the running service.
const LeadScope _windowScope = LeadScope(
  account: 'window-page-only',
  persona: 'window-page-only',
);

const String _originalName = '冒烟负责人';
const String _revisedName = '冒烟负责人（已核对）';
const String _originalMandate = '核对隔离目录中的负责人读写';
const String _revisedMandate = '核对隔离目录中的负责人读写并回执';
const String _exclusions = '不写用户目录';
const List<String> _workspaces = <String>['隔离目录'];
const List<String> _skills = <String>['冒烟核对'];
const String _pickedKey = 'pine';
const String _recoloredKey = 'dusk';
const String _suggestedName = '冒烟建议色负责人';
const String _suggestedMandate = '核对实际分配的头像色键';

const LeadAvatarChoice _pickedAvatar = LeadAvatarChoice(
  paletteKey: _pickedKey,
  source: LeadAvatarSource.picked,
);

void _expect(bool ok, String what) {
  if (!ok) throw StateError('desktop-lead-smoke:$what');
}

DesktopLeadRegistry _registry(DesktopNotesConnection window) =>
    DesktopLeadRegistry(window.request);

Lead _single(Iterable<Lead> leads, String name, String what) {
  final List<Lead> named = leads
      .where((Lead lead) => lead.name == name)
      .toList(growable: false);
  _expect(named.length == 1, what);
  return named.single;
}

Future<Lead> _read(DesktopLeadRegistry registry, String leadId) async {
  final Lead? lead = await registry.readLead(_windowScope, leadId);
  _expect(lead != null, 'read');
  return lead!;
}

Future<LeadCommandResult> _appoint(DesktopLeadRegistry registry) =>
    registry.appointLead(
      _windowScope,
      actionId: 'smoke-lead-create',
      name: _originalName,
      mandate: _originalMandate,
      exclusions: _exclusions,
      workspaceRefs: _workspaces,
      skillRefs: _skills,
      avatar: _pickedAvatar,
    );

Future<LeadCommandResult> _suggest(DesktopLeadRegistry registry) =>
    registry.appointLead(
      _windowScope,
      actionId: 'smoke-lead-suggested',
      name: _suggestedName,
      mandate: _suggestedMandate,
    );

Future<LeadCommandResult> _revise(
  DesktopLeadRegistry registry,
  String leadId, {
  required String actionId,
  required int expectedMandateRev,
  required String name,
  required String mandate,
}) => registry.reviseLead(
  _windowScope,
  leadId: leadId,
  actionId: actionId,
  expectedMandateRev: expectedMandateRev,
  name: name,
  mandate: mandate,
  exclusions: _exclusions,
  workspaceRefs: _workspaces,
  skillRefs: _skills,
);

/// The first window appoints one lead. The same operation sent again returns
/// the original receipt and never adds a second person.
Future<Lead> createSmokeLead(DesktopNotesConnection window) async {
  final DesktopLeadRegistry registry = _registry(window);
  final int before = (await registry.listLeads(_windowScope)).length;
  final LeadCommandResult created = await _appoint(registry);
  _expect(created.status == LeadCommandStatus.applied, 'create');
  final Lead lead = created.lead!;
  _expect(
    lead.name == _originalName &&
        lead.mandate == _originalMandate &&
        lead.status == LeadStatus.active &&
        lead.mandateRev == 1 &&
        lead.avatarRev == 1 &&
        lead.avatarKey == _pickedKey &&
        lead.avatarSource == LeadAvatarSource.picked,
    'created lead',
  );
  final Lead read = await _read(registry, lead.id);
  _expect(
    read.name == _originalName && read.avatarKey == _pickedKey,
    'read back',
  );
  final LeadCommandResult replay = await _appoint(registry);
  _expect(
    replay.status == LeadCommandStatus.duplicate &&
        replay.lead!.id == lead.id,
    'replay',
  );
  _expect(
    (await registry.listLeads(_windowScope)).length == before + 1,
    'one person',
  );
  return lead;
}

/// The window picks no colour. The background draws one and a replay of the
/// same operation keeps that drawn colour. Nothing is returned to the caller
/// on purpose: the name is fixed, so the next window looks the lead up in the
/// roster it reads for itself.
Future<void> createSuggestedSmokeLead(DesktopNotesConnection window) async {
  final DesktopLeadRegistry registry = _registry(window);
  final int before = (await registry.listLeads(_windowScope)).length;
  final LeadCommandResult created = await _suggest(registry);
  _expect(created.status == LeadCommandStatus.applied, 'suggested create');
  final Lead lead = created.lead!;
  _expect(
    LeadPaletteCatalog.contains(lead.avatarKey) &&
        lead.avatarSource == LeadAvatarSource.suggested &&
        lead.avatarRev == 1 &&
        lead.mandateRev == 1,
    'suggested color',
  );
  final Lead read = await _read(registry, lead.id);
  _expect(
    read.avatarKey == lead.avatarKey &&
        read.avatarSource == LeadAvatarSource.suggested,
    'suggested read back',
  );
  final LeadCommandResult replay = await _suggest(registry);
  _expect(
    replay.status == LeadCommandStatus.duplicate &&
        replay.lead!.avatarKey == lead.avatarKey,
    'replay keeps the drawn color',
  );
  _expect(
    (await registry.listLeads(_windowScope)).length == before + 1,
    'one suggested person',
  );
}

/// Another window reads back the colour the background actually drew. It must
/// be a real palette key and the replayed receipt repeats it without drawing
/// again.
Future<void> verifySuggestedSmokeLead(DesktopNotesConnection window) async {
  final DesktopLeadRegistry registry = _registry(window);
  final List<Lead> roster = await registry.listLeads(_windowScope);
  final Lead lead = _single(roster, _suggestedName, 'suggested roster');
  _expect(
    LeadPaletteCatalog.contains(lead.avatarKey) &&
        lead.avatarSource == LeadAvatarSource.suggested &&
        lead.avatarRev == 1,
    'actual color key from another window',
  );
  final LeadCommandResult replay = await _suggest(registry);
  _expect(
    replay.status == LeadCommandStatus.duplicate &&
        replay.lead!.id == lead.id &&
        replay.lead!.avatarKey == lead.avatarKey,
    'suggested replay from another window',
  );
  _expect(
    (await registry.listLeads(_windowScope)).length == roster.length,
    'suggested replay adds no person',
  );
}

/// A second window reads the original name and the colour actually stored,
/// repeats the first change, then edits the lead through the production
/// entry. An expired version and a writer that still holds the old version
/// both leave the newer content in place.
Future<Lead> verifySmokeLeadsFromOtherWindow(
  DesktopNotesConnection window,
) async {
  final DesktopLeadRegistry registry = _registry(window);
  final List<Lead> roster = await registry.listLeads(_windowScope);
  final Lead lead = _single(roster, _originalName, 'original name');
  _expect(
    lead.status == LeadStatus.active &&
        lead.mandateRev == 1 &&
        lead.avatarRev == 1 &&
        lead.avatarKey == _pickedKey &&
        lead.avatarSource == LeadAvatarSource.picked,
    'actual color key',
  );
  final Lead read = await _read(registry, lead.id);
  _expect(
    read.name == _originalName &&
        read.avatarKey == _pickedKey &&
        read.avatarRev == 1,
    'read from another window',
  );

  final LeadCommandResult replay = await _appoint(registry);
  _expect(
    replay.status == LeadCommandStatus.duplicate &&
        replay.lead!.id == lead.id,
    'replay from another window',
  );
  _expect(
    (await registry.listLeads(_windowScope)).length == roster.length,
    'no second person',
  );

  final LeadCommandResult expired = await _revise(
    registry,
    lead.id,
    actionId: 'smoke-lead-expired',
    expectedMandateRev: 99,
    name: _revisedName,
    mandate: _revisedMandate,
  );
  _expect(expired.status == LeadCommandStatus.stale, 'expired version');

  final LeadCommandResult revised = await _revise(
    registry,
    lead.id,
    actionId: 'smoke-lead-revise',
    expectedMandateRev: 1,
    name: _revisedName,
    mandate: _revisedMandate,
  );
  _expect(
    revised.status == LeadCommandStatus.applied &&
        revised.lead!.name == _revisedName &&
        revised.lead!.mandateRev == 2 &&
        revised.lead!.avatarRev == 1,
    'revise',
  );
  final LeadCommandResult revisedAgain = await _revise(
    registry,
    lead.id,
    actionId: 'smoke-lead-revise',
    expectedMandateRev: 1,
    name: _revisedName,
    mandate: _revisedMandate,
  );
  _expect(
    revisedAgain.status == LeadCommandStatus.duplicate &&
        revisedAgain.lead!.id == lead.id,
    'repeated change',
  );
  _expect(
    (await registry.listLeads(_windowScope)).length == roster.length,
    'repeated change adds no person',
  );

  final LeadCommandResult oldWriter = await _revise(
    registry,
    lead.id,
    actionId: 'smoke-lead-old-writer',
    expectedMandateRev: 1,
    name: '旧写者覆盖',
    mandate: '不应写入',
  );
  _expect(
    oldWriter.status == LeadCommandStatus.stale &&
        oldWriter.lead!.name == _revisedName,
    'old writer rejected',
  );
  final Lead afterOldWriter = await _read(registry, lead.id);
  _expect(
    afterOldWriter.name == _revisedName &&
        afterOldWriter.mandateRev == 2 &&
        afterOldWriter.mandate == _revisedMandate,
    'old writer did not overwrite',
  );

  final LeadCommandResult recolored = await registry.setLeadAvatar(
    _windowScope,
    leadId: lead.id,
    actionId: 'smoke-lead-recolor',
    expectedAvatarRev: 1,
    paletteKey: _recoloredKey,
    source: LeadAvatarSource.picked,
  );
  _expect(
    recolored.status == LeadCommandStatus.applied &&
        recolored.lead!.avatarKey == _recoloredKey &&
        recolored.lead!.avatarRev == 2 &&
        recolored.lead!.mandateRev == 2,
    'recolor',
  );

  final LeadCommandResult paused = await registry.setLeadStatus(
    _windowScope,
    leadId: lead.id,
    actionId: 'smoke-lead-pause',
    expectedMandateRev: 2,
    action: LeadStatusAction.pause,
  );
  _expect(
    paused.status == LeadCommandStatus.applied &&
        paused.lead!.status == LeadStatus.paused &&
        paused.lead!.mandateRev == 3,
    'pause',
  );
  final LeadCommandResult resumed = await registry.setLeadStatus(
    _windowScope,
    leadId: lead.id,
    actionId: 'smoke-lead-resume',
    expectedMandateRev: 3,
    action: LeadStatusAction.resume,
  );
  _expect(
    resumed.status == LeadCommandStatus.applied &&
        resumed.lead!.status == LeadStatus.active &&
        resumed.lead!.mandateRev == 4,
    'resume',
  );

  final Lead settled = await _read(registry, lead.id);
  _expect(
    settled.name == _revisedName &&
        settled.avatarKey == _recoloredKey &&
        settled.avatarRev == 2 &&
        settled.mandateRev == 4 &&
        settled.status == LeadStatus.active,
    'settled lead',
  );
  await verifySuggestedSmokeLead(window);
  return settled;
}

/// After the background exited and started again, a new window sees the same
/// lead. The old receipt is still honoured and an old writer still cannot
/// overwrite the newer content.
Future<void> verifySmokeLeadsAfterReopen(
  DesktopNotesConnection window,
) async {
  final DesktopLeadRegistry registry = _registry(window);
  final List<Lead> roster = await registry.listLeads(_windowScope);
  final Lead lead = _single(roster, _revisedName, 'reopen roster');
  _expect(
    lead.avatarKey == _recoloredKey &&
        lead.avatarRev == 2 &&
        lead.mandateRev == 4 &&
        lead.status == LeadStatus.active,
    'reopen state',
  );
  final LeadCommandResult replay = await _appoint(registry);
  _expect(
    replay.status == LeadCommandStatus.duplicate &&
        replay.lead!.id == lead.id,
    'reopen replay',
  );
  _expect(
    (await registry.listLeads(_windowScope)).length == roster.length,
    'reopen adds no person',
  );
  final LeadCommandResult stale = await _revise(
    registry,
    lead.id,
    actionId: 'smoke-lead-reopen-stale',
    expectedMandateRev: 1,
    name: '重开覆盖',
    mandate: '不应写入',
  );
  _expect(stale.status == LeadCommandStatus.stale, 'reopen stale');
  final Lead after = await _read(registry, lead.id);
  _expect(
    after.name == _revisedName &&
        after.mandateRev == 4 &&
        after.avatarKey == _recoloredKey,
    'reopen not overwritten',
  );
  await verifySuggestedSmokeLead(window);
}
