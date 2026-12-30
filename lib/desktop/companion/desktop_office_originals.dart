part of 'desktop_office_sessions.dart';

extension _OfficeOriginals on DesktopOfficeSessions {
  RpcValues _withOriginals(String id, int i, RpcValues line) {
    if (line['role'] != 'assistant') {
      return line;
    }
    final items = db.select(
      'SELECT name,digest,length(payload)*3/4 - CASE WHEN substr(payload,-2)=\'==\' THEN 2 WHEN substr(payload,-1)=\'=\' THEN 1 ELSE 0 END AS size FROM office_originals WHERE thread=? AND line=? AND message=?',
      [id, i, DesktopOfficeSessions._hash(line)],
    );
    return items.isEmpty
        ? line
        : {
            ...line,
            'attachments': [
              for (final item in items)
                {
                  'name': item['name'],
                  'digest': item['digest'],
                  'size': item['size'],
                },
            ],
          };
  }

  Future<void> _collect(
    String id,
    RpcValues row,
    int index,
    RpcValues line,
    Set<String> paths,
  ) async {
    try {
      final root = await _verify(row);
      final outputs = await capture!(root, paths);
      if (_closed) {
        return;
      }
      for (final file in outputs) {
        final bytes = base64Decode(file['data'] as String);
        if (sha256.convert(bytes).toString() != file['digest']) {
          continue;
        }
        db.execute(
          'INSERT OR IGNORE INTO office_originals VALUES(?,?,?,?,?,?)',
          [
            id,
            index,
            DesktopOfficeSessions._hash(line),
            file['name'],
            file['digest'],
            file['data'],
          ],
        );
      }
    } on Object {
      // Only a verified original can be presented as an attachment.
    }
  }
}
