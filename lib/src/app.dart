import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'editor/editor_controller.dart';
import 'editor/preview_decoder.dart';
import 'engine/engine.dart';
import 'services/platform_services.dart';
import 'ui/app_scope.dart';
import 'ui/background_removal.dart';
import 'ui/editor_screen.dart';
import 'ui/export_dialog.dart';
import 'ui/theme.dart';
import 'ui/welcome_screen.dart';

const appTitle = 'Estudio Foto';

class EstudioApp extends StatelessWidget {
  const EstudioApp({
    super.key,
    required this.engine,
    required this.services,
    this.decoder,
    this.platform,
  });

  final PhotoEngine engine;
  final PlatformServices services;
  final PreviewDecoder? decoder;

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
      home: HomePage(engine: engine, services: services, decoder: decoder),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.engine,
    required this.services,
    this.decoder,
  });

  final PhotoEngine engine;
  final PlatformServices services;
  final PreviewDecoder? decoder;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> implements AppActions {
  late final EditorController _controller;
  late final StreamSubscription<AppNotice> _noticeSub;
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  bool _picking = false;

  @override
  void initState() {
    super.initState();
    _controller = EditorController(
      engine: widget.engine,
      services: widget.services,
      decoder: widget.decoder,
    );
    _noticeSub = _controller.notices.listen(_showNotice);
  }

  @override
  void dispose() {
    _noticeSub.cancel();
    _controller.dispose();
    super.dispose();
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

  // ------------------------------------------------------------ actions

  @override
  Future<void> openPhoto() async {
    if (_picking || _controller.isBusy) return;
    if (_controller.canUndo) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('¿Abrir otra foto?'),
          content: const Text(
            'Los cambios que no hayas exportado se perderán.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Abrir otra'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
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
      _controller.notify('No se pudo abrir el selector de archivos: $e',
          isError: true);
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

  // -------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: _controller,
      services: widget.services,
      actions: this,
      child: ScaffoldMessenger(
        key: _messenger,
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyO, control: true):
                openPhoto,
            const SingleActivator(LogicalKeyboardKey.keyZ, control: true):
                _controller.undo,
            const SingleActivator(
              LogicalKeyboardKey.keyZ,
              control: true,
              shift: true,
            ): _controller.redo,
            const SingleActivator(LogicalKeyboardKey.keyY, control: true):
                _controller.redo,
            const SingleActivator(LogicalKeyboardKey.keyS, control: true):
                exportImage,
          },
          child: Focus(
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
