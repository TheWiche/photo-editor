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

/// Makes sure the model is installed (asking before downloading), then
/// removes the background of the active layer.
Future<void> runBackgroundRemovalFlow(
  BuildContext context,
  EditorController controller,
) async {
  final engine = controller.engine;
  final String dir;
  String? modelPath;
  try {
    dir = await controller.services.modelDirectory();
    modelPath = engine.backgroundModelPath(dir);
  } catch (e) {
    controller.notify(
      'No se pudo preparar el modelo: ${describeError(e)}',
      isError: true,
    );
    return;
  }

  if (modelPath == null) {
    if (!context.mounted) return;
    final ModelInfo model;
    try {
      model = engine.backgroundModel();
    } catch (e) {
      controller.notify(
        'No se pudo consultar el modelo: ${describeError(e)}',
        isError: true,
      );
      return;
    }
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => ModelConsentDialog(model: model),
    );
    if (accepted != true || !context.mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ModelDownloadDialog(
        model: model,
        download: () => engine.downloadBackgroundModel(dir),
      ),
    );
    if (ok != true) return;
    modelPath = engine.backgroundModelPath(dir);
    if (modelPath == null) {
      controller.notify(
        'El modelo se descargó pero no se encuentra. Inténtalo de nuevo.',
        isError: true,
      );
      return;
    }
  }

  final layerName = controller.activeLayer?.name;
  final done = await controller.removeBackground(modelPath);
  if (done) {
    controller.notify(
      layerName == null
          ? 'Fondo eliminado'
          : 'Fondo eliminado en «$layerName». Puedes deshacerlo si no te '
                'convence.',
    );
  }
}

class ModelConsentDialog extends StatelessWidget {
  const ModelConsentDialog({super.key, required this.model});

  final ModelInfo model;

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
      title: const Text('Descargar el modelo para quitar fondos'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Para quitar el fondo se necesita un modelo de inteligencia '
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
        title: Text(_error == null ? 'Descargando modelo…' : 'Error en la descarga'),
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
