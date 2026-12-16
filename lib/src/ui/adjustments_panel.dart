import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../engine/engine.dart';
import 'app_scope.dart';
import 'curve_editor.dart';
import 'panel_widgets.dart';
import 'theme.dart';

/// HSL colour bands, in the engine's order.
const hslBands = [
  ('Rojos', Color(0xFFE5484D)),
  ('Naranjas', Color(0xFFF76B15)),
  ('Amarillos', Color(0xFFFFD60A)),
  ('Verdes', Color(0xFF46A758)),
  ('Aguamarinas', Color(0xFF12A594)),
  ('Azules', Color(0xFF3E63DD)),
  ('Morados', Color(0xFF8E4EC6)),
  ('Magentas', Color(0xFFD6409F)),
];

enum _Section { basic, curve, levels, hsl }

/// Which sections are open; shared by all layers and kept while the app runs.
final _open = <_Section>{_Section.basic, _Section.curve};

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
        return _LayerAdjustments(
          key: ValueKey(layer.id),
          layer: layer,
          revision: c.info?.revision ?? 0,
        );
      },
    );
  }
}

class _LayerAdjustments extends StatefulWidget {
  const _LayerAdjustments({
    super.key,
    required this.layer,
    required this.revision,
  });

  final LayerInfo layer;
  final int revision;

  @override
  State<_LayerAdjustments> createState() => _LayerAdjustmentsState();
}

class _LayerAdjustmentsState extends State<_LayerAdjustments> {
  /// Value shown while a drag is in progress, ahead of the engine.
  Adjustments? _draft;
  int _band = 0;
  Uint32List? _histogram;
  Timer? _histogramTimer;
  bool _histogramLoaded = false;

  Adjustments get _current => _draft ?? widget.layer.adjustments;

  @override
  void initState() {
    super.initState();
    if (_open.contains(_Section.levels)) _scheduleHistogram(Duration.zero);
  }

  @override
  void didUpdateWidget(_LayerAdjustments old) {
    super.didUpdateWidget(old);
    // Pixels may have changed (painting, retouch…): refresh once idle.
    if (old.revision != widget.revision && _open.contains(_Section.levels)) {
      _scheduleHistogram(const Duration(milliseconds: 350));
    }
  }

  @override
  void dispose() {
    _histogramTimer?.cancel();
    super.dispose();
  }

  void _scheduleHistogram(Duration delay) {
    _histogramTimer?.cancel();
    _histogramTimer = Timer(delay, () async {
      if (!mounted || _draft != null) return;
      final h = await AppScope.of(
        context,
      ).controller.histogram(widget.layer.id);
      if (!mounted) return;
      setState(() {
        _histogram = h;
        _histogramLoaded = true;
      });
    });
  }

  void _change(Adjustments a, {required bool commit}) {
    final c = AppScope.of(context).controller;
    setState(() => _draft = a);
    c.setAdjustments(widget.layer.id, a, commit: commit).then((_) {
      if (commit && mounted) setState(() => _draft = null);
    });
  }

  void _toggle(_Section s) {
    setState(() {
      if (!_open.remove(s)) _open.add(s);
    });
    if (s == _Section.levels && _open.contains(s) && !_histogramLoaded) {
      _scheduleHistogram(Duration.zero);
    }
  }

  Widget _slider({
    required String label,
    String? key,
    String? tooltip,
    required double value,
    required Adjustments Function(double v) apply,
  }) {
    final v = value.round();
    return LabeledSlider(
      key: ValueKey(key ?? label),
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
              tooltip: 'Restablecer todos los ajustes de esta capa',
              onPressed: a.isNeutral
                  ? null
                  : () => _change(AdjustmentsX.neutral, commit: true),
              icon: const Icon(Icons.restart_alt),
            ),
          ],
        ),
        _SectionCard(
          id: 'basic',
          title: 'Luz y color',
          open: _open.contains(_Section.basic),
          modified: !a.basicNeutral,
          onToggle: () => _toggle(_Section.basic),
          onReset: () => _change(
            _current.copyWith(brightness: 0, contrast: 0, saturation: 0),
            commit: true,
          ),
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
          ],
        ),
        _SectionCard(
          id: 'curve',
          title: 'Curva de tonos',
          open: _open.contains(_Section.curve),
          modified: a.curve.isNotEmpty,
          onToggle: () => _toggle(_Section.curve),
          onReset: () =>
              _change(_current.copyWith(curve: const []), commit: true),
          children: [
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
        _SectionCard(
          id: 'levels',
          title: 'Niveles',
          open: _open.contains(_Section.levels),
          modified: !a.levelsNeutral,
          onToggle: () => _toggle(_Section.levels),
          onReset: () => _change(
            _current.copyWith(levels: AdjustmentsX.neutralLevels),
            commit: true,
          ),
          children: _levels(a.levels, text),
        ),
        _SectionCard(
          id: 'hsl',
          title: 'Color por tonos (HSL)',
          open: _open.contains(_Section.hsl),
          modified: !a.hslNeutral,
          onToggle: () => _toggle(_Section.hsl),
          onReset: () =>
              _change(_current.copyWith(hsl: const []), commit: true),
          children: _hsl(a, text),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------- levels

  List<Widget> _levels(Levels l, TextTheme text) {
    Adjustments withLevels(Levels n) => _current.copyWith(levels: n);
    Levels cur() => _current.levels;
    // Gamma on a log scale so that 1 sits in the middle.
    final g = math.log(l.gamma.clamp(0.1, 10.0)) / math.ln10;
    return [
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(
          'Mueve negro y blanco hacia donde empieza el histograma para dar '
          'más contraste; medios aclara u oscurece los tonos intermedios.',
          style: text.bodySmall?.copyWith(color: AppColors.textMuted),
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: SizedBox(
          height: 72,
          child: _histogram == null
              ? Center(
                  child: Text(
                    _histogramLoaded
                        ? 'Histograma no disponible'
                        : 'Calculando…',
                    style: text.bodySmall?.copyWith(color: AppColors.textMuted),
                  ),
                )
              : CustomPaint(
                  key: const ValueKey('histogram'),
                  size: Size.infinite,
                  painter: _HistogramPainter(_histogram!, l),
                ),
        ),
      ),
      const SizedBox(height: 6),
      LabeledSlider(
        key: const ValueKey('levels-black'),
        label: 'Negro',
        tooltip: 'Los tonos más oscuros que esto pasan a negro puro.',
        valueText: '${(l.black * 255).round()}',
        value: l.black,
        min: 0,
        max: 1,
        resetValue: 0,
        onChanged: (v) => _change(
          withLevels(cur().copyWith(black: math.min(v, cur().white - 0.02))),
          commit: false,
        ),
        onChangeEnd: (v) => _change(
          withLevels(cur().copyWith(black: math.min(v, cur().white - 0.02))),
          commit: true,
        ),
      ),
      LabeledSlider(
        key: const ValueKey('levels-gamma'),
        label: 'Medios',
        tooltip: 'Más de 1 aclara los tonos medios; menos de 1 los oscurece.',
        valueText: l.gamma.toStringAsFixed(2),
        value: g,
        min: -1,
        max: 1,
        resetValue: 0,
        onChanged: (v) => _change(
          withLevels(cur().copyWith(gamma: _gammaOf(v))),
          commit: false,
        ),
        onChangeEnd: (v) => _change(
          withLevels(cur().copyWith(gamma: _gammaOf(v))),
          commit: true,
        ),
      ),
      LabeledSlider(
        key: const ValueKey('levels-white'),
        label: 'Blanco',
        tooltip: 'Los tonos más claros que esto pasan a blanco puro.',
        valueText: '${(l.white * 255).round()}',
        value: l.white,
        min: 0,
        max: 1,
        resetValue: 1,
        onChanged: (v) => _change(
          withLevels(cur().copyWith(white: math.max(v, cur().black + 0.02))),
          commit: false,
        ),
        onChangeEnd: (v) => _change(
          withLevels(cur().copyWith(white: math.max(v, cur().black + 0.02))),
          commit: true,
        ),
      ),
    ];
  }

  static double _gammaOf(double t) {
    final g = math.pow(10, t).toDouble();
    // Snap to 1 near the centre so it is easy to return to neutral.
    return (g - 1).abs() < 0.03 ? 1 : double.parse(g.toStringAsFixed(2));
  }

  // ------------------------------------------------------------------- HSL

  List<Widget> _hsl(Adjustments a, TextTheme text) {
    final shift = a.band(_band);
    final (name, _) = hslBands[_band];
    Adjustments apply(HslShift s) => _current.withBand(_band, s);
    HslShift cur() => _current.band(_band);
    return [
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(
          'Elige un color y cambia solo ese tono: por ejemplo, cielos más '
          'azules o piel más cálida.',
          style: text.bodySmall?.copyWith(color: AppColors.textMuted),
        ),
      ),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (var i = 0; i < hslBands.length; i++)
            _BandButton(
              key: ValueKey('band-$i'),
              name: hslBands[i].$1,
              color: hslBands[i].$2,
              selected: i == _band,
              modified: a.band(i) != AdjustmentsX.neutralHsl,
              onTap: () => setState(() => _band = i),
            ),
        ],
      ),
      const SizedBox(height: 10),
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 2),
        child: Text(name, style: text.labelLarge),
      ),
      _slider(
        label: 'Tono',
        key: 'hsl-hue',
        tooltip: 'Desplaza el color hacia sus vecinos.',
        value: shift.hue,
        apply: (v) => apply(cur().copyWith(hue: v)),
      ),
      _slider(
        label: 'Saturación',
        key: 'hsl-saturation',
        tooltip: 'Intensidad de este color.',
        value: shift.saturation,
        apply: (v) => apply(cur().copyWith(saturation: v)),
      ),
      _slider(
        label: 'Luminosidad',
        key: 'hsl-lightness',
        tooltip: 'Aclara u oscurece este color.',
        value: shift.lightness,
        apply: (v) => apply(cur().copyWith(lightness: v)),
      ),
    ];
  }
}

/// A collapsible group of controls with its own reset button.
class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.id,
    required this.title,
    required this.open,
    required this.modified,
    required this.onToggle,
    required this.onReset,
    required this.children,
  });

  final String id;
  final String title;
  final bool open;
  final bool modified;
  final VoidCallback onToggle;
  final VoidCallback onReset;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      decoration: BoxDecoration(
        color: AppColors.panelHigh.withValues(alpha: open ? 0.55 : 0.3),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: ValueKey('section-$id'),
            borderRadius: BorderRadius.circular(10),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 2, 2, 2),
              child: Row(
                children: [
                  AnimatedRotation(
                    turns: open ? 0.25 : 0,
                    duration: const Duration(milliseconds: 150),
                    child: const Icon(Icons.chevron_right, size: 20),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      title,
                      style: text.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (modified)
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(right: 4),
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.accent,
                      ),
                    ),
                  IconButton(
                    tooltip: 'Restablecer «$title»',
                    iconSize: 18,
                    visualDensity: VisualDensity.compact,
                    onPressed: modified ? onReset : null,
                    icon: const Icon(Icons.restart_alt),
                  ),
                ],
              ),
            ),
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
        ],
      ),
    );
  }
}

class _BandButton extends StatelessWidget {
  const _BandButton({
    super.key,
    required this.name,
    required this.color,
    required this.selected,
    required this.modified,
    required this.onTap,
  });

  final String name;
  final Color color;
  final bool selected;
  final bool modified;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: modified ? '$name (modificado)' : name,
      child: InkResponse(
        onTap: onTap,
        radius: 20,
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color,
            border: Border.all(
              color: selected ? Colors.white : Colors.transparent,
              width: 2.5,
            ),
          ),
          child: modified
              ? const Center(
                  child: Icon(Icons.circle, size: 8, color: Colors.white),
                )
              : null,
        ),
      ),
    );
  }
}

class _HistogramPainter extends CustomPainter {
  _HistogramPainter(this.bins, this.levels);

  final Uint32List bins;
  final Levels levels;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Offset.zero & size;
    canvas.drawRRect(
      RRect.fromRectAndRadius(r, const Radius.circular(6)),
      Paint()..color = const Color(0xFF111214),
    );
    if (bins.isEmpty) return;
    // Square root keeps small bins visible next to big peaks.
    var peak = 1.0;
    for (final b in bins) {
      peak = math.max(peak, math.sqrt(b.toDouble()));
    }
    final path = Path()..moveTo(0, size.height);
    for (var i = 0; i < bins.length; i++) {
      final x = i / (bins.length - 1) * size.width;
      final h = math.sqrt(bins[i].toDouble()) / peak * (size.height - 4);
      path.lineTo(x, size.height - h);
    }
    path
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = const Color(0xFF9DA3AE));

    // Clipped zones.
    final shade = Paint()..color = const Color(0x99000000);
    canvas.drawRect(
      Rect.fromLTRB(0, 0, levels.black * size.width, size.height),
      shade,
    );
    canvas.drawRect(
      Rect.fromLTRB(levels.white * size.width, 0, size.width, size.height),
      shade,
    );
    final line = Paint()
      ..color = AppColors.accent
      ..strokeWidth = 1.5;
    for (final x in [levels.black, levels.white]) {
      canvas.drawLine(
        Offset(x * size.width, 0),
        Offset(x * size.width, size.height),
        line,
      );
    }
  }

  @override
  bool shouldRepaint(_HistogramPainter old) =>
      old.bins != bins || old.levels != levels;
}
