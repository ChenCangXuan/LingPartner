import 'local_rpc_fields.dart';
import 'local_rpc_types.dart';

/// Shared by the local window and the authenticated owner channel. Only the
/// desktop resolves a path, an executable or the actual workspace identity.
bool validateOfficeManagement(RpcValues params) {
  final action = params['action'];
  if (!const {
    'tools',
    'configureTools',
    'leadCandidates',
    'leadAppoint',
    'leadGenerate',
    'localDsh',
  }.contains(action)) {
    return false;
  }
  Never reject() => throw LocalRpcError.invalidParams;
  void fields(Set<String> requiredKeys, [Set<String> optional = const {}]) {
    if (!params.keys.toSet().containsAll(requiredKeys) ||
        params.keys.any(
          (key) =>
              key != 'action' &&
              !requiredKeys.contains(key) &&
              !optional.contains(key),
        )) {
      reject();
    }
  }

  void text(String field, int length, {bool empty = false}) {
    final value = params[field];
    if (value is! String ||
        value.length > length ||
        (!empty && value.trim().isEmpty)) {
      reject();
    }
  }

  void tool(String field) {
    if (!const {'codex', 'agy', 'dsh'}.contains(params[field])) reject();
  }

  if (params.containsKey('root')) text('root', 240);
  if (params.containsKey('identity') &&
      (params['identity'] is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(params['identity'] as String))) {
    reject();
  }
  switch (action) {
    case 'localDsh':
      if (params['request'] == 'enable') {
        fields({'request', 'option'});
        if (params['option'] is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(params['option'] as String)) {
          reject();
        }
      } else {
        fields({'request'});
        if (!const {'disable', 'retry'}.contains(params['request'])) reject();
      }
    case 'tools':
      if (params['request'] == 'check') {
        fields({'request', 'root', 'provider', 'writable'}, {'path'});
        if (params['writable'] is! bool) reject();
        tool('provider');
        if (params.containsKey('path')) text('path', 4096);
      } else {
        fields({}, {'root'});
      }
    case 'configureTools':
      fields(
        {'revision', 'provider'},
        {'root', 'enabled', 'makeDefault', 'option'},
      );
      if (!validRpcCount(params['revision'])) reject();
      tool('provider');
      final change = const [
        'enabled',
        'makeDefault',
        'option',
      ].where(params.containsKey).singleOrNull;
      if (change == null) reject();
      if (change == 'option') {
        if (!params.containsKey('root') ||
            !const {
              'reset',
              'allow',
              'readOnly',
              'deny',
            }.contains(params[change])) {
          reject();
        }
      } else if (params[change] is! bool) {
        reject();
      }
    case 'leadCandidates':
      fields({'root', 'identity'});
    case 'leadGenerate':
      fields({'root', 'identity', 'description'});
      text('description', 1600);
    case 'leadAppoint':
      if (params.containsKey('id')) {
        fields({'root', 'identity', 'actionId', 'id', 'rev'});
        if (!validRpcCount(params['rev'])) reject();
        text('id', 240);
      } else {
        fields(
          {'root', 'identity', 'actionId', 'name', 'mandate', 'avatarKey'},
          {'exclusions', 'picked', 'tool'},
        );
        text('name', 80);
        text('mandate', 1200);
        text('avatarKey', 80);
        if (params.containsKey('exclusions')) {
          text('exclusions', 1200, empty: true);
        }
        if (params.containsKey('picked') && params['picked'] is! bool) reject();
        if (params['tool'] != null) tool('tool');
      }
      text('actionId', 100);
  }
  return true;
}
