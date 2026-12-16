import 'dart:async';

import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import '../editor/tools.dart';
import '../engine/engine.dart';
import 'ai_models.dart';
import 'theme.dart';

/// Largest result the upscaler accepts, in megapixels.
const maxUpscaleMegapixels = 128;

/// "12,5 MP"
String formatMegapixels(int width, int height) {
  final mp = width * height / 1e6;
  return '${mp.toStringAsFixed(mp < 10 ? 1 : 0).replaceAll('.', ',')} MP';
}

// ---------------------------------------------------------- smart selection

/// Adds a click to the smart selection session and recomputes it with every
/// point so far. The point is dropped again if nothing could be computed.
Future<void> runSmartSelectTap(
  BuildContext context,
  EditorController controller,
  ToolController tools,
  DocPoint at, {
  required bool exclude,
}) async {
  if (controller.smartSelecting || controller.isBusy) return;
  tools.addSmartPoint(SmartPoint(x: at.x, y: at.y, include: !exclude));
  final path = await ensureModel(context, controller, AiKind.segment);
  if (path == null) {
    tools.removeLastSmartPoint();
    return;
  }
  final ok = await controller.smartSelect(tools.smartPoints, path);
  if (!ok) {
    tools.removeLastSmartPoint();
    return;
  }
  tools.smartRevision = controller.info?.revision;
}

// -------------------------------------------------------------- depth blur

bool _depthLayerOk(EditorController c) {
  final layer = c.activeLayer;
  if (layer != null && layer.isText) {
    c.notify(
      'El desenfoque de fondo funciona sobre capas de imagen. Selecciona una '
      'en «Capas».',
      isError: true,
    );
    return false;
  }
  return true;
}

DocPoint? _focusOf(ToolController tools) {
  final f = tools.depthFocus;
  return f == null ? null : DocPoint(x: f.dx, y: f.dy);
}

/// Shows the depth blur with the current strength and focus, without history.
Future<void> runDepthPreview(
  BuildContext context,
  EditorController controller,
  ToolController tools,
) async {
  if (!_depthLayerOk(controller)) return;
  final path = await ensureModel(context, controller, AiKind.depth);
  if (path == null) return;
  await controller.depthBlur(
    tools.depthStrength,
    _focusOf(tools),
    commit: false,
    modelPath: path,
  );
}

/// Applies the previewed depth blur as one undo step.
Future<void> runDepthApply(
  BuildContext context,
  EditorController controller,
  ToolController tools,
) async {
  if (!_depthLayerOk(controller)) return;
  final path = await ensureModel(context, controller, AiKind.depth);
  if (path == null) return;
  final ok = await controller.depthBlur(
    tools.depthStrength,
    _focusOf(tools),
    commit: true,
    modelPath: path,
  );
  if (ok) {
    controller.notify(
      'Desenfoque aplicado. Puedes deshacerlo si no te convence.',
    );
  }
}

Future<void> runAddDepthLayer(
  BuildContext context,
  EditorController controller,
) async {
  if (!_depthLayerOk(controller)) return;
  final path = await ensureModel(context, controller, AiKind.depth);
  if (path == null) return;
  if (await controller.addDepthLayer(path)) {
    controller.notify(
      'Mapa de profundidad añadido como capa: blanco es lo cercano.',
    );
  }
}

// ----------------------------------------------------------------- upscale

/// Asks ×2 or ×4, downloads the model if needed and runs the upscale with a
/// cancellable progress dialog.
Future<void> runUpscaleFlow(
  BuildContext context,
  EditorController controller,
) async {
  final info = controller.info;
  if (info == null || controller.isBusy || controller.longAiRunning) return;
  final factor = await showDialog<int>(
    context: context,
    builder: (_) => UpscaleDialog(width: info.width, height: info.height),
  );
  if (factor == null || !context.mounted) return;
  final path = await ensureModel(context, controller, AiKind.upscale);
  if (path == null || !context.mounted) return;
  final run = controller.upscale(factor, path);
  final outcome = await showDialog<AiOutcome>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        UpscaleProgressDialog(controller: controller, factor: factor, run: run),
  );
  final done = controller.info;
  if (outcome == AiOutcome.done && done != null) {
    controller.notify('Imagen ampliada a ${done.width} × ${done.height} px');
  }
}

class UpscaleDialog extends StatefulWidget {
  const UpscaleDialog({super.key, required this.width, required this.height});

  final int width;
  final int height;

  @override
  State<UpscaleDialog> createState() => _UpscaleDialogState();
}

class _UpscaleDialogState extends State<UpscaleDialog> {
  int? _factor;

  bool _fits(int f) =>
      widget.width * f * widget.height * f <= maxUpscaleMegapixels * 1000000;

  @override
  void initState() {
    super.initState();
    _factor = _fits(2) ? 2 : null;
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget option(int f) {
      final ok = _fits(f);
      final w = widget.width * f, h = widget.height * f;
      final selected = _factor == f;
      return Expanded(
        child: Opacity(
          opacity: ok ? 1 : 0.55,
          child: InkWell(
            key: ValueKey('upscale-$f'),
            borderRadius: BorderRadius.circular(10),
            onTap: ok ? () => setState(() => _factor = f) : null,
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: selected ? const Color(0xFF23314D) : AppColors.panel,
                border: Border.all(
                  color: selected ? AppColors.accent : AppColors.outlineSoft,
                  width: selected ? 2 : 1,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('×$f', style: text.headlineSmall),
                  const SizedBox(height: 4),
                  Text('$w × $h px', style: text.bodyMedium),
                  Text(
                    ok
                        ? formatMegapixels(w, h)
                        : 'Supera el máximo de $maxUpscaleMegapixels MP',
                    style: text.bodySmall?.copyWith(
                      color: ok ? AppColors.textMuted : AppColors.danger,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final none = !_fits(2);
    return AlertDialog(
      icon: const Icon(Icons.zoom_out_map),
      title: const Text('Ampliar la imagen'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'La inteligencia artificial añade detalle al agrandar, en vez de '
              'solo estirar los píxeles. Se amplían el lienzo y todas las '
              'capas. Ahora: ${widget.width} × ${widget.height} px.',
              style: text.bodyMedium?.copyWith(height: 1.4),
            ),
            const SizedBox(height: 14),
            Row(children: [option(2), const SizedBox(width: 10), option(4)]),
            const SizedBox(height: 12),
            Text(
              none
                  ? 'La imagen ya es demasiado grande: el resultado pasaría de '
                        '$maxUpscaleMegapixels megapíxeles. Recórtala o redúcela '
                        'antes de ampliar.'
                  : 'Puede tardar varios minutos en imágenes grandes; podrás '
                        'cancelarlo sin perder nada.',
              style: text.bodySmall?.copyWith(
                color: none ? AppColors.danger : AppColors.textMuted,
              ),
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
          key: const ValueKey('upscale-go'),
          onPressed: _factor == null
              ? null
              : () => Navigator.pop(context, _factor),
          child: const Text('Ampliar'),
        ),
      ],
    );
  }
}

/// Polls the engine's progress while [run] is going; pops its outcome.
class UpscaleProgressDialog extends StatefulWidget {
  const UpscaleProgressDialog({
    super.key,
    required this.controller,
    required this.factor,
    required this.run,
  });

  final EditorController controller;
  final int factor;
  final Future<AiOutcome> run;

  @override
  State<UpscaleProgressDialog> createState() => _UpscaleProgressDialogState();
}

class _UpscaleProgressDialogState extends State<UpscaleProgressDialog> {
  Timer? _poll;
  double _progress = 0;
  bool _cancelling = false;

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(const Duration(milliseconds: 200), (_) {
      final p = widget.controller.aiProgress();
      if (p != _progress) setState(() => _progress = p);
    });
    widget.run.then((outcome) {
      if (mounted) Navigator.pop(context, outcome);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(
          _cancelling ? 'Cancelando…' : 'Ampliando ×${widget.factor}…',
        ),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LinearProgressIndicator(
                key: const ValueKey('upscale-progress'),
                value: _progress <= 0 ? null : _progress,
                minHeight: 6,
                borderRadius: BorderRadius.circular(3),
              ),
              const SizedBox(height: 12),
              Text(
                _cancelling
                    ? 'Deteniendo; la imagen se queda como estaba.'
                    : '${(_progress * 100).round()} % · si cancelas, la '
                          'imagen se queda como estaba.',
                style: text.bodyMedium?.copyWith(color: AppColors.textMuted),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('upscale-cancel'),
            onPressed: _cancelling
                ? null
                : () {
                    setState(() => _cancelling = true);
                    widget.controller.cancelAi();
                  },
            child: const Text('Cancelar'),
          ),
        ],
      ),
    );
  }
}
