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

  /// Downloaded AI models (view and delete).
  Future<void> showModels();

  /// Magic eraser over the pending strokes, or over the selection when there
  /// are none or [selectionOnly] is set.
  Future<void> magicErase({bool selectionOnly = false});

  /// Enlarges the image ×2 or ×4 with AI.
  Future<void> upscale();

  /// Depth blur: preview with the current strength and focus.
  Future<void> depthPreview();
  Future<void> depthApply();
  Future<void> addDepthLayer();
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
