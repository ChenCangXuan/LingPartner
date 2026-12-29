import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../../../app/note_cover_identity_watch.dart';
import '../../../../../app/schedule_art_session.dart';
import '../../../../../business/tasks/schedule_art_preferences.dart';
import '../../../../../data/db/databases.dart';
import '../../../../../widgets/common/page_illustration.dart';
import '../../../../../widgets/common/schedule_art.dart';
import '../../../../../widgets/common/story_art.dart';
import '../../../../../widgets/common/story_art_scope.dart';

/// 单项有效日程在标题后的余量里显示已选题画；样例插图保持原有优先级。
class ScheduleWeekArt extends StatefulWidget {
  const ScheduleWeekArt({
    super.key,
    required this.database,
    required this.task,
    this.session,
  });

  final TaskDatabase database;
  final TaskRow task;
  final ScheduleArtSession? session;

  @override
  State<ScheduleWeekArt> createState() => _ScheduleWeekArtState();
}

class _ScheduleWeekArtState extends State<ScheduleWeekArt> {
  late Listenable _sources;
  NoteCoverIdentityWatch? _identityWatch;
  ScheduleArt? _art;
  int _generation = 0;

  ScheduleArtSession get _session =>
      widget.session ?? ScheduleArtSession.shared;

  @override
  void initState() {
    super.initState();
    _bind();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(ScheduleWeekArt oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldPrefs =
        (oldWidget.session ?? ScheduleArtSession.shared).preferences;
    final newPrefs = _session.preferences;
    if (identical(oldWidget.session, widget.session) &&
        identical(oldPrefs, newPrefs) &&
        identical(oldWidget.database, widget.database) &&
        oldWidget.task.id == widget.task.id &&
        oldWidget.task.createdAt.toUtc() == widget.task.createdAt.toUtc() &&
        oldWidget.task.deletedAt == widget.task.deletedAt) {
      return;
    }
    if (!identical(oldPrefs, newPrefs)) {
      _unbind();
      _bind();
    }
    _art = null;
    unawaited(_load());
  }

  void _bind() {
    _sources = Listenable.merge(<Listenable>[
      StoryArtScope.shared,
      _session.preferences,
    ])..addListener(_onArtChanged);
    _identityWatch = NoteCoverIdentityWatch(onChanged: _onIdentityChanged)
      ..start();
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
    setState(() => _art = null);
    unawaited(_load());
  }

  Future<void> _load() async {
    final int generation = ++_generation;
    final ScheduleArt? art = await _session.read(widget.database, widget.task);
    if (!mounted || generation != _generation) return;
    setState(() => _art = art);
  }

  @override
  void dispose() {
    _generation++;
    _unbind();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final StoryMotif? sample = StoryArtScope.shared.weekArt(
      context,
      widget.task,
    );
    if (sample != null) {
      return SizedBox.fromSize(
        size: StoryArt.weekSize,
        child: StoryArt(sample),
      );
    }
    final ScheduleArt? art = _art;
    if (art == null) return const SizedBox.shrink();
    return SizedBox.fromSize(
      key: ValueKey<String>('week-schedule-art-${widget.task.id}'),
      size: scheduleArtWeekSize,
      child: FittedBox(
        fit: BoxFit.contain,
        child: PageIllustration(
          scheduleArtScene(art),
          width: scheduleArtWeekSize.width,
        ),
      ),
    );
  }
}
