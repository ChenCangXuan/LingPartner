String notesKindLabel(String kind) => switch (kind) {
  'memo' => '备忘',
  'diary' => '日记',
  'review' => '复盘',
  'knowledge' => '知识',
  _ => kind,
};
