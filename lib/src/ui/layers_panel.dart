import 'package:flutter/material.dart' hide BlendMode;

import '../editor/editor_controller.dart';
import '../engine/engine.dart';
import 'app_scope.dart';
import 'panel_widgets.dart';
import 'text_dialog.dart';
import 'theme.dart';

const blendLabels = {
  BlendMode.normal: 'Normal',
  BlendMode.multiply: 'Multiplicar',
  BlendMode.screen: 'Trama',
  BlendMode.overlay: 'Superponer',
  BlendMode.darken: 'Oscurecer',
  BlendMode.lighten: 'Aclarar',
};

class LayersPanel extends StatelessWidget {
  const LayersPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final c = scope.controller;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final info = c.info;
        if (info == null) return const SizedBox.shrink();
        final active = c.activeLayer;
        final layers = info.layers.reversed.toList(); // top first
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PanelHeader(
              title: 'Capas',
              trailing: [
                IconButton(
                  tooltip: 'Añadir imagen como capa',
                  onPressed: scope.actions.addLayerFromFile,
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                ),
                IconButton(
                  tooltip: 'Nueva capa vacía (para pintar)',
                  onPressed: c.addEmptyLayer,
                  icon: const Icon(Icons.note_add_outlined),
                ),
                IconButton(
                  tooltip: 'Añadir texto',
                  onPressed: () => addTextFlow(context, c, scope.tools),
                  icon: const Icon(Icons.title),
                ),
                IconButton(
                  tooltip: 'Duplicar capa',
                  onPressed: active == null
                      ? null
                      : () => c.duplicateLayer(active.id),
                  icon: const Icon(Icons.copy_all_outlined),
                ),
                IconButton(
                  tooltip: info.layers.length < 2
                      ? 'No se puede eliminar la única capa'
                      : 'Eliminar capa',
                  onPressed: active == null || info.layers.length < 2
                      ? null
                      : () => c.removeLayer(active.id),
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            Expanded(
              child: ReorderableListView.builder(
                buildDefaultDragHandles: false,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                itemCount: layers.length,
                onReorderItem: (oldIndex, newIndex) {
                  if (newIndex == oldIndex) return;
                  final n = layers.length;
                  c.moveLayer(layers[oldIndex].id, n - 1 - newIndex);
                },
                itemBuilder: (context, i) {
                  final l = layers[i];
                  return _LayerTile(
                    key: ValueKey(l.id),
                    index: i,
                    layer: l,
                    selected: l.id == info.activeLayer,
                    controller: c,
                  );
                },
              ),
            ),
            if (active != null) ...[
              const Divider(),
              _LayerProperties(key: ValueKey(active.id), layer: active),
            ],
          ],
        );
      },
    );
  }
}

class _LayerTile extends StatelessWidget {
  const _LayerTile({
    super.key,
    required this.index,
    required this.layer,
    required this.selected,
    required this.controller,
  });

  final int index;
  final LayerInfo layer;
  final bool selected;
  final EditorController controller;

  @override
  Widget build(BuildContext context) {
    final muted = !layer.visible;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: selected ? const Color(0xFF23314D) : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
            color: selected ? const Color(0xFF3B5388) : Colors.transparent,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => controller.setActive(layer.id),
          child: SizedBox(
            height: 44,
            child: Row(
              children: [
                IconButton(
                  tooltip: layer.visible ? 'Ocultar capa' : 'Mostrar capa',
                  iconSize: 18,
                  onPressed: () =>
                      controller.setVisible(layer.id, !layer.visible),
                  icon: Icon(
                    layer.visible
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    color: muted ? AppColors.textMuted : AppColors.text,
                  ),
                ),
                if (layer.isText)
                  const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: Icon(
                      Icons.title,
                      size: 16,
                      color: AppColors.textMuted,
                    ),
                  ),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        layer.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: muted ? AppColors.textMuted : AppColors.text,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                      if (layer.opacity < 1 ||
                          layer.blend != BlendMode.normal ||
                          !layer.adjustments.isNeutral)
                        Text(
                          [
                            if (layer.blend != BlendMode.normal)
                              blendLabels[layer.blend],
                            if (layer.opacity < 1)
                              '${(layer.opacity * 100).round()} %',
                            if (!layer.adjustments.isNeutral) 'con ajustes',
                          ].join(' · '),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: AppColors.textMuted),
                        ),
                    ],
                  ),
                ),
                Tooltip(
                  message: 'Arrastra para cambiar el orden',
                  child: ReorderableDragStartListener(
                    index: index,
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: Icon(
                        Icons.drag_indicator,
                        size: 18,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LayerProperties extends StatefulWidget {
  const _LayerProperties({super.key, required this.layer});

  final LayerInfo layer;

  @override
  State<_LayerProperties> createState() => _LayerPropertiesState();
}

class _LayerPropertiesState extends State<_LayerProperties> {
  double? _dragOpacity;

  @override
  Widget build(BuildContext context) {
    final c = AppScope.of(context).controller;
    final layer = widget.layer;
    final opacity = _dragOpacity ?? layer.opacity;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (layer.isText)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: OutlinedButton.icon(
                onPressed: () => editTextLayer(context, c, layer),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('Editar texto'),
              ),
            ),
          LabeledSlider(
            key: const ValueKey('opacity'),
            label: 'Opacidad',
            valueText: '${(opacity * 100).round()} %',
            value: opacity,
            min: 0,
            max: 1,
            onChanged: (v) {
              setState(() => _dragOpacity = v);
              c.setOpacity(layer.id, v, commit: false);
            },
            onChangeEnd: (v) async {
              await c.setOpacity(layer.id, v, commit: true);
              if (mounted) setState(() => _dragOpacity = null);
            },
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Fusión',
                  style: Theme.of(context).textTheme.bodyMedium,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Tooltip(
                message: 'Cómo se mezcla esta capa con las de debajo',
                child: DropdownButton<BlendMode>(
                  key: const ValueKey('blend'),
                  value: layer.blend,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  borderRadius: BorderRadius.circular(8),
                  dropdownColor: AppColors.panelHigh,
                  items: [
                    for (final e in blendLabels.entries)
                      DropdownMenuItem(value: e.key, child: Text(e.value)),
                  ],
                  onChanged: (b) {
                    if (b != null && b != layer.blend) c.setBlend(layer.id, b);
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
