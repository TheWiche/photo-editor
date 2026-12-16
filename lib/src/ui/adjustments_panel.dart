import 'package:flutter/material.dart';

import '../engine/engine.dart';
import 'app_scope.dart';
import 'curve_editor.dart';
import 'panel_widgets.dart';
import 'theme.dart';

class AdjustmentsPanel extends StatelessWidget {
  const AdjustmentsPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final c = AppScope.of(context).controller;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final layer = c.activeLayer;
        if (layer == null) return const SizedBox.shrink();
        return _LayerAdjustments(key: ValueKey(layer.id), layer: layer);
      },
    );
  }
}

class _LayerAdjustments extends StatefulWidget {
  const _LayerAdjustments({super.key, required this.layer});

  final LayerInfo layer;

  @override
  State<_LayerAdjustments> createState() => _LayerAdjustmentsState();
}

class _LayerAdjustmentsState extends State<_LayerAdjustments> {
  /// Value shown while a drag is in progress, ahead of the engine.
  Adjustments? _draft;

  Adjustments get _current => _draft ?? widget.layer.adjustments;

  void _change(Adjustments a, {required bool commit}) {
    final c = AppScope.of(context).controller;
    setState(() => _draft = a);
    c.setAdjustments(widget.layer.id, a, commit: commit).then((_) {
      if (commit && mounted) setState(() => _draft = null);
    });
  }

  Widget _slider({
    required String label,
    required String tooltip,
    required double value,
    required Adjustments Function(double v) apply,
  }) {
    final v = value.round();
    return LabeledSlider(
      key: ValueKey(label),
      label: label,
      tooltip: tooltip,
      valueText: v > 0 ? '+$v' : '$v',
      value: value,
      min: -100,
      max: 100,
      resetValue: 0,
      onChanged: (x) => _change(apply(x), commit: false),
      onChangeEnd: (x) => _change(apply(x), commit: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final a = _current;
    final text = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        PanelHeader(
          title: 'Ajustes',
          subtitle: 'Capa: ${widget.layer.name}',
          trailing: [
            IconButton(
              tooltip: 'Restablecer ajustes de esta capa',
              onPressed: a.isNeutral
                  ? null
                  : () => _change(AdjustmentsX.neutral, commit: true),
              icon: const Icon(Icons.restart_alt),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _slider(
                label: 'Brillo',
                tooltip: 'Aclara u oscurece la capa. Doble clic para volver a 0.',
                value: a.brightness,
                apply: (v) => _current.copyWith(brightness: v),
              ),
              _slider(
                label: 'Contraste',
                tooltip: 'Diferencia entre zonas claras y oscuras.',
                value: a.contrast,
                apply: (v) => _current.copyWith(contrast: v),
              ),
              _slider(
                label: 'Saturación',
                tooltip: 'Intensidad del color. −100 deja la capa en grises.',
                value: a.saturation,
                apply: (v) => _current.copyWith(saturation: v),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: Text(
                        'Curva de tonos',
                        style: text.bodyMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: a.curve.isEmpty
                        ? null
                        : () => _change(
                            _current.copyWith(curve: const []),
                            commit: true,
                          ),
                    child: const Text('Restablecer'),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 6),
                child: Text(
                  context.isDesktop
                      ? 'Clic para añadir un punto, arrástralo para ajustar. '
                            'Doble clic o clic derecho lo quita.'
                      : 'Toca para añadir un punto y arrástralo para ajustar. '
                            'Doble toque lo quita.',
                  style: text.bodySmall?.copyWith(color: AppColors.textMuted),
                ),
              ),
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 320),
                  child: CurveEditor(
                    key: const ValueKey('curve'),
                    points: a.curve,
                    onChanged: (pts, {required commit}) =>
                        _change(_current.copyWith(curve: pts), commit: commit),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
