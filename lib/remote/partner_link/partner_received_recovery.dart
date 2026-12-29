part of 'partner_received_store.dart';

// 票据只用于核对原选择。正式列表沿用原格式，不保存票据或绝对路径。
typedef _Transfer = ({String id, String? ticket});

String _pendingKey(String owner, String pair, String id) =>
    '${_digest([owner, pair, id])}.pending';

String _pendingText(PartnerReceivedFile file) {
  final transfer = file._transfer!;
  final data = [file._json, transfer.id, transfer.ticket!];
  return jsonEncode([
    ...data,
    _digest([file._owner, ...data]),
  ]);
}

Future<PartnerReceivedFile> _readEntry(
  String owner,
  FileSystemEntity entry, {
  required bool pending,
}) async {
  if (entry is! File) throw const FormatException();
  await _regular(entry);
  _require(await entry.length() <= 4096);
  final text = await entry.readAsString();
  final key = p.basename(entry.path);
  if (!pending) {
    final file = PartnerReceivedFile._parse(owner, text);
    _require(file._key == key);
    return file;
  }
  final data = jsonDecode(text) as List<dynamic>;
  _require(data.length == 4);
  final id = partnerLinkSessionId(data[1]);
  final ticket = partnerLinkSessionId(data[2]);
  if (id == null || ticket == null) throw const FormatException();
  final file = PartnerReceivedFile._parse(
    owner,
    data[0] as String,
    transfer: (id: id, ticket: ticket),
  );
  _require(
    _pendingKey(owner, file._pair, id) == key && _pendingText(file) == text,
  );
  return file;
}

Future<PartnerReceivedFile?> _findPending(
  Directory index,
  String owner,
  String pair,
  String id,
) async {
  final entry = File(p.join(index.path, _pendingKey(owner, pair, id)));
  if (await FileSystemEntity.type(entry.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return null;
  }
  return _readEntry(owner, entry, pending: true);
}

Future<File> _writeEntry(Directory index, String key, String text) async {
  final temp = File(p.join(index.path, '${const Uuid().v4()}.part'));
  await temp.create(exclusive: true);
  try {
    await _regular(temp);
    await temp.writeAsString(text, flush: true);
    await _regular(index);
    return await temp.rename(p.join(index.path, key));
  } on Object {
    await _regular(index);
    if (await temp.exists()) await temp.delete();
    rethrow;
  }
}
