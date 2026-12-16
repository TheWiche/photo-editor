import 'dart:math' as math;

import 'package:flutter/material.dart' hide BlendMode;

import '../editor/editor_controller.dart';
import '../editor/tools.dart';
import '../engine/engine.dart';
import 'color_picker.dart';
import 'theme.dart';

double _maxTextSize(EditorController c) {
  final info = c.info;
  return info == null ? 400 : math.max(info.width, info.height) / 2;
}

/// Asks for a new text and adds it, centred on [at] when given.
Future<void> addTextFlow(
  BuildContext context,
  EditorController c,
  ToolController tools, {
  DocPoint? at,
}) async {
  final info = c.info;
  final side = info == null ? 1000 : math.min(info.width, info.height);
  final spec = await showTextDialog(
    context,
    initial: TextSpec(
      content: '',
      size: (side / 10).clamp(16.0, 400.0).roundToDouble(),
      color: tools.textColor,
      bold: true,
      align: TextAlignment.center,
    ),
    editing: false,
    maxSize: _maxTextSize(c),
  );
  if (spec == null) return;
  tools.textColor = spec.color;
  await c.addTextLayer(spec, center: at);
}

/// Opens the text dialog for [layer] and applies the result.
Future<void> editTextLayer(
  BuildContext context,
  EditorController c,
  LayerInfo layer,
) async {
  final spec = layer.text;
  if (spec == null) return;
  final edited = await showTextDialog(
    context,
    initial: spec,
    editing: true,
    maxSize: _maxTextSize(c),
  );
  if (edited != null && edited != spec) await c.setText(layer.id, edited);
}

/// Asks for the content and style of a text layer.
Future<TextSpec?> showTextDialog(
  BuildContext context, {
  required TextSpec initial,
  required bool editing,
  double maxSize = 400,
}) => showDialog<TextSpec>(
  context: context,
  builder: (_) =>
      _TextDialog(initial: initial, editing: editing, maxSize: maxSize),
);

class _TextDialog extends StatefulWidget {
  const _TextDialog({
    required this.initial,
    required this.editing,
    required this.maxSize,
  });

  final TextSpec initial;
  final bool editing;
  final double maxSize;

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late TextSpec _spec = widget.initial;
  late final _text = TextEditingController(text: widget.initial.content);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  bool get _valid => _text.text.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final maxSize = widget.maxSize.clamp(16.0, 2000.0);
    return AlertDialog(
      title: Text(widget.editing ? 'Editar texto' : 'Añadir texto'),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                key: const ValueKey('text-content'),
                controller: _text,
                autofocus: true,
                minLines: 2,
                maxLines: 5,
                textAlign: switch (_spec.align) {
                  TextAlignment.left => TextAlign.left,
                  TextAlignment.center => TextAlign.center,
                  TextAlignment.right => TextAlign.right,
                },
                style: TextStyle(
                  fontWeight: _spec.bold ? FontWeight.w700 : FontWeight.w400,
                ),
                decoration: const InputDecoration(
                  hintText: 'Escribe aquí tu texto',
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(child: Text('Tamaño', style: t.labelLarge)),
                  Text(
                    '${_spec.size.round()} px',
                    style: t.bodyMedium?.copyWith(color: AppColors.textMuted),
                  ),
                ],
              ),
              Slider(
                key: const ValueKey('text-size'),
                value: _spec.size.clamp(8.0, maxSize),
                min: 8,
                max: maxSize,
                onChanged: (v) =>
                    setState(() => _spec = _spec.copyWith(size: v)),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ColorSwatchButton(
                    tooltip: 'Color del texto',
                    color: _spec.color,
                    onChanged: (c) =>
                        setState(() => _spec = _spec.copyWith(color: c)),
                  ),
                  FilterChip(
                    label: const Text('Negrita'),
                    avatar: const Icon(Icons.format_bold, size: 18),
                    selected: _spec.bold,
                    onSelected: (b) =>
                        setState(() => _spec = _spec.copyWith(bold: b)),
                  ),
                  SegmentedButton<TextAlignment>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: TextAlignment.left,
                        icon: Icon(Icons.format_align_left),
                        tooltip: 'Alinear a la izquierda',
                      ),
                      ButtonSegment(
                        value: TextAlignment.center,
                        icon: Icon(Icons.format_align_center),
                        tooltip: 'Centrar',
                      ),
                      ButtonSegment(
                        value: TextAlignment.right,
                        icon: Icon(Icons.format_align_right),
                        tooltip: 'Alinear a la derecha',
                      ),
                    ],
                    selected: {_spec.align},
                    onSelectionChanged: (s) =>
                        setState(() => _spec = _spec.copyWith(align: s.first)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: _valid
              ? () =>
                    Navigator.pop(context, _spec.copyWith(content: _text.text))
              : null,
          child: Text(widget.editing ? 'Aplicar' : 'Añadir'),
        ),
      ],
    );
  }
}
