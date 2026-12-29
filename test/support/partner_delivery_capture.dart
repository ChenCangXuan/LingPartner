import 'dart:io';
import 'dart:ui' as ui;

import 'package:dshpartner/core/theme/partner_theme_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Only for tests that own all displayed inputs, using local synthetic fixtures.
abstract final class PartnerDeliveryCapture {
  static final _root = GlobalKey();
  static final _directory = Platform.environment['LING_DELIVERY_CAPTURE'];
  static bool get enabled => _directory?.isNotEmpty == true;
  static bool _loaded = false;

  static Future<void> mount(
    WidgetTester tester,
    Widget page, {
    bool ownsApp = false,
  }) async {
    if (enabled && !_loaded) {
      await tester.runAsync(() async {
        for (final (name, file) in [
          ('Noto Sans SC', 'assets/fonts/NotoSansSC-Variable.subset.ttf'),
          ('MaterialIcons', 'fonts/MaterialIcons-Regular.otf'),
          ('Source Serif 4', 'assets/fonts/SourceSerif4-Bold.ttf'),
          ('Source Han Serif CN', 'assets/fonts/SourceHanSerifCN-SemiBold.otf'),
          ('Google Sans', 'assets/fonts/GoogleSans-Regular.subset.ttf'),
          ('Google Sans', 'assets/fonts/GoogleSans-SemiBold.subset.ttf'),
          (
            'packages/solar_icons/SolarIcons',
            'packages/solar_icons/fonts/SolarIcons.ttf',
          ),
        ]) {
          await (FontLoader(name)..addFont(rootBundle.load(file))).load();
        }
      });
      _loaded = true;
    }
    final app = ownsApp
        ? page
        : MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: enabled ? PartnerThemeData.light() : null,
            home: Material(child: page),
          );
    await tester.pumpWidget(
      enabled ? RepaintBoundary(key: _root, child: app) : app,
    );
  }

  static Future<void> take(
    WidgetTester tester,
    String name, {
    double pixelRatio = 2,
  }) async {
    if (!enabled) return;
    await tester.pump();
    await tester.runAsync(() async {
      final boundary =
          _root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: pixelRatio);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        Directory(_directory!).createSync(recursive: true);
        File('$_directory/$name.png')
            .writeAsBytesSync(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }
}
