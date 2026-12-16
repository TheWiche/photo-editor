import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../engine/engine.dart';
import 'theme.dart';

const identityCurve = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)];

/// Interactive tone curve. Tap to add a point, drag to move it, double tap
/// (or right click) to remove it. Reports `commit: false` while dragging and
/// `commit: true` when the gesture ends.
class CurveEditor extends StatefulWidget {
  const CurveEditor({super.key, required this.points, required this.onChanged});

  /// Empty means identity.
  final List<CurvePoint> points;
  final void Function(List<CurvePoint> points, {required bool commit})
  onChanged;

  @override
  State<CurveEditor> createState() => _CurveEditorState();
}

class _CurveEditorState extends State<CurveEditor> {
  late List<CurvePoint> _points;
  int? _dragIndex;

  static const _pad = 10.0;
  static const _hit = 18.0;

  @override
  void initState() {
    super.initState();
    _points = _normalized(widget.points);
  }

  @override
  void didUpdateWidget(CurveEditor old) {
    super.didUpdateWidget(old);
    if (_dragIndex == null) _points = _normalized(widget.points);
  }

  List<CurvePoint> _normalized(List<CurvePoint> p) {
    if (p.length < 2) return List.of(identityCurve);
    final sorted = List.of(p)..sort((a, b) => a.x.compareTo(b.x));
    return sorted;
  }

  Rect _area(Size s) =>
      Rect.fromLTWH(_pad, _pad, s.width - 2 * _pad, s.height - 2 * _pad);

  Offset _toLocal(CurvePoint p, Rect a) =>
      Offset(a.left + p.x * a.width, a.bottom - p.y * a.height);

  CurvePoint _toCurve(Offset o, Rect a) => CurvePoint(
    x: ((o.dx - a.left) / a.width).clamp(0.0, 1.0),
    y: ((a.bottom - o.dy) / a.height).clamp(0.0, 1.0),
  );

  int? _nearest(Offset pos, Rect a) {
    int? best;
    var bestD = _hit;
    for (var i = 0; i < _points.length; i++) {
      final d = (_toLocal(_points[i], a) - pos).distance;
      if (d < bestD) {
        bestD = d;
        best = i;
      }
    }
    return best;
  }

  int _insert(CurvePoint p) {
    var i = _points.indexWhere((q) => q.x > p.x);
    if (i <= 0) i = _points.length - 1;
    // Avoid two points at the same x.
    if ((_points[i - 1].x - p.x).abs() < 0.02 ||
        (_points[i].x - p.x).abs() < 0.02) {
      return -1;
    }
    _points.insert(i, p);
    return i;
  }

  void _move(int i, CurvePoint p) {
    final last = _points.length - 1;
    double x;
    if (i == 0) {
      x = 0;
    } else if (i == last) {
      x = 1;
    } else {
      x = p.x.clamp(_points[i - 1].x + 0.01, _points[i + 1].x - 0.01);
    }
    _points[i] = CurvePoint(x: x, y: p.y);
  }

  void _emit({required bool commit}) {
    final isIdentity =
        _points.length == 2 &&
        _points[0] == identityCurve[0] &&
        _points[1] == identityCurve[1];
    widget.onChanged(
      isIdentity ? const [] : List.unmodifiable(_points),
      commit: commit,
    );
  }

  void _removeAt(Offset pos, Rect a) {
    final i = _nearest(pos, a);
    if (i == null || i == 0 || i == _points.length - 1) return;
    setState(() => _points.removeAt(i));
    _emit(commit: true);
  }

  // Pointer handling: tap adds, drag moves, double tap / right click removes.
  int? _pointer;
  Offset? _downPos;
  bool _moved = false;
  DateTime? _lastTapTime;
  Offset? _lastTapOnPoint;

  void _down(PointerDownEvent e, Rect a) {
    if (e.buttons & kSecondaryMouseButton != 0) {
      _removeAt(e.localPosition, a);
      return;
    }
    if (_pointer != null) return;
    _pointer = e.pointer;
    _downPos = e.localPosition;
    _moved = false;
    final i = _nearest(e.localPosition, a);
    if (i != null) setState(() => _dragIndex = i);
  }

  void _moveTo(PointerMoveEvent e, Rect a) {
    if (e.pointer != _pointer) return;
    final start = _downPos!;
    if (!_moved && (e.localPosition - start).distance < 3) return;
    _moved = true;
    var i = _dragIndex;
    if (i == null) {
      final inserted = _insert(_toCurve(start, a));
      if (inserted < 0) return;
      i = inserted;
    }
    final index = i;
    setState(() {
      _dragIndex = index;
      _move(index, _toCurve(e.localPosition, a));
    });
    _emit(commit: false);
  }

  void _up(PointerEvent e, Rect a, {bool cancelled = false}) {
    if (e.pointer != _pointer) return;
    final pos = e.localPosition;
    final wasDrag = _moved;
    final hitPoint = _dragIndex != null;
    setState(() => _dragIndex = null);
    _pointer = null;
    _downPos = null;
    _moved = false;
    if (wasDrag) {
      _emit(commit: true);
      return;
    }
    if (cancelled) return;
    final now = DateTime.now();
    final last = _lastTapTime;
    final lastPos = _lastTapOnPoint;
    if (hitPoint &&
        last != null &&
        lastPos != null &&
        now.difference(last) < const Duration(milliseconds: 400) &&
        (lastPos - pos).distance < _hit) {
      _lastTapTime = null;
      _lastTapOnPoint = null;
      _removeAt(pos, a);
      return;
    }
    _lastTapTime = now;
    _lastTapOnPoint = hitPoint ? pos : null;
    if (!hitPoint) {
      final inserted = _insert(_toCurve(pos, a));
      setState(() {});
      if (inserted >= 0) _emit(commit: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 1,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final a = _area(constraints.biggest);
          // The eager recognizer claims the pointer so that an enclosing
          // scroll view or sheet does not steal vertical drags.
          return RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              EagerGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
                    EagerGestureRecognizer.new,
                    (_) {},
                  ),
            },
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) => _down(e, a),
              onPointerMove: (e) => _moveTo(e, a),
              onPointerUp: (e) => _up(e, a),
              onPointerCancel: (e) => _up(e, a, cancelled: true),
              child: CustomPaint(
                painter: _CurvePainter(
                  points: _points,
                  area: a,
                  active: _dragIndex,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _CurvePainter extends CustomPainter {
  _CurvePainter({required this.points, required this.area, this.active});

  final List<CurvePoint> points;
  final Rect area;
  final int? active;

  @override
  void paint(Canvas canvas, Size size) {
    final a = area;
    canvas.drawRRect(
      RRect.fromRectAndRadius(a, const Radius.circular(4)),
      Paint()..color = AppColors.canvas,
    );
    // Tonal gradient along the bottom edge as a hint (shadows -> highlights).
    canvas.drawRect(
      Rect.fromLTWH(a.left, a.bottom - 4, a.width, 4),
      Paint()
        ..shader = const LinearGradient(
          colors: [Colors.black, Colors.white],
        ).createShader(a),
    );
    final grid = Paint()
      ..color = AppColors.outlineSoft
      ..strokeWidth = 1;
    for (var i = 1; i < 4; i++) {
      final x = a.left + a.width * i / 4;
      final y = a.top + a.height * i / 4;
      canvas.drawLine(Offset(x, a.top), Offset(x, a.bottom), grid);
      canvas.drawLine(Offset(a.left, y), Offset(a.right, y), grid);
    }
    canvas.drawLine(
      a.bottomLeft,
      a.topRight,
      Paint()
        ..color = AppColors.outline
        ..strokeWidth = 1,
    );

    final path = Path();
    const steps = 96;
    for (var s = 0; s <= steps; s++) {
      final x = s / steps;
      final y = evaluateCurve(points, x).clamp(0.0, 1.0);
      final o = Offset(a.left + x * a.width, a.bottom - y * a.height);
      s == 0 ? path.moveTo(o.dx, o.dy) : path.lineTo(o.dx, o.dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = AppColors.text
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );

    for (var i = 0; i < points.length; i++) {
      final o = Offset(
        a.left + points[i].x * a.width,
        a.bottom - points[i].y * a.height,
      );
      canvas.drawCircle(
        o,
        i == active ? 7 : 5,
        Paint()..color = i == active ? AppColors.accent : AppColors.canvas,
      );
      canvas.drawCircle(
        o,
        i == active ? 7 : 5,
        Paint()
          ..color = i == active ? AppColors.accent : AppColors.text
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(_CurvePainter old) => true;
}

/// Monotone cubic (Fritsch-Carlson) interpolation through sorted points.
double evaluateCurve(List<CurvePoint> pts, double x) {
  if (pts.length < 2) return x;
  if (x <= pts.first.x) return pts.first.y;
  if (x >= pts.last.x) return pts.last.y;
  final n = pts.length;
  final d = List<double>.generate(n - 1, (i) {
    final dx = pts[i + 1].x - pts[i].x;
    return dx == 0 ? 0 : (pts[i + 1].y - pts[i].y) / dx;
  });
  final m = List<double>.filled(n, 0);
  m[0] = d[0];
  m[n - 1] = d[n - 2];
  for (var i = 1; i < n - 1; i++) {
    m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2;
  }
  for (var i = 0; i < n - 1; i++) {
    if (d[i] == 0) {
      m[i] = 0;
      m[i + 1] = 0;
      continue;
    }
    final al = m[i] / d[i];
    final be = m[i + 1] / d[i];
    final h = al * al + be * be;
    if (h > 9) {
      final t = 3 / math.sqrt(h);
      m[i] = t * al * d[i];
      m[i + 1] = t * be * d[i];
    }
  }
  var k = 0;
  while (k < n - 2 && x > pts[k + 1].x) {
    k++;
  }
  final h = pts[k + 1].x - pts[k].x;
  final t = (x - pts[k].x) / h;
  final t2 = t * t;
  final t3 = t2 * t;
  return (2 * t3 - 3 * t2 + 1) * pts[k].y +
      (t3 - 2 * t2 + t) * h * m[k] +
      (-2 * t3 + 3 * t2) * pts[k + 1].y +
      (t3 - t2) * h * m[k + 1];
}
