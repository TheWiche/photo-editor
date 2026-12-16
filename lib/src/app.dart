import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'editor/editor_controller.dart';
import 'editor/preview_decoder.dart';
import 'editor/tools.dart';
import 'engine/engine.dart' show PhotoEngine;
import 'services/platform_services.dart';
import 'services/project_store.dart';
import 'ui/app_scope.dart';
import 'ui/ai_models.dart';
import 'ui/ai_tools.dart';
import 'ui/editor_screen.dart';
import 'ui/export_dialog.dart';
import 'ui/projects_view.dart';
import 'ui/theme.dart';
import 'ui/welcome_screen.dart';

const appTitle = 'Vora';

class VoraApp extends StatelessWidget {
  const VoraApp({
    super.key,
    required this.engine,
    required this.services,
    required this.store,
    this.decoder,
    this.platform,
    this.autosaveDelay = const Duration(seconds: 3),
  });

  final PhotoEngine engine;
  final PlatformServices services;
  final ProjectStore store;
  final PreviewDecoder? decoder;
  final Duration autosaveDelay;

  /// Overrides the target platform (tests).
  final TargetPlatform? platform;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: appTitle,
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(platform: platform),
      darkTheme: buildAppTheme(platform: platform),
      themeMode: ThemeMode.dark,
      locale: const Locale('es'),
      home: HomePage(
        engine: engine,
        services: services,
        store: store,
        decoder: decoder,
        autosaveDelay: autosaveDelay,
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.engine,
    required this.services,
    required this.store,
    this.decoder,
    this.autosaveDelay = const Duration(seconds: 3),
  });

  final PhotoEngine engine;
  final PlatformServices services;
  final ProjectStore store;
  final PreviewDecoder? decoder;
  final Duration autosaveDelay;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> implements AppActions {
  late final EditorController _controller;
  final _tools = ToolController();
  late final StreamSubscription<AppNotice> _noticeSub;
  late final AppLifecycleListener _lifecycle;
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  bool _picking = false;
  final _focus = FocusNode(debugLabel: 'atajos');
  bool _refocusScheduled = false;
  int _docSerial = 0;
  int? _lastLayer;
  Tool _lastTool = Tool.hand;

  @override
  void initState() {
    super.initState();
    _controller = EditorController(
      engine: widget.engine,
      services: widget.services,
      store: widget.store,
      decoder: widget.decoder,
      autosaveDelay: widget.autosaveDelay,
    );
    _noticeSub = _controller.notices.listen(_showNotice);
    _controller.addListener(_onControllerChange);
    _tools.addListener(_onToolsChange);
    FocusManager.instance.addListener(_onFocusChange);
    _lifecycle = AppLifecycleListener(onExitRequested: _onExitRequested);
    WidgetsBinding.instance.addPostFrameCallback((_) => _startup());
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onFocusChange);
    _focus.dispose();
    _lifecycle.dispose();
    _noticeSub.cancel();
    _controller.dispose();
    _tools.removeListener(_onToolsChange);
    _tools.dispose();
    super.dispose();
  }

  void _onControllerChange() {
    if (_controller.documentSerial != _docSerial) {
      _docSerial = _controller.documentSerial;
      _tools.resetForDocument();
    }
    // Smart selection clicks belong to one layer and one state of the image.
    final layer = _controller.activeLayer?.id;
    if (layer != _lastLayer) {
      _lastLayer = layer;
      _tools.clearSmartPoints();
      _tools.depthFocus = null;
      _controller.cancelDepthBlur();
    }
    final rev = _controller.info?.revision;
    if (_tools.smartPoints.isNotEmpty &&
        !_controller.smartSelecting &&
        _tools.smartRevision != null &&
        rev != _tools.smartRevision) {
      _tools.clearSmartPoints();
    }
  }

  void _onToolsChange() {
    final tool = _tools.tool;
    if (tool == _lastTool) return;
    // Leaving the depth blur tool drops an unapplied preview.
    if (_lastTool == Tool.depth) _controller.cancelDepthBlur();
    _lastTool = tool;
  }

  /// Shortcuts live on [_focus]. When focus falls back to a scope (for
  /// example after the window is deactivated, or a focused button goes away)
  /// key events would not reach them, so take focus back. Text fields and
  /// dialogs keep their own focus: only bare scopes are reclaimed.
  void _onFocusChange() {
    if (_refocusScheduled || _focus.hasFocus) return;
    final f = FocusManager.instance.primaryFocus;
    if (f != null && f is! FocusScopeNode) return;
    _refocusScheduled = true;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        _refocusScheduled = false;
        if (!mounted || _focus.hasFocus) return;
        final now = FocusManager.instance.primaryFocus;
        if (now != null && now is! FocusScopeNode) return;
        if (ModalRoute.of(context)?.isCurrent ?? true) _focus.requestFocus();
      })
      ..scheduleFrame();
  }

  void _showNotice(AppNotice n) {
    final messenger = _messenger.currentState;
    if (messenger == null) return;
    final scheme = Theme.of(context).colorScheme;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(
                n.isError ? Icons.error_outline : Icons.check_circle_outline,
                color: n.isError ? scheme.error : scheme.primary,
                size: 20,
              ),
              const SizedBox(width: 12),
              Expanded(child: Text(n.text)),
            ],
          ),
          duration: Duration(seconds: n.isError ? 6 : 3),
          showCloseIcon: n.isError,
        ),
      );
  }

  // ------------------------------------------------------- startup / exit

  Future<void> _startup() async {
    await _controller.refreshProjects();
    AutosaveInfo? info;
    try {
      info = await widget.store.readAutosaveInfo();
    } catch (_) {}
    if (info == null || !mounted) return;
    final recover = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.restore),
        title: const Text('Recuperar trabajo sin guardar'),
        content: Text(
          'La última vez la aplicación se cerró sin guardar «${info!.name}» '
          '(${formatDate(info.savedAt)}). ¿Quieres recuperarlo?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Descartar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Recuperar'),
          ),
        ],
      ),
    );
    if (recover == true) {
      final ok = await _controller.recoverAutosave(info);
      if (ok) {
        _controller.notify(
          'Trabajo recuperado. Guárdalo para conservarlo en «Mis proyectos».',
        );
      }
    } else {
      await _controller.discardAutosave();
    }
  }

  Future<AppExitResponse> _onExitRequested() async {
    if (!_controller.isDirty) return AppExitResponse.exit;
    final choice = await _askUnsaved(
      title: '¿Salir sin guardar?',
      discardLabel: 'Salir sin guardar',
      saveLabel: 'Guardar y salir',
    );
    switch (choice) {
      case _Unsaved.save:
        return await saveProject()
            ? AppExitResponse.exit
            : AppExitResponse.cancel;
      case _Unsaved.discard:
        await _controller.discardAutosave();
        return AppExitResponse.exit;
      case _Unsaved.cancel:
        return AppExitResponse.cancel;
    }
  }

  Future<_Unsaved> _askUnsaved({
    required String title,
    required String discardLabel,
    required String saveLabel,
  }) async {
    final name = _controller.documentName ?? 'La imagen';
    final r = await showDialog<_Unsaved>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded),
        title: Text(title),
        content: Text(
          '«$name» tiene cambios que no están guardados en «Mis proyectos». '
          'Si continúas sin guardar, se perderán.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, _Unsaved.cancel),
            child: const Text('Cancelar'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(c, _Unsaved.discard),
            child: Text(discardLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, _Unsaved.save),
            child: Text(saveLabel),
          ),
        ],
      ),
    );
    return r ?? _Unsaved.cancel;
  }

  /// True when it is fine to replace the open document.
  Future<bool> _confirmDiscard() async {
    if (!_controller.hasDocument || !_controller.isDirty) return true;
    switch (await _askUnsaved(
      title: 'Hay cambios sin guardar',
      discardLabel: 'Descartar cambios',
      saveLabel: 'Guardar',
    )) {
      case _Unsaved.save:
        return saveProject();
      case _Unsaved.discard:
        return true;
      case _Unsaved.cancel:
        return false;
    }
  }

  // ------------------------------------------------------------ actions

  @override
  Future<void> openPhoto() async {
    if (_picking || _controller.isBusy) return;
    if (!await _confirmDiscard()) return;
    final file = await _pick('Abrir foto');
    if (file != null) await _controller.openImage(file);
  }

  @override
  Future<void> addLayerFromFile() async {
    if (_controller.isBusy) return;
    final file = await _pick('Añadir imagen como capa');
    if (file != null) await _controller.addLayer(file);
  }

  Future<PickedImage?> _pick(String title) async {
    _picking = true;
    try {
      return await widget.services.pickImage(dialogTitle: title);
    } catch (e) {
      _controller.notify(
        'No se pudo abrir el selector de archivos: $e',
        isError: true,
      );
      return null;
    } finally {
      _picking = false;
    }
  }

  @override
  Future<void> exportImage() async {
    if (!_controller.hasDocument || _controller.isBusy) return;
    await runExportFlow(context, _controller);
  }

  @override
  Future<void> removeBackground() async {
    if (!_controller.hasDocument || _controller.isBusy) return;
    await runBackgroundRemovalFlow(context, _controller);
  }

  @override
  Future<bool> saveProject({bool asNew = false}) async {
    if (!_controller.hasDocument || _controller.isBusy) return false;
    final project = _controller.project;
    if (project == null || asNew) {
      final name = await askProjectName(
        context,
        initial: project == null
            ? _controller.baseName
            : '${project.name} (copia)',
        title: asNew ? 'Guardar como proyecto nuevo' : 'Guardar proyecto',
        action: 'Guardar',
      );
      if (name == null) return false;
      return _controller.saveProject(name: name, asNew: true);
    }
    return _controller.saveProject();
  }

  @override
  Future<void> openProject(ProjectEntry entry) async {
    if (_controller.isBusy) return;
    if (_controller.project?.id == entry.id && !_controller.isDirty) return;
    if (!await _confirmDiscard()) return;
    await _controller.openProject(entry);
  }

  @override
  Future<void> showProjects() async {
    await _controller.refreshProjects();
    if (!mounted) return;
    final scope = AppScope(
      controller: _controller,
      services: widget.services,
      actions: this,
      tools: _tools,
      child: const SizedBox.shrink(),
    );
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => ProjectsPage(scope: scope)));
  }

  @override
  Future<void> showModels() => showModelsDialog(context, _controller);

  @override
  Future<void> upscale() => runUpscaleFlow(context, _controller);

  @override
  Future<void> depthPreview() => runDepthPreview(context, _controller, _tools);

  @override
  Future<void> depthApply() => runDepthApply(context, _controller, _tools);

  @override
  Future<void> addDepthLayer() => runAddDepthLayer(context, _controller);

  @override
  Future<void> magicErase({bool selectionOnly = false}) async {
    if (!_controller.hasDocument || _controller.isBusy) return;
    final strokes = selectionOnly ? const <MagicStroke>[] : _tools.magicStrokes;
    if (strokes.isEmpty && !_controller.hasSelection) {
      _controller.notify(
        'Pinta primero sobre lo que quieras quitar, o haz una selección.',
        isError: true,
      );
      return;
    }
    final done = await runMagicEraseFlow(context, _controller, [
      for (final s in strokes) s.toEngine(),
    ]);
    if (done && !selectionOnly) _tools.clearMagicStrokes();
  }

  // ---------------------------------------------------------- shortcuts

  VoidCallback _doc(VoidCallback f) => () {
    if (_controller.hasDocument && !_controller.isBusy) f();
  };

  Map<ShortcutActivator, VoidCallback> get _bindings => {
    const SingleActivator(LogicalKeyboardKey.keyO, control: true): openPhoto,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true):
        _controller.undo,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true):
        _controller.redo,
    const SingleActivator(LogicalKeyboardKey.keyY, control: true):
        _controller.redo,
    const SingleActivator(LogicalKeyboardKey.keyS, control: true): _doc(
      saveProject,
    ),
    const SingleActivator(LogicalKeyboardKey.keyS, control: true, shift: true):
        _doc(() => saveProject(asNew: true)),
    const SingleActivator(LogicalKeyboardKey.keyE, control: true): exportImage,
    const SingleActivator(LogicalKeyboardKey.keyA, control: true): _doc(
      _controller.selectAll,
    ),
    const SingleActivator(LogicalKeyboardKey.keyD, control: true): _doc(
      _controller.deselect,
    ),
    const SingleActivator(LogicalKeyboardKey.keyI, control: true, shift: true):
        _doc(_controller.invertSelection),
    const SingleActivator(LogicalKeyboardKey.keyJ, control: true): _doc(() {
      if (_controller.hasSelection) _controller.copySelectionToLayer();
    }),
    const SingleActivator(LogicalKeyboardKey.delete): _doc(() {
      if (_controller.hasSelection) _controller.deleteSelection();
    }),
    const SingleActivator(LogicalKeyboardKey.backspace): _doc(() {
      if (_controller.hasSelection) _controller.deleteSelection();
    }),
    const SingleActivator(LogicalKeyboardKey.escape): _doc(() {
      if (_tools.pickingSource) {
        _tools.pickingSource = false;
      } else if (_tools.tool == Tool.magic && _tools.magicStrokes.isNotEmpty) {
        _tools.clearMagicStrokes();
      } else {
        _controller.deselect();
      }
    }),
    const SingleActivator(LogicalKeyboardKey.bracketLeft): _doc(
      () => _tools.resizeBrush(bigger: false),
    ),
    const SingleActivator(LogicalKeyboardKey.bracketRight): _doc(
      () => _tools.resizeBrush(bigger: true),
    ),
    for (final e in toolInfo.entries)
      SingleActivator(e.value.key): _doc(() => _tools.tool = e.key),
  };

  // -------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: _controller,
      services: widget.services,
      actions: this,
      tools: _tools,
      child: ScaffoldMessenger(
        key: _messenger,
        child: CallbackShortcuts(
          bindings: _bindings,
          child: Focus(
            focusNode: _focus,
            autofocus: true,
            child: ListenableBuilder(
              listenable: _controller,
              builder: (context, _) => Stack(
                children: [
                  Positioned.fill(
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 220),
                      child: _controller.hasDocument
                          ? const EditorScreen(key: ValueKey('editor'))
                          : const WelcomeScreen(key: ValueKey('welcome')),
                    ),
                  ),
                  if (_controller.isBusy)
                    Positioned.fill(
                      child: BusyOverlay(label: _controller.busyLabel),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _Unsaved { save, discard, cancel }

class BusyOverlay extends StatelessWidget {
  const BusyOverlay({super.key, this.label});

  final String? label;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      label: label ?? 'Trabajando',
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.45),
        child: Center(
          child: Card(
            color: AppColors.panelHigh,
            elevation: 8,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                  const SizedBox(width: 16),
                  Text(
                    label ?? 'Trabajando…',
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
