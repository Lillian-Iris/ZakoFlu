import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:window_manager/window_manager.dart';

import 'package:kikoeru_flutter/src/utils/desktop_window_options.dart';

void main() {
  group('createDesktopWindowOptions', () {
    test('uses a transparent background for the Linux desktop window', () {
      final options = createDesktopWindowOptions();

      expect(options.backgroundColor, Colors.transparent);
      expect(options.titleBarStyle, TitleBarStyle.normal);
    });
  });
}
