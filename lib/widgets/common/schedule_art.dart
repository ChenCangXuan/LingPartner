import 'package:flutter/widgets.dart';

import '../../business/tasks/schedule_art_preferences.dart';
import 'page_illustration.dart';

/// 四幅日程题画与随包原件的稳定对应。
PageScene scheduleArtScene(ScheduleArt art) => switch (art) {
  ScheduleArt.riversideTram => PageScene.riversideTram,
  ScheduleArt.returningBoat => PageScene.returningBoat,
  ScheduleArt.willowPavilion => PageScene.willowPavilion,
  ScheduleArt.riverKite => PageScene.riverKite,
};

String scheduleArtLabel(ScheduleArt art) => switch (art) {
  ScheduleArt.riversideTram => '江畔电车',
  ScheduleArt.returningBoat => '桥下归舟',
  ScheduleArt.willowPavilion => '江亭',
  ScheduleArt.riverKite => '纸鸢',
};

/// 周宫格单项日程题画的最大占位。
const Size scheduleArtWeekSize = Size(114, 52);
