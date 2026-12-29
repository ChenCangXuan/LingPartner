import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';

/// Sets the project's single phone viewport for a widget test.
void usePrimaryPhoneTestView(WidgetTester tester) {
  tester.view.devicePixelRatio = 3.5;
  tester.view.physicalSize = const Size(1264, 2780);
  tester.platformDispatcher.textScaleFactorTestValue = 1.0;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}
