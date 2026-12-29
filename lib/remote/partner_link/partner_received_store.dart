import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../data/db/db_names.dart' show PartnerPaths;
import 'partner_link_account.dart';
import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_local_link.dart';
import 'partner_link_service.dart';
import 'partner_link_transport.dart';
import 'partner_result_origin.dart';
import 'partner_results.dart';
import 'partner_work_action.dart';
import 'partner_work_preview.dart';

part 'partner_received_recovery.dart';

String _digest(Object data) =>
    sha256.convert(utf8.encode(jsonEncode(data))).toString();

final _hash = RegExp(r'^[0-9a-f]{64}$');
final _folder = RegExp(r'^result-[A-Za-z0-9_-]{1,64}$');
final _unsafe = RegExp(
  r'[\\/:*?"<>|\x7f-\x9f\u202a-\u202e\u2066-\u2069]|%[0-9a-fA-F]{2}',
);

void _require(bool valid) {
  if (!valid) throw const FormatException('成品记录不可用');
}

Future<void> _regular(FileSystemEntity entry) async {
  final type = await FileSystemEntity.type(entry.path, followLinks: false);
  _require(
    p.isAbsolute(entry.path) &&
        !p.split(entry.path).contains('..') &&
        type ==
            (entry is File
                ? FileSystemEntityType.file
                : FileSystemEntityType.directory) &&
        p.equals(await entry.resolveSymbolicLinks(), entry.path),
  );
}

/// 只登记用户选择且已经回读核验的本机副本。电脑的最终回执单独核实。
final class PartnerReceivedFile {
  PartnerReceivedFile._(
    this._owner,
    this._pair,
    this._folderName,
    this.name,
    this.title,
    this.bytes,
    this._sha,
    this.receivedAt, {
    this._origin,
    this._transfer,
  });

  final _Transfer? _transfer;
  bool get awaitingReceipt => _transfer?.ticket != null;
  bool correspondsTo(PartnerResultItem item) =>
      _transfer?.id == item.id &&
      _sha == item.sha256 &&
      name == item.name &&
      _origin == item.origin;

  final String _owner, _pair, _folderName, _sha;
  final PartnerResultOrigin? _origin;
  final String name, title;
  final int bytes;
  final DateTime receivedAt;

  /// 仅当前配对内的交办引用和当时版本；旧记录或无来源副本为空。
  PartnerResultOrigin? get origin => _origin;

  /// 已回读核验的原件 SHA-256。
  String get digest => _sha;

  bool belongsTo(String pair) => _pair == pair;

  String get _json => jsonEncode({
    'pair': _pair,
    'folder': _folderName,
    'name': name,
    'title': title,
    'bytes': bytes,
    'sha256': _sha,
    if (_origin != null) 'origin': _origin.toJson(),
    'at': receivedAt.millisecondsSinceEpoch,
  });

  // 绑定所属范围和整条记录，移动或改写索引不能换到另一账号或版本。
  String get _key => '${_digest([_owner, _json])}.json';

  static PartnerReceivedFile _parse(
    String owner,
    String text, {
    _Transfer? transfer,
  }) {
    final row = jsonDecode(text) as Map<String, dynamic>;
    final name = row['name'] as String;
    final title = row['title'] as String;
    final size = row['bytes'] as int;
    final pair = row['pair'] as String;
    final folder = row['folder'] as String;
    final sha = row['sha256'] as String;
    PartnerResultOrigin? origin;
    if (row.containsKey('origin')) {
      try {
        origin = PartnerResultOrigin.parse(row['origin']);
      } on PartnerLinkRefusal {
        throw const FormatException('成品记录不可用');
      }
    }
    _require(
      _hash.hasMatch(pair) &&
          _folder.hasMatch(folder) &&
          _hash.hasMatch(sha) &&
          partnerLinkLabel(name, max: 255) == name &&
          name.trim() == name &&
          !name.endsWith('.') &&
          !_unsafe.hasMatch(name) &&
          utf8.encode(name).length <= 255 &&
          p.basename(name) == name &&
          workDisplayLabel(title, max: 120) == title &&
          size > 0 &&
          size <= 8 * 1024 * 1024,
    );
    final result = PartnerReceivedFile._(
      owner,
      pair,
      folder,
      name,
      title,
      size,
      sha,
      DateTime.fromMillisecondsSinceEpoch(row['at'] as int),
      origin: origin,
      transfer: transfer,
    );
    _require(result._json == text);
    return result;
  }
}

typedef PartnerReceivedList = ({List<PartnerReceivedFile> files, bool damaged});

/// 只重试本机写入。回执前失败时，save 仍只能保存待确认记录。
final class PartnerReceivedPending extends PartnerLinkRefusal {
  const PartnerReceivedPending._(this.file)
    : super(PartnerLinkCode.unavailable, '未能保存接收记录。');
  final PartnerReceivedFile file;
}

class PartnerReceivedStore {
  const PartnerReceivedStore({
    required this.service,
    required this.readUser,
    this.privateRoot,
  });

  final PartnerLinkService service;
  final RemoteUserReader readUser;
  final Directory? privateRoot;

  // 已接收内容跟随本安装与登录身份，撤销配对后无需凭据或旧电脑在线。
  Future<({String owner, PartnerLinkAccountContext account})> _scope() async {
    final local = await NearbyDeviceLink(service).selected();
    final user = local == null ? await readUser() : null;
    final account =
        local ??
        await remotePartnerLinkAccountProvider(() async => user)() ??
        await NearbyDeviceLink(service).receiptOwner();
    if (account == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '请登录接收时的账号。',
      );
    }
    final identity = await service.tryIdentity();
    if (identity == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '没有本机安装身份。',
      );
    }
    final scope = PartnerLinkStorageScope(
      account: account.account,
      origin: account.origin,
      deviceId: identity.deviceId,
      channel: service.appChannel,
    );
    return (
      owner: _digest([scope.digest, user?.provider, identity.fingerprint]),
      account: account,
    );
  }

  Future<Directory> _root() async {
    final root = privateRoot ?? await getApplicationSupportDirectory();
    await _regular(root);
    return Directory(p.join(root.path, PartnerPaths.inboxDir));
  }

  Future<Directory?> _index(
    String owner, {
    bool create = false,
    bool pending = false,
  }) async {
    final root = await _root();
    final index = Directory(
      p.join(root.path, pending ? '.receiving-$owner' : '.received-$owner'),
    );
    for (final dir in [root, index]) {
      if (await FileSystemEntity.type(dir.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        if (!create) return null;
        await dir.create();
      }
      await _regular(dir);
    }
    return index;
  }

  Future<PartnerReceivedList> list() async {
    final owner = (await _scope()).owner;
    final files = <String, PartnerReceivedFile>{};
    var damaged = false;
    // 写入正式记录与清理票据之间也可能退出。相同原件以正式记录为准。
    for (final pending in [true, false]) {
      try {
        final index = await _index(owner, pending: pending);
        if (index == null) continue;
        await for (final entry in index.list(followLinks: false)) {
          if (!entry.path.endsWith(pending ? '.pending' : '.json')) continue;
          try {
            final file = await _readEntry(owner, entry, pending: pending);
            if (pending) await open(file);
            files[file._key] = file;
          } on Object {
            damaged = true;
          }
        }
      } on FileSystemException {
        damaged = true;
      } on FormatException {
        damaged = true;
      }
    }
    _require((await _scope()).owner == owner);
    final sorted = files.values.toList()
      ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
    return (files: sorted, damaged: damaged);
  }

  Future<({String owner, String pair})> _currentPair() async {
    final scope = await _scope();
    final current = await service.current(
      account: scope.account.account,
      origin: scope.account.origin,
      accountProvider: () async =>
          await NearbyDeviceLink(service).selected() ??
          await remotePartnerLinkAccountProvider(readUser)(),
    );
    if (current == null) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请重新配对电脑。');
    }
    final pair = PartnerWorkActions(PartnerWorkPreview(service, current)).pair;
    return (owner: scope.owner, pair: pair);
  }

  Future<PartnerReceivedFile> receive(
    PartnerResultInbox inbox,
    PartnerLinkTransportConnector connector,
    PartnerResultItem item,
  ) async {
    final scope = await _currentPair();
    if (!inbox.accepts(item, scope.pair)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '配对已变化。');
    }
    final index = (await _index(scope.owner, pending: true, create: true))!;
    final previous = await _findPending(
      index,
      scope.owner,
      scope.pair,
      item.id,
    );
    if (previous != null) {
      return _retry(inbox, connector, previous, selection: item);
    }
    _require((await _scope()).owner == scope.owner);
    late PartnerReceivedFile staged;
    await inbox.receive(
      connector,
      item,
      beforeAck: (saved, ticket) async {
        final folder = p.basename(saved.parent.path);
        _require(
          _folder.hasMatch(folder) &&
              p.equals(
                saved.path,
                p.join((await _root()).path, scope.pair, folder, item.name),
              ),
        );
        staged = PartnerReceivedFile._(
          scope.owner,
          scope.pair,
          folder,
          item.name,
          item.title,
          item.bytes,
          item.sha256,
          DateTime.now(),
          origin: item.origin,
          transfer: (id: item.id, ticket: ticket),
        );
        await _stage(staged);
      },
    );
    return _finish(staged);
  }

  /// 用户明确重试时才联系电脑。授权失效或对端已撤下时仍保留本机原件。
  Future<PartnerReceivedFile> retryReceipt(
    PartnerResultInbox inbox,
    PartnerLinkTransportConnector connector,
    PartnerReceivedFile file,
  ) async {
    final scope = await _currentPair();
    final receipt = file._transfer;
    if (receipt == null ||
        receipt.ticket == null ||
        scope.owner != file._owner ||
        scope.pair != file._pair) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '请核对原配对和账号。',
      );
    }
    final index = await _index(scope.owner, pending: true);
    if (index == null) throw const FormatException();
    final saved = await _findPending(
      index,
      scope.owner,
      scope.pair,
      receipt.id,
    );
    _require(saved?._key == file._key && saved?._transfer == receipt);
    return _retry(inbox, connector, file);
  }

  Future<PartnerReceivedFile> _retry(
    PartnerResultInbox inbox,
    PartnerLinkTransportConnector connector,
    PartnerReceivedFile file, {
    PartnerResultItem? selection,
  }) async {
    final local = await open(file);
    final receipt = file._transfer!;
    await inbox.retryReceipt(
      connector,
      selection: selection,
      pair: file._pair,
      title: file.title,
      row: {
        'id': receipt.id,
        'name': file.name,
        'bytes': file.bytes,
        'sha256': file._sha,
        if (file._origin != null) 'origin': file._origin.toJson(),
      },
      file: local.file,
      ticket: receipt.ticket!,
    );
    return _finish(file);
  }

  Future<PartnerReceivedFile> _finish(PartnerReceivedFile staged) {
    final file = PartnerReceivedFile._parse(
      staged._owner,
      staged._json,
      transfer: (id: staged._transfer!.id, ticket: null),
    );
    return save(file);
  }

  Future<PartnerReceivedFile> save(PartnerReceivedFile file) async {
    if (file.awaitingReceipt) return _stage(file);
    try {
      await open(file);
      final index = (await _index(file._owner, create: true))!;
      final entry = await _writeEntry(index, file._key, file._json);
      // 只有正式记录可以独立读回时，才能清除中断恢复所需的票据。
      await _readEntry(file._owner, entry, pending: false);
    } on Object {
      throw PartnerReceivedPending._(file);
    }
    await _removePending(file);
    return file;
  }

  Future<PartnerReceivedFile> _stage(PartnerReceivedFile file) async {
    try {
      await open(file);
      final index = (await _index(file._owner, pending: true, create: true))!;
      final id = file._transfer!.id;
      final key = _pendingKey(file._owner, file._pair, id);
      await _writeEntry(index, key, _pendingText(file));
      final saved = await _findPending(index, file._owner, file._pair, id);
      _require(saved?._key == file._key && saved?._transfer == file._transfer);
      _require((await _scope()).owner == file._owner);
      return file;
    } on Object {
      throw PartnerReceivedPending._(file);
    }
  }

  Future<void> _removePending(PartnerReceivedFile file) async {
    final id = file._transfer?.id;
    if (id == null) return;
    try {
      final index = await _index(file._owner, pending: true);
      if (index == null) return;
      final saved = await _findPending(index, file._owner, file._pair, id);
      if (saved?._key != file._key) return;
      await File(p.join(index.path, _pendingKey(file._owner, file._pair, id)))
          .delete();
    } on Object {
      // 正式记录已保存。清理中断时 list 会按同一份本机记录去重。
    }
  }

  /// 每次预览或交给系统前重新核对原目录、大小与内容。绝不按同名文件搜索替换。
  Future<({File file, Uint8List data})> open(PartnerReceivedFile file) async {
    _require((await _scope()).owner == file._owner);
    final root = await _root();
    await _regular(root);
    final pair = Directory(p.join(root.path, file._pair));
    await _regular(pair);
    final folder = Directory(p.join(pair.path, file._folderName));
    await _regular(folder);
    final saved = File(p.join(folder.path, file.name));
    await _regular(saved);
    _require(await saved.length() == file.bytes);
    final handle = await saved.open();
    final Uint8List bytes;
    try {
      bytes = await handle.read(file.bytes);
    } finally {
      await handle.close();
    }
    _require(
      bytes.length == file.bytes &&
          sha256.convert(bytes).toString() == file._sha &&
          await saved.length() == file.bytes,
    );
    await _regular(saved);
    _require((await _scope()).owner == file._owner);
    return (file: saved, data: bytes);
  }
}
