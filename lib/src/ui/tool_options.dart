import 'package:flutter/material.dart' hide BlendMode;

import '../editor/editor_controller.dart';
import '../editor/tools.dart';
import '../engine/engine.dart';
import 'app_scope.dart';
import 'color_picker.dart';
import 'theme.dart';

/// Options and a one-line help for the current tool, above the canvas.
class ToolOptionsBar extends StatelessWidget {
  const ToolOptionsBar({
    super.key,
    required this.controller,
    required this.tools,
    required this.onAddText,
  });

  final EditorController controller;
  final ToolController tools;
  final VoidCallback onAddText;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final desktop = context.isDesktop;
    return ListenableBuilder(
      listenable: Listenable.merge([controller, tools]),
      builder: (context, _) {
        final tool = tools.tool;
        final info = toolInfo[tool]!;
        final options = _options(context, tool);
        return Material(
          color: AppColors.panel,
          child: Container(
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: AppColors.outlineSoft)),
            ),
            padding: const EdgeInsets.fromLTRB(12, 4, 8, 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 40,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        Icon(
                          toolIcons[tool],
                          size: 18,
                          color: AppColors.accent,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          info.label,
                          style: text.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (options.isNotEmpty) ...[
                          const SizedBox(width: 12),
                          const SizedBox(
                            height: 24,
                            child: VerticalDivider(width: 1),
                          ),
                          const SizedBox(width: 8),
                          ...options,
                        ],
                      ],
                    ),
                  ),
                ),
                Text(
                  desktop ? info.help : info.touchHelp,
                  key: const ValueKey('tool-help'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(color: AppColors.textMuted),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  List<Widget> _options(BuildContext context, Tool tool) {
    switch (tool) {
      case Tool.hand:
        return const [];
      case Tool.move:
        return _moveOptions(context);
      case Tool.select:
        return _selectOptions(context);
      case Tool.brush:
      case Tool.eraser:
        return _brushOptions(context, tool == Tool.eraser);
      case Tool.clone:
      case Tool.heal:
        return _sourceOptions(context);
      case Tool.blur:
        return _effectOptions(context);
      case Tool.magic:
        return _magicOptions(context);
      case Tool.smart:
        return _smartOptions(context);
      case Tool.depth:
        return _depthOptions(context);
      case Tool.text:
        return [
          FilledButton.tonalIcon(
            onPressed: onAddText,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Añadir texto'),
          ),
        ];
    }
  }

  List<Widget> _moveOptions(BuildContext context) {
    final layer = controller.activeLayer;
    final info = controller.info;
    if (layer == null || info == null) return const [];
    final text = Theme.of(context).textTheme;
    return [
      Text(
        '${layer.name} · ${(layer.scale * 100).round()} %',
        style: text.bodyMedium,
      ),
      const SizedBox(width: 8),
      TextButton.icon(
        onPressed: layer.scale == 1
            ? null
            : () => controller.setLayerScale(layer.id, 1, commit: true),
        icon: const Icon(Icons.aspect_ratio, size: 18),
        label: const Text('Tamaño original'),
      ),
      TextButton.icon(
        onPressed: () {
          final (_, _, w, h) = layer.bounds;
          controller.setLayerPosition(
            layer.id,
            ((info.width - w) / 2).round(),
            ((info.height - h) / 2).round(),
            commit: true,
          );
        },
        icon: const Icon(Icons.center_focus_strong_outlined, size: 18),
        label: const Text('Centrar'),
      ),
    ];
  }

  List<Widget> _selectOptions(BuildContext context) {
    final has = controller.hasSelection;
    final desktop = context.isDesktop;
    String k(String label, String shortcut) =>
        desktop ? '$label ($shortcut)' : label;
    Widget action(String tip, IconData icon, VoidCallback? f) =>
        IconButton(tooltip: tip, onPressed: f, icon: Icon(icon, size: 20));
    return [
      SegmentedButton<SelectShape>(
        showSelectedIcon: false,
        segments: [
          for (final s in SelectShape.values)
            ButtonSegment(
              value: s,
              icon: Icon(shapeIcons[s], size: 18),
              tooltip: shapeLabels[s],
            ),
        ],
        selected: {tools.shape},
        onSelectionChanged: (v) => tools.shape = v.first,
      ),
      const SizedBox(width: 8),
      SegmentedButton<SelectionMode>(
        showSelectedIcon: false,
        segments: [
          for (final m in SelectionMode.values)
            ButtonSegment(
              value: m,
              icon: Icon(modeIcons[m], size: 18),
              tooltip: modeLabels[m],
            ),
        ],
        selected: {tools.mode},
        onSelectionChanged: (v) => tools.mode = v.first,
      ),
      if (tools.shape == SelectShape.wand) ...[
        const SizedBox(width: 12),
        Tooltip(
          message: 'Cuánto pueden diferir los colores incluidos',
          child: Text('Tolerancia ${tools.tolerance}'),
        ),
        SizedBox(
          width: 120,
          child: Slider(
            key: const ValueKey('wand-tolerance'),
            value: tools.tolerance.toDouble(),
            min: 0,
            max: 255,
            onChanged: (v) => tools.tolerance = v.round(),
          ),
        ),
        Tooltip(
          message: 'Solo zonas conectadas con el punto elegido',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                key: const ValueKey('wand-contiguous'),
                value: tools.contiguous,
                onChanged: (v) => tools.contiguous = v ?? true,
              ),
              const Text('Contigua'),
            ],
          ),
        ),
      ],
      const SizedBox(width: 8),
      const SizedBox(height: 24, child: VerticalDivider(width: 1)),
      action(
        k('Seleccionar todo', 'Ctrl+A'),
        Icons.select_all,
        controller.selectAll,
      ),
      action(
        k('Invertir selección', 'Ctrl+Mayús+I'),
        Icons.flip_to_back,
        controller.invertSelection,
      ),
      action(
        'Difuminar borde…',
        Icons.blur_on,
        has ? () => showFeatherDialog(context, controller) : null,
      ),
      action(
        k('Quitar selección', 'Ctrl+D'),
        Icons.deselect,
        has ? controller.deselect : null,
      ),
      action(
        k('Borrar lo seleccionado', 'Supr'),
        Icons.delete_sweep_outlined,
        has ? controller.deleteSelection : null,
      ),
      action(
        k('Copiar a una capa nueva', 'Ctrl+J'),
        Icons.library_add_outlined,
        has ? controller.copySelectionToLayer : null,
      ),
    ];
  }

  Widget _slider(
    String label,
    String value,
    double v,
    double min,
    double max,
    ValueChanged<double> f,
    String key,
  ) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text('$label $value'),
      SizedBox(
        width: 110,
        child: Slider(
          key: ValueKey(key),
          value: v.clamp(min, max),
          min: min,
          max: max,
          onChanged: f,
        ),
      ),
    ],
  );

  Widget _sizeSlider() {
    final b = tools.currentBrush;
    return _slider(
      'Tamaño',
      '${b.size.round()} px',
      b.size,
      1,
      500,
      (v) => tools.currentBrush = b.copyWith(size: v),
      'brush-size',
    );
  }

  Widget _hardnessSlider() {
    final b = tools.currentBrush;
    return _slider(
      'Dureza',
      '${(b.hardness * 100).round()} %',
      b.hardness,
      0,
      1,
      (v) => tools.currentBrush = b.copyWith(hardness: v),
      'brush-hardness',
    );
  }

  Widget _opacitySlider() {
    final b = tools.currentBrush;
    return _slider(
      'Opacidad',
      '${(b.opacity * 100).round()} %',
      b.opacity,
      0.01,
      1,
      (v) => tools.currentBrush = b.copyWith(opacity: v),
      'brush-opacity',
    );
  }

  List<Widget> _sourceOptions(BuildContext context) {
    final hasSource = tools.source != null;
    return [
      FilterChip(
        key: const ValueKey('pick-source'),
        avatar: const Icon(Icons.my_location, size: 18),
        label: Text(tools.pickingSource ? 'Toca el origen…' : 'Fijar origen'),
        tooltip: context.isDesktop
            ? 'Elige de dónde copiar (también con Alt+clic)'
            : 'Elige de dónde copiar (también manteniendo pulsado)',
        selected: tools.pickingSource,
        onSelected: (v) => tools.pickingSource = v,
      ),
      const SizedBox(width: 8),
      Text(
        hasSource ? 'Origen fijado' : 'Sin origen',
        key: const ValueKey('source-status'),
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: hasSource ? AppColors.accent : AppColors.textMuted,
        ),
      ),
      const SizedBox(width: 12),
      _sizeSlider(),
      _hardnessSlider(),
      _opacitySlider(),
    ];
  }

  List<Widget> _effectOptions(BuildContext context) {
    return [
      SegmentedButton<RetouchEffect>(
        showSelectedIcon: false,
        segments: [
          for (final e in RetouchEffect.values)
            ButtonSegment(
              value: e,
              label: Text(effectLabels[e]!),
              icon: Icon(
                e == RetouchEffect.blur ? Icons.blur_on : Icons.grid_on,
                size: 18,
              ),
            ),
        ],
        selected: {tools.effect},
        onSelectionChanged: (v) => tools.effect = v.first,
      ),
      const SizedBox(width: 8),
      _slider(
        'Intensidad',
        '${(tools.strength * 100).round()} %',
        tools.strength,
        0.05,
        1,
        (v) => tools.strength = v,
        'effect-strength',
      ),
      _sizeSlider(),
      const SizedBox(width: 4),
      Tooltip(
        message: controller.hasSelection
            ? 'Aplica el efecto a toda la zona seleccionada'
            : 'Haz antes una selección (herramienta Selección)',
        child: OutlinedButton.icon(
          key: const ValueKey('effect-selection'),
          onPressed: controller.hasSelection
              ? () => controller.applyEffectToSelection(
                  tools.effect,
                  tools.strength,
                )
              : null,
          icon: const Icon(Icons.highlight_alt, size: 18),
          label: const Text('Aplicar a la selección'),
        ),
      ),
    ];
  }

  Widget _working(String key, String label) => Row(
    key: ValueKey(key),
    mainAxisSize: MainAxisSize.min,
    children: [
      const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      const SizedBox(width: 8),
      Text(label),
    ],
  );

  List<Widget> _smartOptions(BuildContext context) {
    final n = tools.smartPoints.length;
    final muted = Theme.of(
      context,
    ).textTheme.bodySmall?.copyWith(color: AppColors.textMuted);
    return [
      SegmentedButton<bool>(
        key: const ValueKey('smart-mode'),
        showSelectedIcon: false,
        segments: [
          const ButtonSegment(
            value: false,
            label: Text('Incluir'),
            icon: Icon(Icons.add_circle_outline, size: 18),
            tooltip: 'Los clics añaden partes del objeto',
          ),
          ButtonSegment(
            value: true,
            label: const Text('Quitar'),
            icon: const Icon(Icons.remove_circle_outline, size: 18),
            tooltip: context.isDesktop
                ? 'Los clics marcan lo que debe quedar fuera (o Mayús+clic)'
                : 'Los toques marcan lo que debe quedar fuera',
          ),
        ],
        selected: {tools.smartExclude},
        onSelectionChanged: (v) => tools.smartExclude = v.first,
      ),
      const SizedBox(width: 10),
      if (controller.smartSelecting)
        _working('smart-working', 'Buscando el objeto…')
      else
        Text(
          n == 0 ? 'Sin puntos' : (n == 1 ? '1 punto' : '$n puntos'),
          key: const ValueKey('smart-count'),
          style: muted,
        ),
      const SizedBox(width: 8),
      TextButton.icon(
        key: const ValueKey('smart-reset'),
        onPressed: n == 0 || controller.smartSelecting
            ? null
            : () {
                tools.clearSmartPoints();
                controller.deselect();
              },
        icon: const Icon(Icons.refresh, size: 18),
        label: const Text('Empezar de nuevo'),
      ),
    ];
  }

  List<Widget> _depthOptions(BuildContext context) {
    final actions = AppScope.of(context).actions;
    final preview = controller.depthPreviewActive;
    return [
      FilledButton.icon(
        key: const ValueKey('depth-apply'),
        onPressed: preview ? actions.depthApply : null,
        icon: const Icon(Icons.check, size: 18),
        label: const Text('Aplicar'),
      ),
      const SizedBox(width: 6),
      TextButton(
        key: const ValueKey('depth-cancel'),
        onPressed: preview ? controller.cancelDepthBlur : null,
        child: const Text('Cancelar'),
      ),
      const SizedBox(width: 10),
      Text('Intensidad ${(tools.depthStrength * 100).round()} %'),
      SizedBox(
        width: 120,
        child: Slider(
          key: const ValueKey('depth-strength'),
          value: tools.depthStrength,
          min: 0.05,
          max: 1,
          onChanged: (v) => tools.depthStrength = v,
          onChangeEnd: (_) => actions.depthPreview(),
        ),
      ),
      const SizedBox(width: 6),
      Tooltip(
        message: 'Añade una capa en grises: blanco = cerca, negro = lejos',
        child: OutlinedButton.icon(
          key: const ValueKey('depth-layer'),
          onPressed: actions.addDepthLayer,
          icon: const Icon(Icons.layers_outlined, size: 18),
          label: const Text('Mapa de profundidad'),
        ),
      ),
    ];
  }

  List<Widget> _magicOptions(BuildContext context) {
    final actions = AppScope.of(context).actions;
    final n = tools.magicStrokes.length;
    return [
      Text(
        n == 0 ? 'Sin marcar' : (n == 1 ? '1 trazo' : '$n trazos'),
        key: const ValueKey('magic-count'),
        style: Theme.of(
          context,
        ).textTheme.bodySmall?.copyWith(color: AppColors.textMuted),
      ),
      const SizedBox(width: 8),
      FilledButton.icon(
        key: const ValueKey('magic-apply'),
        onPressed: n == 0 ? null : actions.magicErase,
        icon: const Icon(Icons.auto_awesome, size: 18),
        label: const Text('Borrar'),
      ),
      const SizedBox(width: 6),
      TextButton(
        key: const ValueKey('magic-clear'),
        onPressed: n == 0 ? null : tools.clearMagicStrokes,
        child: const Text('Limpiar'),
      ),
      Tooltip(
        message: controller.hasSelection
            ? 'Borra con IA lo que está seleccionado'
            : 'Haz antes una selección (herramienta Selección)',
        child: TextButton.icon(
          key: const ValueKey('magic-selection'),
          onPressed: controller.hasSelection
              ? () => actions.magicErase(selectionOnly: true)
              : null,
          icon: const Icon(Icons.highlight_alt, size: 18),
          label: const Text('Borrar selección'),
        ),
      ),
      const SizedBox(width: 8),
      _sizeSlider(),
    ];
  }

  List<Widget> _brushOptions(BuildContext context, bool eraser) {
    final b = tools.currentBrush;
    return [
      _sizeSlider(),
      _hardnessSlider(),
      _opacitySlider(),
      if (!eraser)
        ColorSwatchButton(
          key: const ValueKey('brush-color'),
          tooltip: 'Color del pincel',
          color: b.color,
          onChanged: (c) => tools.brush = tools.brush.copyWith(color: c),
        ),
    ];
  }
}

Future<void> showFeatherDialog(
  BuildContext context,
  EditorController controller,
) async {
  var radius = 8.0;
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, setState) => AlertDialog(
        title: const Text('Difuminar el borde'),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Suaviza el borde de la selección para que los cambios se '
                'fundan con el resto de la imagen.',
              ),
              const SizedBox(height: 12),
              Text('Radio: ${radius.round()} px'),
              Slider(
                value: radius,
                min: 1,
                max: 100,
                onChanged: (v) => setState(() => radius = v),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Difuminar'),
          ),
        ],
      ),
    ),
  );
  if (ok == true) await controller.featherSelection(radius.roundToDouble());
}
