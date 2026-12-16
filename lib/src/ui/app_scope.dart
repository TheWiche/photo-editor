import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import '../editor/tools.dart';
import '../services/platform_services.dart';
import '../services/project_store.dart';
import 'theme.dart';

/// Actions that need dialogs or file pickers.
abstract interface class AppActions {
  Future<void> openPhoto();
  Future<void> addLayerFromFile();
  Future<void> exportImage();
  Future<void> removeBackground();

  /// Saves into "Mis proyectos"; asks for a name the first time.
  Future<bool> saveProject({bool asNew = false});
  Future<void> openProject(ProjectEntry entry);
  Future<void> showProjects();
}

class AppScope extends InheritedWidget {
  const AppScope({
    super.key,
    required this.controller,
    required this.services,
    required this.actions,
    required this.tools,
    required super.child,
  });

  final EditorController controller;
  final PlatformServices services;
  final AppActions actions;
  final ToolController tools;

  static AppScope of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope missing');
    return scope!;
  }

  @override
  bool updateShouldNotify(AppScope oldWidget) =>
      controller != oldWidget.controller ||
      services != oldWidget.services ||
      actions != oldWidget.actions ||
      tools != oldWidget.tools;
}

extension PlatformContext on BuildContext {
  bool get isDesktop => isDesktopPlatform(Theme.of(this).platform);

  /// Appends a keyboard shortcut hint on desktop only.
  String withShortcut(String label, String shortcut) =>
      isDesktop ? '$label ($shortcut)' : label;
}
