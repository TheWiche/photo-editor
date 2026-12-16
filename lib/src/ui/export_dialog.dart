import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import '../engine/engine.dart';
import 'theme.dart';

class ExportOptions {
  const ExportOptions(this.format, this.quality);

  final ExportFormat format;
  final int quality;
}

extension ExportFormatX on ExportFormat {
  String get label => switch (this) {
    ExportFormat.png => 'PNG',
    ExportFormat.jpeg => 'JPG',
    ExportFormat.webp => 'WebP',
  };

  String get extension => switch (this) {
    ExportFormat.png => 'png',
    ExportFormat.jpeg => 'jpg',
    ExportFormat.webp => 'webp',
  };

  String get mimeType => switch (this) {
    ExportFormat.png => 'image/png',
    ExportFormat.jpeg => 'image/jpeg',
    ExportFormat.webp => 'image/webp',
  };

  String get description => switch (this) {
    ExportFormat.png => 'Sin pérdida de calidad. Conserva la transparencia.',
    ExportFormat.jpeg =>
      'Archivo ligero, ideal para compartir. No admite transparencia.',
    ExportFormat.webp => 'Formato moderno. Conserva la transparencia.',
  };
}

/// Asks for format and quality, encodes, then saves with the system dialog.
Future<void> runExportFlow(
  BuildContext context,
  EditorController controller,
) async {
  final info = controller.info;
  if (info == null) return;
  final options = await showDialog<ExportOptions>(
    context: context,
    builder: (_) => ExportDialog(width: info.width, height: info.height),
  );
  if (options == null) return;
  final bytes = await controller.export(options.format, options.quality);
  if (bytes == null) return;
  final fileName = '${controller.baseName}-editada.${options.format.extension}';
  try {
    final where = await controller.services.saveImage(
      bytes: bytes,
      fileName: fileName,
      mimeType: options.format.mimeType,
      extension: options.format.extension,
    );
    if (where != null) controller.notify('Imagen guardada: $where');
  } catch (e) {
    controller.notify('No se pudo guardar la imagen: $e', isError: true);
  }
}

class ExportDialog extends StatefulWidget {
  const ExportDialog({super.key, required this.width, required this.height});

  final int width;
  final int height;

  @override
  State<ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<ExportDialog> {
  ExportFormat _format = ExportFormat.png;
  double _quality = 90;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return AlertDialog(
      title: const Text('Exportar imagen'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Formato', style: text.labelLarge),
            const SizedBox(height: 8),
            SegmentedButton<ExportFormat>(
              showSelectedIcon: false,
              segments: [
                for (final f in ExportFormat.values)
                  ButtonSegment(value: f, label: Text(f.label)),
              ],
              selected: {_format},
              onSelectionChanged: (s) => setState(() => _format = s.first),
            ),
            const SizedBox(height: 10),
            Text(
              _format.description,
              style: text.bodySmall?.copyWith(color: AppColors.textMuted),
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 160),
              alignment: Alignment.topCenter,
              child: _format == ExportFormat.jpeg
                  ? Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Text('Calidad', style: text.labelLarge),
                              const Spacer(),
                              Text(
                                '${_quality.round()}',
                                style: text.bodyMedium,
                              ),
                            ],
                          ),
                          Slider(
                            key: const ValueKey('quality'),
                            value: _quality,
                            min: 1,
                            max: 100,
                            divisions: 99,
                            label: '${_quality.round()}',
                            onChanged: (v) => setState(() => _quality = v),
                          ),
                          Text(
                            'Más calidad = archivo más grande. 85–92 suele '
                            'ser un buen equilibrio.',
                            style: text.bodySmall?.copyWith(
                              color: AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox(width: double.infinity),
            ),
            const SizedBox(height: 16),
            Text(
              'Tamaño: ${widget.width} × ${widget.height} px',
              style: text.bodySmall?.copyWith(color: AppColors.textMuted),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(
            context,
            ExportOptions(_format, _quality.round()),
          ),
          child: const Text('Exportar…'),
        ),
      ],
    );
  }
}
