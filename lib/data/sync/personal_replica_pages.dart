part of 'personal_replica.dart';

// 每行留出分片位置，收齐后一次性写入。编辑中的同一行会拿到更大的 pos，
// 从头开始传最新版本，不会和断线前旧版本的字节混合。
const _stride = 65536;

extension _ReplicaPages on _Store {
  Future<ReplicaData> page(int after) => db.transaction(() async {
    final start = after ~/ _stride;
    final list = await db
        .customSelect(
          'SELECT * FROM lp_sync_rows WHERE pos>? AND source_pair IS NOT ? ORDER BY pos LIMIT ?',
          variables: [
            Variable.withInt(start),
            Variable.withString(pair),
            Variable.withInt(PersonalReplica._pageSize + 1),
          ],
        )
        .get();
    var end = after;
    final changes = <ReplicaData>[];
    var size = 0;
    for (final row in list.take(PersonalReplica._pageSize)) {
      final cursor = row.read<int>('pos');
      final item = await _item(row, <int>{});
      final bytes = utf8.encode(jsonEncode(item));
      if (size + bytes.length > PersonalReplica._rawLimit &&
          changes.isNotEmpty) {
        break;
      }
      if (bytes.length > PersonalReplica._rawLimit) {
        final index = cursor == start + 1 ? after % _stride : 0;
        final offset = index * PersonalReplica._rawLimit;
        final last = offset + PersonalReplica._rawLimit >= bytes.length;
        return {
          'end': last ? cursor * _stride : (cursor - 1) * _stride + index + 1,
          'more': !last || list.length > 1,
          'position': cursor,
          'piece': index,
          if (last) 'digest': sha256.convert(bytes).toString(),
          'body': base64Encode(
            zlib.encode(
              bytes.sublist(
                offset,
                last ? null : offset + PersonalReplica._rawLimit,
              ),
            ),
          ),
        };
      }
      size += bytes.length;
      changes.add(item);
      end = cursor * _stride;
    }
    return {
      'end': end,
      'more': changes.length < list.length,
      'body': changes.isEmpty
          ? ''
          : base64Encode(zlib.encode(utf8.encode(jsonEncode(changes)))),
    };
  });

  Future<ReplicaData> _item(QueryRow row, Set<int> path) async {
    final kind = byName[row.read<String>('kind')]!;
    final pos = row.read<int>('pos');
    final values = jsonDecode(row.read<String>('local_key')) as List;
    final removed = row.read<int>('removed') == 1;
    final data = removed ? null : await _get(kind, values);
    if (!removed && data == null) {
      throw const FormatException('local row missing');
    }
    final refs = <String, String>{};
    final parents = <ReplicaData>[];
    if (data != null) {
      _stripLocal(data);
      for (final link in kind.links.entries) {
        if (data[link.key] == null) continue;
        final r = await _state(
          link.value,
          'local_key',
          jsonEncode([data[link.key]]),
        );
        if (r == null || r.read<int>('removed') == 1) {
          if (!kind.keys.contains(link.key)) data[link.key] = null;
          continue;
        }
        refs[link.key] = r.read<String>('uid');
        // 父项被改名或重排后位置可能晚于子项。先送达父项，跨页也能挂对。
        if (r.read<int>('pos') > pos && path.add(r.read<int>('pos'))) {
          parents.add(await _item(r, path));
        }
      }
    }
    final sample =
        data != null &&
        const {'task_lists', 'task_list_groups'}.contains(kind.name) &&
        await db
                .customSelect(
                  'SELECT 1 FROM lp_seed_origins WHERE kind=? AND id=?',
                  variables: [
                    Variable.withString(kind.name),
                    Variable.withInt(data['id'] as int),
                  ],
                )
                .getSingleOrNull() !=
            null;
    return {
      if (sample) 'sample': true,
      'kind': kind.name,
      'uid': row.read<String>('uid'),
      'version': row.read<int>('version'),
      'writer': row.read<String>('writer'),
      'removed': removed,
      'refs': refs,
      'data': data,
      if (parents.isNotEmpty) 'parents': parents,
    };
  }

  // 本机原件路径和归档地址不属于另一台设备，已缓存的同一份原件继续使用。
  void _stripLocal(ReplicaData data) {
    for (final key in const ['original_file_uri', 'storage_path']) {
      if (data.containsKey(key)) data[key] = '';
    }
    if (data.containsKey('archive_uri')) data['archive_uri'] = null;
    if (data.containsKey('engine_session_id')) data['engine_session_id'] = null;
  }

  Future<void> _preserveLocal(_Kind k, ReplicaData row) async {
    _stripLocal(row);
    if (!row.containsKey('storage_path') &&
        !row.containsKey('original_file_uri') &&
        !row.containsKey('engine_session_id')) {
      return;
    }
    final prior = await _get(k, [row['id']]);
    if (prior == null ||
        prior['sha256'] != row['sha256'] ||
        prior['content_sha256'] != row['content_sha256']) {
      return;
    }
    for (final key in const [
      'original_file_uri',
      'storage_path',
      'archive_uri',
      'archive_status',
      'engine_session_id',
    ]) {
      if (prior.containsKey(key)) row[key] = prior[key];
    }
  }

  Future<ReplicaData?> _piece(ReplicaData page, Uint8List bytes) async {
    final position = page['position'];
    final index = page['piece'];
    final digest = page['digest'];
    final last = digest != null;
    if (position is! int ||
        position <= 0 ||
        index is! int ||
        index < 0 ||
        index >= _stride - 1 ||
        page['end'] !=
            (last
                ? position * _stride
                : (position - 1) * _stride + index + 1) ||
        bytes.isEmpty ||
        bytes.length > PersonalReplica._rawLimit ||
        (!last && bytes.length != PersonalReplica._rawLimit)) {
      throw const FormatException('piece order');
    }
    if (index == 0) {
      await db.customStatement('DELETE FROM lp_sync_partial WHERE pair=?', [
        pair,
      ]);
    }
    await db.customStatement(
      'INSERT OR REPLACE INTO lp_sync_partial VALUES(?,?,?,?)',
      [pair, position, index, bytes],
    );
    if (!last) return null;
    final rows = await db
        .customSelect(
          'SELECT body FROM lp_sync_partial WHERE pair=? AND cursor=? AND piece<=? ORDER BY piece',
          variables: [
            Variable.withString(pair),
            Variable.withInt(position),
            Variable.withInt(index),
          ],
        )
        .get();
    if (rows.length != index + 1) throw const FormatException('missing pieces');
    final joined = BytesBuilder(copy: false);
    for (final r in rows) {
      joined.add(r.read<Uint8List>('body'));
    }
    final all = joined.takeBytes();
    if (sha256.convert(all).toString() != digest) {
      throw const FormatException('piece digest');
    }
    // 保留最后一笔的分片到下一笔开始，回执丢失时仍可再次核验尾片。
    return jsonDecode(utf8.decode(all)) as ReplicaData;
  }
}
