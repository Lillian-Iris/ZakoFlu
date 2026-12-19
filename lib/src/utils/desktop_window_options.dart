import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

WindowOptions createDesktopWindowOptions() {
  return const WindowOptions(
    size: Size(1280, 720),
    minimumSize: Size(350, 600),
    center: true,
    backgroundColor: Colors.transparent,
    skipTaskbar: false,
    titleBarStyle: TitleBarStyle.normal,
  );
}
