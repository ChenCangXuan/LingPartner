part of 'desktop_office_service.dart';

extension _OfficeToolCatalog on DesktopOfficeService {
  Future<RpcValues> _tools(RpcValues m, Future<void> Function() recheck) async {
    final policy = sessions.policy;
    final id = m['root'];
    // Existing local conversations may have a user-selected directory outside
    // the registered list. A check grants no access to files or executables.
    if (m['action'] == 'tools' && m['request'] == 'check') {
      if (id is! String || id.isEmpty || m['writable'] is! bool) {
        throw LocalRpcError.invalidParams;
      }
      if (paused()) throw const WorkToolFailure('电脑已暂停接收新工作。');
      final key = DesktopProvider.parse(m['provider']);
      policy.require(key.name, id, writable: m['writable'] == true);
      if (key == DesktopProvider.dsh) {
        policy.requireDshSource(id);
        final path = m['path'];
        if (path is! String || path.isEmpty) throw LocalRpcError.invalidParams;
        for (final root in registry.load().values) {
          if (p.equals(root.path, path)) {
            policy.require(key.name, root.rootId, writable: true);
          } else if (dsh != null &&
              policy.range(key, root.rootId) != ToolRange.reset) {
            final mapped = await dsh!(root);
            if (mapped != null &&
                desktopToolScope([
                      mapped.sessions.serviceId,
                      mapped.workspaceId,
                      mapped.path,
                    ]) ==
                    id) {
              policy.require(key.name, root.rootId, writable: true);
            }
          }
        }
      }
      await recheck();
      policy.require(key.name, id, writable: m['writable'] == true);
      if (key == DesktopProvider.dsh) policy.requireDshSource(id);
      return {'allowed': true};
    }
    if (id != null && id is! String) throw LocalRpcError.invalidParams;
    final root = id == null ? null : await _root(id as String);
    final configure = m['action'] == 'configureTools';
    if (configure && m['makeDefault'] != true) {
      await recheck();
      if (_closed) throw LocalRpcError.unavailable;
      policy.configure(m, available: false);
      if (m['provider'] == 'dsh') {
        if (id is String) await _managed.release(id);
        await _managed.reconcile(disabled: m['enabled'] == false);
      }
    }
    final statuses = <DesktopProvider, RpcValues>{};
    for (final key in DesktopProvider.values) {
      final data = statuses[key] = <String, Object?>{
        'provider': key.name,
        'label': key.label,
      };
      try {
        if (key == DesktopProvider.dsh) {
          final local = await _managed.status();
          data.addAll(local);
          data['localActive'] = _managed.linkedRoots.fold<int>(
            0,
            (total, id) => total + sessions.active(DesktopProvider.dsh, id),
          );
          final remote = root == null ? null : await _remote(root);
          if (remote != null) {
            final ws = await remote.verify(root!);
            data.addAll({
              'option': remote.option,
              'host': remote.host,
              'workspace': ws.path,
              'approval': '在 DSH 中确认',
            });
          } else {
            if (local['localState'] != 'ready') {
              throw WorkToolFailure(local['localReason'] as String);
            }
            data.addAll({
              'local': true,
              'host': '本机 DSH',
              if (root != null) ...{
                'option': _managed.choice(root),
                'workspace': root.path,
              },
              'approval': '在 DSH 中确认',
            });
          }
        } else {
          data['option'] = await _source(root, key);
        }
        data['available'] = true;
      } on WorkToolFailure catch (error) {
        data.addAll({'available': false, 'reason': error.message});
      } on Object {
        data.addAll({'available': false, 'reason': '暂时无法核实工具，请在电脑上检查连接和安装。'});
      }
    }
    if (root != null) await _root(root.rootId);
    await recheck();
    if (_closed) throw LocalRpcError.unavailable;
    if (configure && m['makeDefault'] == true) {
      final key = DesktopProvider.parse(m['provider']);
      final status = statuses[key]!;
      policy.configure(
        m,
        available:
            status['available'] == true ||
            (key == DesktopProvider.dsh &&
                root == null &&
                status['localState'] == 'starting'),
      );
    }
    for (final entry in statuses.entries) {
      final key = entry.key;
      final scope = policy.range(key, root?.rootId);
      final allowed =
          scope != ToolRange.deny &&
          (scope != ToolRange.readOnly || key == DesktopProvider.codex);
      final enabled = policy.enabled(key);
      entry.value.addAll({
        'enabled': enabled,
        'allowed': allowed,
        'scope': scope.name,
        'writable': allowed && scope != ToolRange.readOnly,
        'requiresWrite': key != DesktopProvider.codex,
        'canResume': key != DesktopProvider.agy,
        if (key == DesktopProvider.agy) 'resumeOnHandshake': true,
        'active': sessions.active(key, root?.rootId),
        if (!enabled)
          'reason': '已停用，原有记录仍可查看。'
        else if (!allowed)
          'reason': '当前工作区不允许使用此工具或其所需权限。',
      });
    }
    return {
      'revision': policy.revision,
      'defaultProvider': ?policy.defaultProvider,
      'tools': statuses.values.toList(),
    };
  }
}
