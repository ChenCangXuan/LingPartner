import 'package:sqlite3/sqlite3.dart';

import '../executors/work_tool_port.dart';
import '../local_rpc_types.dart';

enum DesktopProvider {
  codex('Codex'),
  dsh('DSH'),
  agy('Antigravity');

  const DesktopProvider(this.label);
  final String label;
  static DesktopProvider parse(Object? value) =>
      values.where((e) => e.name == value).singleOrNull ??
      (throw const WorkToolFailure('无法确认执行工具。'));
}

enum ToolRange { reset, allow, deny, readOnly }

final class DesktopToolPolicy {
  DesktopToolPolicy(this.db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS office_tool_settings(
        provider TEXT NOT NULL, root TEXT NOT NULL, value TEXT NOT NULL,
        PRIMARY KEY(provider,root));
      CREATE TABLE IF NOT EXISTS office_dsh_sources(
        source TEXT NOT NULL, root TEXT NOT NULL,
        PRIMARY KEY(source,root)) WITHOUT ROWID;
      INSERT OR IGNORE INTO office_tool_settings VALUES('revision','','0');
    ''');
  }
  final Database db;
  String? _get(String key, [String root = '']) =>
      db.select(
            'SELECT value FROM office_tool_settings WHERE provider=? AND root=?',
            [key, root],
          ).singleOrNull?['value']
          as String?;
  int get revision => int.parse(_get('revision')!);
  String? get defaultProvider => _get('default');
  bool enabled(DesktopProvider key) => (_get(key.name) ?? 'on') == 'on';
  ToolRange range(DesktopProvider key, String? root) => root == null
      ? ToolRange.reset
      : ToolRange.values.byName(_get(key.name, root) ?? 'reset');

  void require(String provider, String root, {required bool writable}) {
    final key = DesktopProvider.parse(provider);
    if (!enabled(key)) throw WorkToolFailure('${key.label} 已停用，请先在执行工具中启用。');
    final scope = range(key, root);
    if (scope == ToolRange.deny) throw const WorkToolFailure('此工作区已禁止使用该工具。');
    if (scope == ToolRange.readOnly &&
        (writable || key != DesktopProvider.codex)) {
      throw const WorkToolFailure('此工作区只允许使用受限的只读会话。');
    }
  }

  static void _checkDshSourceId(String sourceId) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sourceId)) {
      throw const WorkToolFailure('无法核对原 DSH 来源。');
    }
  }

  /// 仅在核实映射后记录旧入口的 desktopToolScope 摘要。保留历史对应关系，
  /// 避免更换主机或重新映射后，旧来源绕过原工作区的限制。
  void recordDshSource(String rootId, String sourceId) {
    _checkDshSourceId(sourceId);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(rootId)) {
      throw const WorkToolFailure('无法核对原工作区。');
    }
    db.execute(
      'INSERT OR IGNORE INTO office_dsh_sources(source,root) VALUES(?,?)',
      [sourceId, rootId],
    );
  }

  /// 仅检查拒绝条件。没有记录也必须另外核实当前主机、工作区和操作授权。
  void requireDshSource(String sourceId) {
    _checkDshSourceId(sourceId);
    require('dsh', sourceId, writable: true);
    for (final row in db.select(
      'SELECT root FROM office_dsh_sources WHERE source=?',
      [sourceId],
    )) {
      require('dsh', row['root'] as String, writable: true);
    }
  }

  void configure(RpcValues input, {required bool available}) {
    final key = DesktopProvider.parse(input['provider']);
    final root = input['root'];
    final enable = input['enabled'],
        makeDefault = input['makeDefault'],
        option = input['option'];
    if (input['revision'] is! int ||
        ['enabled', 'makeDefault', 'option'].where(input.containsKey).length !=
            1 ||
        (option != null &&
            (root is! String ||
                root.isEmpty ||
                !ToolRange.values.any((e) => e.name == option))) ||
        (option == null && enable is! bool && makeDefault is! bool)) {
      throw LocalRpcError.invalidParams;
    }
    void put(String name, String? value, [String scope = '']) {
      if (value == null) {
        db.execute(
          'DELETE FROM office_tool_settings WHERE provider=? AND root=?',
          [name, scope],
        );
      } else {
        db.execute(
          'INSERT OR REPLACE INTO office_tool_settings VALUES(?,?,?)',
          [name, scope, value],
        );
      }
    }

    db.execute('BEGIN IMMEDIATE');
    try {
      final version = revision;
      if (input['revision'] != version) {
        throw const WorkToolFailure('工具设置已变化，请刷新后再试。');
      }
      if (enable is bool) {
        put(key.name, enable ? 'on' : 'off');
        if (!enable && defaultProvider == key.name) put('default', null);
      } else if (makeDefault is bool) {
        if (makeDefault && (!enabled(key) || !available)) {
          throw const WorkToolFailure('请先核对并启用这个工具。');
        }
        if (makeDefault || defaultProvider == key.name) {
          put('default', makeDefault ? key.name : null);
        }
      } else {
        put(
          key.name,
          option == 'reset' ? null : option as String,
          root as String,
        );
      }
      put('revision', (version + 1).toString());
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}
