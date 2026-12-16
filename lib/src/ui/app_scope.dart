import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import '../services/platform_services.dart';
import 'theme.dart';

/// Actions that need dialogs or file pickers.
abstract interface class AppActions {
  Future<void> openPhoto();
  Future<void> addLayerFromFile();
  Future<void> exportImage();
  Future<void> removeBackground();
}

class AppScope extends InheritedWidget {
  const AppScope({
    super.key,
    required this.controller,
    required this.services,
    required this.actions,
    required super.child,
  });

  final EditorController controller;
  final PlatformServices services;
  final AppActions actions;

  static AppScope of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope missing');
    return scope!;
  }

  @override
  bool updateShouldNotify(AppScope oldWidget) =>
      controller != oldWidget.controller ||
      services != oldWidget.services ||
      actions != oldWidget.actions;
}

extension PlatformContext on BuildContext {
  bool get isDesktop => isDesktopPlatform(Theme.of(this).platform);

  /// Appends a keyboard shortcut hint on desktop only.
  String withShortcut(String label, String shortcut) =>
      isDesktop ? '$label ($shortcut)' : label;
}
