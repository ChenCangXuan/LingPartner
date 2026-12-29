import 'package:drift/drift.dart';

import 'databases.dart';

/// 清单和分组没有 source 列。仅标记注入器真正创建的行，同名的个人清单不作样本。
abstract final class TaskSampleOrigins {
  static Future<void> prepare(TaskDatabase db) async {
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS lp_seed_origins(kind TEXT NOT NULL,id INTEGER NOT NULL,PRIMARY KEY(kind,id))',
    );
    for (final table in [
      db.taskLists.actualTableName,
      db.taskListGroups.actualTableName,
    ]) {
      await db.customStatement(
        "CREATE TRIGGER IF NOT EXISTS lp_seed_remove_$table AFTER DELETE ON $table BEGIN DELETE FROM lp_seed_origins WHERE kind='$table' AND id=OLD.id; END",
      );
    }
  }

  static Future<void> mark(TaskDatabase db, String kind, int id) =>
      db.customStatement(
        'INSERT OR IGNORE INTO lp_seed_origins(kind,id) VALUES(?,?)',
        [kind, id],
      );

  static Future<Set<int>> ids(TaskDatabase db, String kind) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM lp_seed_origins WHERE kind=?',
          variables: [Variable.withString(kind)],
        )
        .get();
    return {for (final r in rows) r.read<int>('id')};
  }
}
