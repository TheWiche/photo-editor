import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';

import 'theme.dart';

class AspectPreset {
  const AspectPreset(this.label, this.ratio, this.tooltip);

  final String label;

  /// width / height, null = free.
  final double? ratio;
  final String tooltip;
}

const aspectPresets = [
  AspectPreset('Libre', null, 'Recorte libre'),
  AspectPreset('1:1', 1, 'Cuadrado'),
  AspectPreset('4:5', 4 / 5, 'Vertical para redes sociales'),
  AspectPreset('16:9', 16 / 9, 'Panorámico'),
];

/// Crop rectangle in document pixels.
class CropController extends ChangeNotifier {
  CropController(this.docSize) : _rect = Offset.zero & docSize;

  Size docSize;
  Rect _rect;
  AspectPreset _preset = aspectPresets.first;

  Rect get rect => _rect;
  AspectPreset get preset => _preset;

  /// Minimum crop size in document pixels.
  double get minSide =>
      math.max(1, math.min(docSize.width, docSize.height) / 50);

  set rect(Rect r) {
    _rect = r;
    notifyListeners();
  }

  void setPreset(AspectPreset p) {
    _preset = p;
    final ratio = p.ratio;
    if (ratio == null) {
      notifyListeners();
      return;
    }
    // Largest rect with that ratio, centred on the current selection.
    var w = docSize.width;
    var h = w / ratio;
    if (h > docSize.height) {
      h = docSize.height;
      w = h * ratio;
    }
    final c = _rect.center;
    var left = (c.dx - w / 2).clamp(0.0, docSize.width - w);
    var top = (c.dy - h / 2).clamp(0.0, docSize.height - h);
    _rect = Rect.fromLTWH(left, top, w, h);
    notifyListeners();
  }

  void reset() {
    _rect = Offset.zero & docSize;
    _preset = aspectPresets.first;
    notifyListeners();
  }

  /// Integer crop in document pixels, clamped to the canvas.
  (int, int, int, int) get pixelRect {
    final x = _rect.left.round().clamp(0, docSize.width.toInt() - 1);
    final y = _rect.top.round().clamp(0, docSize.height.toInt() - 1);
    final w = _rect.width.round().clamp(1, docSize.width.toInt() - x);
    final h = _rect.height.round().clamp(1, docSize.height.toInt() - y);
    return (x, y, w, h);
  }

  bool get isFullImage {
    final (x, y, w, h) = pixelRect;
    return x == 0 &&
        y == 0 &&
        w == docSize.width.toInt() &&
        h == docSize.height.toInt();
  }
}

enum _Handle { topLeft, topRight, bottomLeft, bottomRight, move }

/// Draws the crop frame over the displayed image and lets the user edit it.
/// Must be sized exactly like the displayed image.
class CropOverlay extends StatefulWidget {
  const CropOverlay({super.key, required this.controller});

  final CropController controller;

  @override
  State<CropOverlay> createState() => _CropOverlayState();
}

class _CropOverlayState extends State<CropOverlay> {
  _Handle? _handle;
  Rect? _startRect;
  Offset? _startPos;

  static const _hit = 28.0;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final c = widget.controller;
        final scale = size.width / c.docSize.width;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          dragStartBehavior: DragStartBehavior.down,
          onPanDown: (d) => _start(d.localPosition, scale),
          onPanUpdate: (d) => _update(d.localPosition, scale),
          onPanEnd: (_) => _handle = null,
          child: ListenableBuilder(
            listenable: c,
            builder: (context, _) => CustomPaint(
              size: size,
              painter: _CropPainter(
                Rect.fromLTRB(
                  c.rect.left * scale,
                  c.rect.top * scale,
                  c.rect.right * scale,
                  c.rect.bottom * scale,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  void _start(Offset pos, double scale) {
    final r = widget.controller.rect;
    final s = Rect.fromLTRB(
      r.left * scale,
      r.top * scale,
      r.right * scale,
      r.bottom * scale,
    );
    final corners = {
      _Handle.topLeft: s.topLeft,
      _Handle.topRight: s.topRight,
      _Handle.bottomLeft: s.bottomLeft,
      _Handle.bottomRight: s.bottomRight,
    };
    _handle = null;
    var best = _hit;
    corners.forEach((h, p) {
      final d = (p - pos).distance;
      if (d < best) {
        best = d;
        _handle = h;
      }
    });
    if (_handle == null && s.inflate(4).contains(pos)) _handle = _Handle.move;
    _startRect = r;
    _startPos = pos;
  }

  void _update(Offset pos, double scale) {
    final h = _handle;
    final start = _startRect;
    final startPos = _startPos;
    if (h == null || start == null || startPos == null) return;
    final c = widget.controller;
    final doc = c.docSize;
    final delta = (pos - startPos) / scale;

    if (h == _Handle.move) {
      final left = (start.left + delta.dx).clamp(0.0, doc.width - start.width);
      final top = (start.top + delta.dy).clamp(0.0, doc.height - start.height);
      c.rect = Rect.fromLTWH(left, top, start.width, start.height);
      return;
    }

    // The corner opposite to the dragged one stays fixed.
    final anchor = switch (h) {
      _Handle.topLeft => start.bottomRight,
      _Handle.topRight => start.bottomLeft,
      _Handle.bottomLeft => start.topRight,
      _ => start.topLeft,
    };
    final dragged = switch (h) {
      _Handle.topLeft => start.topLeft,
      _Handle.topRight => start.topRight,
      _Handle.bottomLeft => start.bottomLeft,
      _ => start.bottomRight,
    };
    final sx = dragged.dx >= anchor.dx ? 1.0 : -1.0;
    final sy = dragged.dy >= anchor.dy ? 1.0 : -1.0;
    final target = dragged + delta;
    // Room available from the anchor towards the dragged side.
    final maxW = sx > 0 ? doc.width - anchor.dx : anchor.dx;
    final maxH = sy > 0 ? doc.height - anchor.dy : anchor.dy;
    final min = c.minSide;
    var w = ((target.dx - anchor.dx) * sx).clamp(min, maxW);
    var hgt = ((target.dy - anchor.dy) * sy).clamp(min, maxH);
    final ratio = c.preset.ratio;
    if (ratio != null) {
      // Follow the dominant axis, then fit inside the bounds.
      if (w / hgt > ratio) {
        hgt = w / ratio;
      } else {
        w = hgt * ratio;
      }
      if (w > maxW) {
        w = maxW;
        hgt = w / ratio;
      }
      if (hgt > maxH) {
        hgt = maxH;
        w = hgt * ratio;
      }
    }
    c.rect = Rect.fromPoints(anchor, anchor + Offset(w * sx, hgt * sy));
  }
}

class _CropPainter extends CustomPainter {
  _CropPainter(this.r);

  final Rect r;

  @override
  void paint(Canvas canvas, Size size) {
    final shade = Paint()..color = Colors.black.withValues(alpha: 0.55);
    final outer = Path()..addRect(Offset.zero & size);
    final inner = Path()..addRect(r);
    canvas.drawPath(
      Path.combine(PathOperation.difference, outer, inner),
      shade,
    );

    final thin = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..strokeWidth = 1;
    for (var i = 1; i < 3; i++) {
      final x = r.left + r.width * i / 3;
      final y = r.top + r.height * i / 3;
      canvas.drawLine(Offset(x, r.top), Offset(x, r.bottom), thin);
      canvas.drawLine(Offset(r.left, y), Offset(r.right, y), thin);
    }
    canvas.drawRect(
      r,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );

    final handle = Paint()
      ..color = Colors.white
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.square;
    const len = 16.0;
    final l = math.min(len, math.min(r.width, r.height) / 2);
    for (final (p, dx, dy) in [
      (r.topLeft, 1.0, 1.0),
      (r.topRight, -1.0, 1.0),
      (r.bottomLeft, 1.0, -1.0),
      (r.bottomRight, -1.0, -1.0),
    ]) {
      canvas.drawLine(p, p + Offset(l * dx, 0), handle);
      canvas.drawLine(p, p + Offset(0, l * dy), handle);
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) => old.r != r;
}

/// Aspect presets plus cancel / apply.
class CropBar extends StatelessWidget {
  const CropBar({
    super.key,
    required this.controller,
    required this.onCancel,
    required this.onApply,
  });

  final CropController controller;
  final VoidCallback onCancel;
  final VoidCallback onApply;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.panelHigh,
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.outline),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final (_, _, w, h) = controller.pixelRect;
            return Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final p in aspectPresets)
                  Tooltip(
                    message: p.tooltip,
                    child: ChoiceChip(
                      label: Text(p.label),
                      selected: controller.preset == p,
                      onSelected: (_) => controller.setPreset(p),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    '$w × $h px',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: AppColors.textMuted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                TextButton(onPressed: onCancel, child: const Text('Cancelar')),
                FilledButton.icon(
                  onPressed: onApply,
                  icon: const Icon(Icons.check, size: 18),
                  label: const Text('Aplicar recorte'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
