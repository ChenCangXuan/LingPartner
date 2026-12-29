/// 文件类型 → 图标的**全应用唯一映射**。
///
/// ## 为什么要有这一份
///
/// 同一个文件类型此前在三个页面上有三枚图标：资料库列表页用
/// `Icons.code`、资料详情页用 `AppIcons.code`、任务面板的资料库选择器用
/// `AppIcons.globe`，其中两枚还来自不同图标库（Material 实心与 Lucide
/// 线性混用）。用户认「这是网页」靠的是地球这个形状，尖括号是开发者视角的
/// 「代码」；类型标签已经写着「网页视图」，图标要和它说的是同一件事。
///
/// 收敛口径见契约 §8.12f.1：全应用共用这一份映射，只用线性图标。
///
/// ## 归属
///
/// 纯展示映射，不进库、不进 bundle、不参与导出。放在 `lib/business/` 下是因为
/// 消费方横跨三个域（记录域的资料库页、清单域的任务面板选择器），放任何
/// 一方的 `presentation/` 都会让另外两方反向依赖。
library;

import 'package:flutter/widgets.dart';

import '../core/theme/app_icons.dart';

/// 文件类型图标（闭集之外的类型一律回落成通用文件图标）。
IconData fileLibraryTypeIcon(String fileType) => switch (fileType) {
  'pdf' => AppIcons.fileDoc,
  'image' => AppIcons.image,
  'html' => AppIcons.globe,
  'text' => AppIcons.fileText,
  'audio' => AppIcons.audio,
  'video' => AppIcons.video,
  _ => AppIcons.fileGeneric,
};
