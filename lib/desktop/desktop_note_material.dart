import 'desktop_note_file.dart';

/// 已由电脑核实、准备随入稿或入库保存的一份原件。
/// 路径只存在电脑私有存储内；界面、手机和计划预览只拿到不透明身份。
final class DesktopNoteMaterial {
  const DesktopNoteMaterial({
    required this.attachment,
    required this.mime,
    required this.stage,
    required this.saveToLibrary,
    required this.reused,
    required this.inserted,
  });

  final DesktopNoteFile attachment;
  final String mime;
  final String? stage;
  final bool saveToLibrary;
  final bool reused;
  final bool inserted;

  String get id => attachment.id;
  String get name => attachment.name;
  String get hash => attachment.hash;
  int get size => attachment.size;

  Map<String, Object?> get wire => {
    ...attachment.wire,
    'mime': mime,
    if (stage != null) 'stage': stage,
    'saveToLibrary': saveToLibrary,
    'reused': reused,
    'inserted': inserted,
  };

  Map<String, Object?> get publicWire => {
    ...attachment.wire,
    'mime': mime,
    'saveToLibrary': saveToLibrary,
    'reused': reused,
    'inserted': inserted,
  };

  static DesktopNoteMaterial? parse(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    const required = {
      'id',
      'name',
      'size',
      'sha256',
      'mime',
      'saveToLibrary',
      'reused',
      'inserted',
    };
    if (!required.every(raw.containsKey) ||
        raw.keys.any((key) => key != 'stage' && !required.contains(key))) {
      return null;
    }
    final file = DesktopNoteFile.parse({
      'id': raw['id'],
      'name': raw['name'],
      'size': raw['size'],
      'sha256': raw['sha256'],
    });
    final mime = raw['mime'];
    final stage = raw['stage'];
    final save = raw['saveToLibrary'];
    final reused = raw['reused'];
    final inserted = raw['inserted'];
    if (file == null ||
        mime is! String ||
        mime.length > 128 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(mime) ||
        save is! bool ||
        reused is! bool ||
        inserted is! bool ||
        (stage != null &&
            (stage is! String ||
                !RegExp(r'^incoming-[a-f0-9-]{36}\.bin$').hasMatch(stage))) ||
        (!save && !inserted)) {
      return null;
    }
    return DesktopNoteMaterial(
      attachment: file,
      mime: mime,
      stage: stage as String?,
      saveToLibrary: save,
      reused: reused,
      inserted: inserted,
    );
  }

  static bool validList(Object? raw) {
    if (raw is! List || raw.isEmpty || raw.length > DesktopNoteFile.maxCount) {
      return false;
    }
    final ids = <String>{};
    var total = 0;
    for (final value in raw) {
      final item = parse(value);
      if (item == null || !ids.add(item.id)) return false;
      total += item.size;
      if (total > DesktopNoteFile.maxBytes) return false;
    }
    return true;
  }
}
