import 'dart:async';

import 'package:flutter/widgets.dart';

import '../business/notes/note_cover_preferences.dart';
import '../data/db/databases.dart';
import '../widgets/common/note_cover.dart';
import '../widgets/common/page_illustration.dart';
import '../widgets/common/story_art.dart';
import '../widgets/common/story_art_scope.dart';
import 'note_cover_identity_watch.dart';
import 'note_cover_session.dart';

typedef NoteRowArtBuilder = Widget Function(
  StoryMotif? motif,
  PageScene? coverScene,
);

/// 为列表行异步核对显式封面；样例插图仍由原 StoryArtScope 决定。
class NoteRowArt extends StatefulWidget {
  const NoteRowArt({
    super.key,
    required this.database,
    required this.row,
    required this.session,
    required this.builder,
  });

  final RecordsDatabase database;
  final RecordV2Row row;
  final NoteCoverSession session;
  final NoteRowArtBuilder builder;

  @override
  State<NoteRowArt> createState() => _NoteRowArtState();
}

class _NoteRowArtState extends State<NoteRowArt> {
  late Listenable _sources;
  NoteCoverIdentityWatch? _identityWatch;
  NoteCoverArt? _cover;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _bind();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(NoteRowArt oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.session, widget.session) &&
        identical(oldWidget.session.preferences, widget.session.preferences) &&
        identical(oldWidget.database, widget.database) &&
        oldWidget.row.id == widget.row.id &&
        oldWidget.row.typeKey == widget.row.typeKey &&
        oldWidget.row.createdAt == widget.row.createdAt &&
        oldWidget.row.deletedAt == widget.row.deletedAt) {
      return;
    }
    if (!identical(oldWidget.session.preferences, widget.session.preferences)) {
      _unbind();
      _bind();
    }
    _cover = null;
    unawaited(_load());
  }

  void _bind() {
    _sources = Listenable.merge(<Listenable>[
      StoryArtScope.shared,
      widget.session.preferences,
    ])..addListener(_onArtChanged);
    _identityWatch = NoteCoverIdentityWatch(
      onChanged: _onIdentityChanged,
    )..start();
  }

  void _unbind() {
    _sources.removeListener(_onArtChanged);
    _identityWatch?.dispose();
    _identityWatch = null;
  }

  void _onArtChanged() => _refreshAfterEnvironmentChange();

  void _onIdentityChanged() => _refreshAfterEnvironmentChange();

  void _refreshAfterEnvironmentChange() {
    if (!mounted) return;
    if (_cover != null) setState(() => _cover = null);
    unawaited(_load());
  }

  Future<void> _load() async {
    final int generation = ++_generation;
    final NoteCoverArt? art = await widget.session.read(
      widget.database,
      widget.row,
    );
    if (!mounted || generation != _generation) return;
    setState(() => _cover = art);
  }

  @override
  void dispose() {
    _generation++;
    _unbind();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final StoryMotif? sample = StoryArtScope.shared.noteArt(
      widget.database,
      widget.row,
    );
    final NoteCoverArt? cover = _cover;
    return widget.builder(sample, cover == null ? null : noteCoverScene(cover));
  }
}
