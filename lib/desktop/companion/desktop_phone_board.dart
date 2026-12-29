part of 'desktop_phone_actions.dart';

/// An owner link may follow a work item past the summary page. Older grants
/// still have exactly the bounded read and proposal access they were given.
extension OwnerWorkBoard on DesktopPhoneActions {
  Future<RpcValues?> _locate(String reference) async {
    int cursor = 0;
    int? revision;
    while (true) {
      await _check();
      final page = await _work.handle(_owner, 'work.read', {
        'cursor': cursor,
        'limit': 100,
      });
      if (revision != null && page['revision'] != revision) {
        throw LocalRpcError.conflict;
      }
      revision = page['revision'] as int;
      for (final row in (page['items'] as List).cast<RpcValues>()) {
        if (row['group'] == 'history') return null;
        if (_plans.reference(row['workId'] as String) == reference) return row;
      }
      final next = page['cursor'];
      if (next == null) return null;
      if (next is! int || next <= cursor) throw LocalRpcError.invalidResult;
      cursor = next;
    }
  }

  Future<RpcValues> ownerWork(
    RpcValues params,
    Future<void> Function() verify,
    Future<RpcValues> Function(RpcValues) describe,
  ) async {
    final credential = _link.preview.credential;
    if (!credential.scopes.containsAll(PartnerLinkScopes.all)) {
      throw LocalRpcError.forbidden;
    }
    await verify();
    await _check();
    final kind = params['action'];
    if (kind == 'board') {
      final offset = params['cursor'] ?? 0;
      if (offset is! int || offset < 0) throw LocalRpcError.invalidParams;
      final page = await _work.handle(_owner, 'work.read', {
        'cursor': offset,
        'limit': PartnerWorkPreview.limit,
      });
      final revision = page['revision'] as int;
      if (offset > 0 && params['revision'] != revision) {
        throw LocalRpcError.conflict;
      }
      final rows = (page['items'] as List).cast<RpcValues>();
      final visible = rows.takeWhile((row) => row['group'] != 'history');
      final result = <RpcValues>[];
      for (final row in visible) {
        final data = await describe(row);
        result.add(projectDesktopWork(credential, data).item.toJson());
      }
      await verify();
      await _check();
      return {
        'items': result,
        'revision': revision,
        if (result.length == rows.length && rows.isNotEmpty)
          'cursor': ?page['cursor'],
      };
    }
    final ref = params['id'];
    if (ref is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(ref)) {
      throw LocalRpcError.invalidParams;
    }
    final row = await _locate(ref);
    if (row == null) return {'found': false};
    if (kind == 'boardRead') {
      final item = projectDesktopWork(credential, await describe(row));
      await verify();
      await _check();
      return {
        'found': true,
        'detail': item.toJson(),
        'paused': row['stopped'] == true,
      };
    }
    if (kind != 'boardPause' && kind != 'boardResume') {
      throw LocalRpcError.invalidParams;
    }
    final op = params['operation'];
    if (op is! String || !RegExp(r'^[a-f0-9-]{36}$').hasMatch(op)) {
      throw LocalRpcError.invalidParams;
    }
    if (row['stage'] != 'open' ||
        row['version'] != params['revision'] ||
        row['rev'] != params['rev'] ||
        row['stopped'] != (kind == 'boardResume')) {
      throw LocalRpcError.conflict;
    }
    await verify();
    await _check();
    final reply = await _work.handle(_owner, 'work.intent', {
      'action': kind == 'boardPause' ? 'pause' : 'resume',
      'operationId': op,
      'workId': row['workId'],
      'expectedVersion': row['version'],
    });
    await verify();
    return {
      'found': true,
      'operation': op,
      'outcome': reply['outcome'],
      'version': reply['version'],
    };
  }
}
