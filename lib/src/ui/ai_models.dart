import 'dart:async';

import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import '../editor/errors.dart';
import '../engine/engine.dart';
import 'theme.dart';

String formatBytes(BigInt bytes) {
  final b = bytes.toDouble();
  if (b >= 1024 * 1024 * 1024) {
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
  if (b >= 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(0)} MB';
  if (b >= 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
  return '${bytes.toInt()} B';
}

/// What each model is for, in the user's words.
const modelPurpose = {
  AiKind.background: (
    title: 'Quitar fondo',
    consentTitle: 'Descargar el modelo para quitar fondos',
    why: 'Para quitar el fondo se necesita',
  ),
  AiKind.eraser: (
    title: 'Borrador mágico',
    consentTitle: 'Descargar el modelo del borrador mágico',
    why: 'Para borrar objetos con el borrador mágico se necesita',
  ),
  AiKind.segment: (
    title: 'Selección inteligente',
    consentTitle: 'Descargar el modelo de selección inteligente',
    why: 'Para seleccionar objetos con un clic se necesita',
  ),
  AiKind.upscale: (
    title: 'Ampliar imagen',
    consentTitle: 'Descargar el modelo para ampliar imágenes',
    why: 'Para ampliar la imagen sin perder detalle se necesita',
  ),
  AiKind.depth: (
    title: 'Desenfoque de fondo',
    consentTitle: 'Descargar el modelo de profundidad',
    why:
        'Para saber qué está cerca y qué lejos, y desenfocar el fondo, se '
        'necesita',
  ),
};

/// Returns the path of [kind], asking before downloading it. Null when the
/// user declines or something fails (already reported).
Future<String?> ensureModel(
  BuildContext context,
  EditorController controller,
  AiKind kind,
) async {
  final engine = controller.engine;
  final String dir;
  String? path;
  try {
    dir = await controller.services.modelDirectory();
    path = engine.modelPath(kind, dir);
  } catch (e) {
    controller.notify(
      'No se pudo preparar el modelo: ${describeError(e)}',
      isError: true,
    );
    return null;
  }
  if (path != null) return path;
  if (!context.mounted) return null;
  final ModelInfo model;
  try {
    model = engine.modelInfo(kind);
  } catch (e) {
    controller.notify(
      'No se pudo consultar el modelo: ${describeError(e)}',
      isError: true,
    );
    return null;
  }
  final accepted = await showDialog<bool>(
    context: context,
    builder: (_) => ModelConsentDialog(model: model, kind: kind),
  );
  if (accepted != true || !context.mounted) return null;
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => ModelDownloadDialog(
      model: model,
      download: () => engine.downloadModel(kind, dir),
    ),
  );
  if (ok != true) return null;
  path = engine.modelPath(kind, dir);
  if (path == null) {
    controller.notify(
      'El modelo se descargó pero no se encuentra. Inténtalo de nuevo.',
      isError: true,
    );
  }
  return path;
}

/// Removes the background of the active layer, downloading the model first
/// if needed.
Future<void> runBackgroundRemovalFlow(
  BuildContext context,
  EditorController controller,
) async {
  final path = await ensureModel(context, controller, AiKind.background);
  if (path == null) return;
  final layerName = controller.activeLayer?.name;
  final done = await controller.removeBackground(path);
  if (done) {
    controller.notify(
      layerName == null
          ? 'Fondo eliminado'
          : 'Fondo eliminado en «$layerName». Puedes deshacerlo si no te '
                'convence.',
    );
  }
}

/// Magic eraser over [strokes] (or the selection when empty).
Future<bool> runMagicEraseFlow(
  BuildContext context,
  EditorController controller,
  List<Stroke> strokes,
) async {
  final path = await ensureModel(context, controller, AiKind.eraser);
  if (path == null) return false;
  final done = await controller.eraseWithAi(strokes, path);
  if (done) {
    controller.notify('Objetos borrados. Puedes deshacerlo si no te convence.');
  }
  return done;
}

/// Lists the AI models with their state and lets the user delete them.
Future<void> showModelsDialog(
  BuildContext context,
  EditorController controller,
) async {
  String dir;
  try {
    dir = await controller.services.modelDirectory();
  } catch (e) {
    controller.notify(
      'No se pudo abrir la carpeta de modelos: ${describeError(e)}',
      isError: true,
    );
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (_) => _ModelsDialog(controller: controller, dir: dir),
  );
}

class _ModelsDialog extends StatefulWidget {
  const _ModelsDialog({required this.controller, required this.dir});

  final EditorController controller;
  final String dir;

  @override
  State<_ModelsDialog> createState() => _ModelsDialogState();
}

class _ModelsDialogState extends State<_ModelsDialog> {
  final _deleting = <AiKind>{};

  Future<void> _delete(AiKind kind, ModelInfo model) async {
    setState(() => _deleting.add(kind));
    try {
      await widget.controller.engine.deleteModel(kind, widget.dir);
      widget.controller.notify('Modelo «${model.name}» eliminado');
    } catch (e) {
      widget.controller.notify(
        'No se pudo eliminar el modelo: ${describeError(e)}',
        isError: true,
      );
    }
    if (mounted) setState(() => _deleting.remove(kind));
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final engine = widget.controller.engine;
    return AlertDialog(
      icon: const Icon(Icons.memory),
      title: const Text('Modelos de IA'),
      scrollable: true,
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Se descargan la primera vez que usas la función y funcionan '
              'sin conexión. Puedes eliminarlos para liberar espacio; se '
              'volverán a descargar si los necesitas.',
              style: text.bodyMedium?.copyWith(
                color: AppColors.textMuted,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            for (final kind in AiKind.values)
              Builder(
                builder: (context) {
                  ModelInfo? model;
                  String? path;
                  try {
                    model = engine.modelInfo(kind);
                    path = engine.modelPath(kind, widget.dir);
                  } catch (_) {}
                  final installed = path != null;
                  return ListTile(
                    key: ValueKey('model-${kind.name}'),
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      installed
                          ? Icons.check_circle_outline
                          : Icons.cloud_download_outlined,
                      color: installed ? AppColors.accent : AppColors.textMuted,
                    ),
                    title: Text(modelPurpose[kind]!.title),
                    subtitle: Text(
                      model == null
                          ? 'No disponible'
                          : '${model.name} · ${formatBytes(model.sizeBytes)} · '
                                '${installed ? 'Descargado' : 'No descargado'}',
                    ),
                    trailing: installed && model != null
                        ? IconButton(
                            tooltip: 'Eliminar «${model.name}»',
                            onPressed: _deleting.contains(kind)
                                ? null
                                : () => _delete(kind, model!),
                            icon: const Icon(Icons.delete_outline),
                          )
                        : null,
                  );
                },
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}

class ModelConsentDialog extends StatelessWidget {
  const ModelConsentDialog({
    super.key,
    required this.model,
    this.kind = AiKind.background,
  });

  final ModelInfo model;
  final AiKind kind;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget row(String k, String v) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 84,
            child: Text(
              k,
              style: text.bodyMedium?.copyWith(color: AppColors.textMuted),
            ),
          ),
          Expanded(child: Text(v, style: text.bodyMedium)),
        ],
      ),
    );
    return AlertDialog(
      icon: const Icon(Icons.download_for_offline_outlined),
      title: Text(modelPurpose[kind]!.consentTitle),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${modelPurpose[kind]!.why} un modelo de inteligencia '
              'artificial. Se descarga una sola vez y después funciona sin '
              'conexión: tus fotos nunca salen del dispositivo.',
              style: text.bodyMedium?.copyWith(height: 1.4),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.panel,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppColors.outlineSoft),
              ),
              child: Column(
                children: [
                  row('Modelo', model.name),
                  row('Tamaño', formatBytes(model.sizeBytes)),
                  row('Licencia', model.license),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Ahora no'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text('Descargar (${formatBytes(model.sizeBytes)})'),
        ),
      ],
    );
  }
}

/// Shows download progress. Pops `true` on success, `false` on cancel/error.
class ModelDownloadDialog extends StatefulWidget {
  const ModelDownloadDialog({
    super.key,
    required this.model,
    required this.download,
  });

  final ModelInfo model;
  final Stream<DownloadProgress> Function() download;

  @override
  State<ModelDownloadDialog> createState() => _ModelDownloadDialogState();
}

class _ModelDownloadDialogState extends State<ModelDownloadDialog> {
  StreamSubscription<DownloadProgress>? _sub;
  DownloadProgress? _progress;
  String? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  void _start() {
    setState(() {
      _error = null;
      _progress = null;
    });
    _sub = widget.download().listen(
      (p) => setState(() => _progress = p),
      onError: (Object e) {
        if (mounted) setState(() => _error = describeError(e));
      },
      onDone: () {
        if (mounted && _error == null) Navigator.pop(context, true);
      },
      cancelOnError: true,
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final p = _progress;
    final total = p == null || p.total == BigInt.zero
        ? widget.model.sizeBytes
        : p.total;
    final fraction = p == null || total == BigInt.zero
        ? null
        : (p.received.toDouble() / total.toDouble()).clamp(0.0, 1.0);

    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(
          _error == null ? 'Descargando modelo…' : 'Error en la descarga',
        ),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error == null) ...[
                LinearProgressIndicator(
                  value: fraction,
                  minHeight: 6,
                  borderRadius: BorderRadius.circular(3),
                ),
                const SizedBox(height: 12),
                Text(
                  p == null
                      ? 'Conectando…'
                      : '${formatBytes(p.received)} de ${formatBytes(total)}'
                            '${fraction == null ? '' : ' · ${(fraction * 100).round()} %'}',
                  style: text.bodyMedium?.copyWith(
                    color: AppColors.textMuted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ] else
                Text(
                  'No se pudo descargar «${widget.model.name}»: $_error\n\n'
                  'Comprueba tu conexión a internet y vuelve a intentarlo.',
                  style: text.bodyMedium?.copyWith(height: 1.4),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _sub?.cancel();
              Navigator.pop(context, false);
            },
            child: Text(_error == null ? 'Cancelar' : 'Cerrar'),
          ),
          if (_error != null)
            FilledButton(onPressed: _start, child: const Text('Reintentar')),
        ],
      ),
    );
  }
}
