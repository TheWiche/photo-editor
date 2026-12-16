import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../editor/editor_controller.dart';
import '../editor/tools.dart';
import '../engine/engine.dart'
    show BrushSettings, DocPoint, DocRect, LayerInfo, LayerInfoX, SelectionMode;
import 'app_scope.dart';
import 'crop.dart';
import 'theme.dart';

/// Called by the text tool with the text layer under the pointer (or null to
/// add a new one) and the document position.
typedef TextRequest = void Function(LayerInfo? layer, DocPoint at);

/// Called by the smart selection tool; [exclude] marks what must stay out.
typedef SmartTap = void Function(DocPoint at, {required bool exclude});

enum _Mode { none, pan, pinch, layerPinch, tool }

/// An in-progress tool gesture, in document coordinates.
class _ToolDrag {
  _ToolDrag(this.tool, this.start, {this.layer, this.handle, this.mode});

  final Tool tool;
  final Offset start;
  final LayerInfo? layer;

  /// Corner being dragged by the move tool (0 = top-left, clockwise).
  final int? handle;
  final SelectionMode? mode;
  final points = <Offset>[];
  bool moved = false;
  Offset current = Offset.zero;

  /// Live layer placement while moving / scaling: (x, y, scale).
  (double, double, double)? live;
}

/// A finished brush stroke kept on screen until the engine's preview shows it.
class _PendingStroke {
  _PendingStroke(this.points, this.brush, this.tool);

  final List<Offset> points;
  final BrushSettings brush;
  final Tool tool;
  int? clearAfterSerial;
}

/// The canvas: preview, checkerboard, selection overlay and tools.
///
/// Navigation always works: wheel / trackpad zoom, middle button or
/// Space + drag to pan, two fingers to pan and pinch on touch screens.
class CanvasView extends StatefulWidget {
  const CanvasView({
    super.key,
    required this.controller,
    required this.tools,
    this.crop,
    this.onTextRequest,
    this.onSmartTap,
    this.onDepthFocus,
  });

  final EditorController controller;
  final ToolController tools;

  /// When set, the crop frame is shown and navigation is locked.
  final CropController? crop;
  final TextRequest? onTextRequest;
  final SmartTap? onSmartTap;

  /// Called by the depth blur tool with the point that stays in focus.
  final ValueChanged<DocPoint>? onDepthFocus;

  @override
  State<CanvasView> createState() => _CanvasViewState();
}

class _CanvasViewState extends State<CanvasView> {
  double _zoom = 1;
  Offset _pan = Offset.zero;
  Size _viewport = Size.zero;
  double _bottomInset = 0;

  final _pointers = <int, Offset>{};
  _Mode _mode = _Mode.none;
  int? _toolPointer;
  _ToolDrag? _drag;
  _PendingStroke? _pending;
  Offset? _hover;

  /// Touch: long press with the clone / healing brush chooses the source.
  Timer? _longPress;

  // Pinch state.
  double _pinchDist0 = 1;
  Offset _pinchFocal0 = Offset.zero;
  double _pinchZoom0 = 1;
  Offset _pinchPan0 = Offset.zero;
  double _pinchLayerScale0 = 1;
  LayerInfo? _pinchLayer;

  static const _pad = 20.0;
  static const _handleHit = 16.0;

  EditorController get _c => widget.controller;
  ToolController get _tools => widget.tools;

  @override
  void didUpdateWidget(CanvasView old) {
    super.didUpdateWidget(old);
    if (widget.crop != null && old.crop == null) fitToScreen();
  }

  // ------------------------------------------------------------- geometry

  Size get _doc {
    final info = _c.info;
    if (info == null || info.width == 0 || info.height == 0) {
      return const Size(1, 1);
    }
    return Size(info.width.toDouble(), info.height.toDouble());
  }

  double get _fitScale {
    final d = _doc;
    final w = math.max(1.0, _viewport.width - _pad * 2);
    final h = math.max(1.0, _viewport.height - _bottomInset - _pad * 2);
    return math.min(w / d.width, h / d.height);
  }

  double _kFor(double zoom) => _fitScale * zoom;
  double get _k => _kFor(_zoom);

  Offset get _center =>
      Offset(_viewport.width / 2, (_viewport.height - _bottomInset) / 2);

  Offset get _docCenter => Offset(_doc.width / 2, _doc.height / 2);

  Offset _toScreen(Offset d) => _center + _pan + (d - _docCenter) * _k;

  Offset _toDocWith(Offset s, double zoom, Offset pan) =>
      (s - _center - pan) / _kFor(zoom) + _docCenter;

  Offset _toDoc(Offset s) => _toDocWith(s, _zoom, _pan);

  Rect get _docScreenRect => Rect.fromPoints(
    _toScreen(Offset.zero),
    _toScreen(_doc.bottomRight(Offset.zero)),
  );

  Rect _layerScreenRect(double x, double y, double w, double h) =>
      Rect.fromPoints(_toScreen(Offset(x, y)), _toScreen(Offset(x + w, y + h)));

  void fitToScreen() => setState(() {
    _zoom = 1;
    _pan = Offset.zero;
  });

  /// Zooms keeping the document point under [focal] in place.
  void _zoomAt(Offset focal, double zoom) {
    final z = zoom.clamp(0.05, 64.0);
    final d = _toDoc(focal);
    setState(() {
      _zoom = z;
      _pan = focal - _center - (d - _docCenter) * _kFor(z);
    });
  }

  double _zoomPercent() => _k * 100;

  // -------------------------------------------------------------- pointers

  bool get _spaceDown => HardwareKeyboard.instance.logicalKeysPressed.contains(
    LogicalKeyboardKey.space,
  );

  void _onDown(PointerDownEvent e) {
    if (widget.crop != null || _c.info == null) return;
    _pointers[e.pointer] = e.localPosition;
    final tool = _tools.tool;
    if (e.kind == PointerDeviceKind.mouse) {
      final primary = e.buttons & kPrimaryMouseButton != 0;
      final middle = e.buttons & kMiddleMouseButton != 0;
      if (middle || (primary && (_spaceDown || tool == Tool.hand))) {
        setState(() => _mode = _Mode.pan);
      } else if (primary && _mode == _Mode.none) {
        if (tool.needsSource &&
            (HardwareKeyboard.instance.isAltPressed || _tools.pickingSource)) {
          _setSource(e.localPosition);
          return;
        }
        _startTool(e);
      }
      return;
    }
    if (_pointers.length == 1) {
      if (tool == Tool.hand) {
        _mode = _Mode.pan;
      } else if (tool.needsSource && _tools.pickingSource) {
        _setSource(e.localPosition);
      } else {
        _startTool(e);
        if (tool.needsSource && _drag != null) {
          _longPress = Timer(const Duration(milliseconds: 500), () {
            final drag = _drag;
            if (!mounted || drag == null || drag.moved) return;
            _setSource(_toScreen(drag.start));
            setState(() {
              _drag = null;
              _toolPointer = null;
              _mode = _Mode.none;
            });
          });
        }
      }
    } else if (_pointers.length == 2) {
      _longPress?.cancel();
      _cancelTool();
      _startPinch();
    }
  }

  void _setSource(Offset screen) {
    final d = _toDoc(screen);
    if (d.dx < 0 || d.dy < 0 || d.dx > _doc.width || d.dy > _doc.height) {
      return;
    }
    _tools.setSource(d);
    _c.notify('Origen fijado. Ahora pinta donde quieras copiarlo.');
  }

  @override
  void dispose() {
    _longPress?.cancel();
    super.dispose();
  }

  void _onMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.localPosition;
    switch (_mode) {
      case _Mode.pan:
        setState(() => _pan += e.delta);
      case _Mode.pinch:
      case _Mode.layerPinch:
        _updatePinch();
      case _Mode.tool:
        if (e.pointer == _toolPointer) _updateTool(e.localPosition);
      case _Mode.none:
        break;
    }
  }

  void _onUp(PointerEvent e, {bool cancelled = false}) {
    if (!_pointers.containsKey(e.pointer)) return;
    _longPress?.cancel();
    _pointers.remove(e.pointer);
    switch (_mode) {
      case _Mode.tool:
        if (e.pointer == _toolPointer) {
          cancelled ? _cancelTool() : _endTool();
          _mode = _Mode.none;
        }
      case _Mode.pinch:
      case _Mode.layerPinch:
        if (_pointers.length < 2) _endPinch();
      case _Mode.pan:
      case _Mode.none:
        break;
    }
    if (_pointers.isEmpty) setState(() => _mode = _Mode.none);
  }

  void _onSignal(PointerSignalEvent e) {
    if (widget.crop != null) return;
    if (e is PointerScrollEvent) {
      GestureBinding.instance.pointerSignalResolver.register(e, (event) {
        final s = event as PointerScrollEvent;
        _zoomAt(s.localPosition, _zoom * math.exp(-s.scrollDelta.dy / 400));
      });
    }
  }

  void _onPanZoomStart(PointerPanZoomStartEvent e) {
    if (widget.crop != null) return;
    _pinchFocal0 = e.localPosition;
    _pinchZoom0 = _zoom;
    _pinchPan0 = _pan;
  }

  void _onPanZoomUpdate(PointerPanZoomUpdateEvent e) {
    if (widget.crop != null) return;
    final d = _toDocWith(_pinchFocal0, _pinchZoom0, _pinchPan0);
    final z = (_pinchZoom0 * e.scale).clamp(0.05, 64.0);
    final focal = _pinchFocal0 + e.pan;
    setState(() {
      _zoom = z;
      _pan = focal - _center - (d - _docCenter) * _kFor(z);
    });
  }

  // ------------------------------------------------------------------ pinch

  (Offset, double) _twoFingers() {
    final p = _pointers.values.take(2).toList();
    return ((p[0] + p[1]) / 2, math.max(1, (p[0] - p[1]).distance));
  }

  void _startPinch() {
    final (focal, dist) = _twoFingers();
    _pinchFocal0 = focal;
    _pinchDist0 = dist;
    _pinchZoom0 = _zoom;
    _pinchPan0 = _pan;
    final layer = _c.activeLayer;
    if (_tools.tool == Tool.move && layer != null) {
      final (x, y, w, h) = layer.bounds;
      if (_layerScreenRect(x, y, w, h).inflate(24).contains(focal)) {
        _pinchLayer = layer;
        _pinchLayerScale0 = layer.scale;
        setState(() => _mode = _Mode.layerPinch);
        return;
      }
    }
    setState(() => _mode = _Mode.pinch);
  }

  void _updatePinch() {
    if (_pointers.length < 2) return;
    final (focal, dist) = _twoFingers();
    final ratio = dist / _pinchDist0;
    if (_mode == _Mode.layerPinch) {
      final layer = _pinchLayer!;
      final s = (_pinchLayerScale0 * ratio).clamp(0.05, 20.0);
      final drag = _drag ??= _ToolDrag(Tool.move, Offset.zero, layer: layer);
      final (x0, y0, w0, h0) = layer.bounds;
      final cx = x0 + w0 / 2, cy = y0 + h0 / 2;
      drag.live = (cx - layer.width * s / 2, cy - layer.height * s / 2, s);
      drag.moved = true;
      setState(() {});
      _c.setLayerScale(layer.id, s, commit: false);
      return;
    }
    final d = _toDocWith(_pinchFocal0, _pinchZoom0, _pinchPan0);
    final z = (_pinchZoom0 * ratio).clamp(0.05, 64.0);
    setState(() {
      _zoom = z;
      _pan = focal - _center - (d - _docCenter) * _kFor(z);
    });
  }

  void _endPinch() {
    if (_mode == _Mode.layerPinch) {
      final layer = _pinchLayer;
      final live = _drag?.live;
      if (layer != null && live != null) {
        _c.setLayerScale(layer.id, live.$3, commit: true);
      }
      _drag = null;
      _pinchLayer = null;
    }
    // Remaining fingers do nothing until all are lifted.
    setState(() => _mode = _Mode.none);
  }

  // ------------------------------------------------------------------ tools

  SelectionMode _modeWithModifiers() {
    final keys = HardwareKeyboard.instance;
    final shift = keys.isShiftPressed;
    final alt = keys.isAltPressed;
    if (shift && alt) return SelectionMode.intersect;
    if (shift) return SelectionMode.add;
    if (alt) return SelectionMode.subtract;
    return _tools.mode;
  }

  void _startTool(PointerDownEvent e) {
    final doc = _toDoc(e.localPosition);
    final tool = _tools.tool;
    _ToolDrag? drag;
    switch (tool) {
      case Tool.hand:
        return;
      case Tool.smart:
      case Tool.depth:
        drag = _ToolDrag(tool, doc);
      case Tool.move:
        final layer = _c.activeLayer;
        if (layer == null) return;
        final (x, y, w, h) = layer.bounds;
        final r = _layerScreenRect(x, y, w, h);
        final corners = [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft];
        int? handle;
        var best = _handleHit;
        for (var i = 0; i < 4; i++) {
          final d = (corners[i] - e.localPosition).distance;
          if (d < best) {
            best = d;
            handle = i;
          }
        }
        drag = _ToolDrag(tool, doc, layer: layer, handle: handle);
      case Tool.select:
        drag = _ToolDrag(tool, doc, mode: _modeWithModifiers());
        drag.points.add(doc);
      case Tool.brush:
      case Tool.eraser:
      case Tool.clone:
      case Tool.heal:
      case Tool.blur:
      case Tool.magic:
        final layer = _c.activeLayer;
        if (layer != null && layer.isText) {
          _c.notify(
            tool == Tool.brush || tool == Tool.eraser
                ? 'No se puede pintar sobre una capa de texto. Selecciona una '
                      'capa de imagen o añade una capa vacía.'
                : 'Esta herramienta solo funciona sobre capas de imagen. '
                      'Selecciona una en «Capas».',
            isError: true,
          );
          return;
        }
        if (tool.needsSource && _tools.source == null) {
          _c.notify(
            context.isDesktop
                ? 'Primero elige el origen: Alt+clic sobre la zona que '
                      'quieres copiar.'
                : 'Primero elige el origen: mantén pulsado sobre la zona que '
                      'quieres copiar o usa «Fijar origen».',
            isError: true,
          );
          return;
        }
        drag = _ToolDrag(tool, doc);
        drag.points.add(doc);
      case Tool.text:
        drag = _ToolDrag(tool, doc);
    }
    drag.current = doc;
    _toolPointer = e.pointer;
    setState(() {
      _drag = drag;
      _mode = _Mode.tool;
    });
  }

  void _updateTool(Offset screen) {
    final drag = _drag;
    if (drag == null) return;
    final doc = _toDoc(screen);
    if (!drag.moved && (doc - drag.start).distance * _k < 3) return;
    drag.moved = true;
    _longPress?.cancel();
    drag.current = doc;
    switch (drag.tool) {
      case Tool.move:
        final layer = drag.layer!;
        final (x0, y0, w0, h0) = layer.bounds;
        final handle = drag.handle;
        if (handle == null) {
          final delta = doc - drag.start;
          final x = (x0 + delta.dx).roundToDouble();
          final y = (y0 + delta.dy).roundToDouble();
          drag.live = (x, y, layer.scale);
          _c.setLayerPosition(layer.id, x.toInt(), y.toInt(), commit: false);
        } else {
          final c = Offset(x0 + w0 / 2, y0 + h0 / 2);
          final d0 = math.max(1.0, (drag.start - c).distance);
          final s = (layer.scale * (doc - c).distance / d0).clamp(0.05, 20.0);
          drag.live = (
            c.dx - layer.width * s / 2,
            c.dy - layer.height * s / 2,
            s,
          );
          _c.setLayerScale(layer.id, s, commit: false);
        }
      case Tool.select:
        if (_tools.shape == SelectShape.lasso) {
          if ((doc - drag.points.last).distance * _k >= 2) drag.points.add(doc);
        }
      case Tool.brush:
      case Tool.eraser:
      case Tool.clone:
      case Tool.heal:
      case Tool.blur:
      case Tool.magic:
        final size = _tools.currentBrush.size;
        final step = math.max(0.5, math.min(size * 0.08, 4 / _k));
        if ((doc - drag.points.last).distance >= step) drag.points.add(doc);
      case Tool.hand:
      case Tool.text:
      case Tool.smart:
      case Tool.depth:
        break;
    }
    setState(() {});
  }

  void _cancelTool() {
    final drag = _drag;
    if (drag != null && drag.tool == Tool.move && drag.moved) {
      // Keep what the user already sees.
      _commitMove(drag);
    }
    setState(() {
      _drag = null;
      _toolPointer = null;
      if (_mode == _Mode.tool) _mode = _Mode.none;
    });
  }

  void _commitMove(_ToolDrag drag) {
    final live = drag.live;
    final layer = drag.layer;
    if (live == null || layer == null) return;
    if (drag.handle == null) {
      _c.setLayerPosition(
        layer.id,
        live.$1.toInt(),
        live.$2.toInt(),
        commit: true,
      );
    } else {
      _c.setLayerScale(layer.id, live.$3, commit: true);
    }
  }

  DocRect _rectFrom(Offset a, Offset b) {
    final d = _doc;
    final l = math.min(a.dx, b.dx).clamp(0.0, d.width);
    final t = math.min(a.dy, b.dy).clamp(0.0, d.height);
    final r = math.max(a.dx, b.dx).clamp(0.0, d.width);
    final btm = math.max(a.dy, b.dy).clamp(0.0, d.height);
    return DocRect(
      x: l.round(),
      y: t.round(),
      width: (r - l).round(),
      height: (btm - t).round(),
    );
  }

  void _endTool() {
    final drag = _drag;
    _drag = null;
    _toolPointer = null;
    if (drag == null) return;
    switch (drag.tool) {
      case Tool.move:
        if (drag.moved) _commitMove(drag);
      case Tool.select:
        _endSelect(drag);
      case Tool.brush:
      case Tool.eraser:
      case Tool.clone:
      case Tool.heal:
      case Tool.blur:
        _endStroke(drag);
      case Tool.magic:
        _tools.addMagicStroke(
          MagicStroke(List.of(drag.points), _tools.currentBrush.size),
        );
      case Tool.text:
        if (!drag.moved) _textAt(drag.start);
      case Tool.smart:
        if (!drag.moved && _inDoc(drag.start)) {
          widget.onSmartTap?.call(
            DocPoint(x: drag.start.dx, y: drag.start.dy),
            exclude:
                HardwareKeyboard.instance.isShiftPressed || _tools.smartExclude,
          );
        }
      case Tool.depth:
        if (!drag.moved && _inDoc(drag.start)) {
          widget.onDepthFocus?.call(
            DocPoint(x: drag.start.dx, y: drag.start.dy),
          );
        }
      case Tool.hand:
        break;
    }
    setState(() {});
  }

  bool _inDoc(Offset p) =>
      p.dx >= 0 && p.dy >= 0 && p.dx < _doc.width && p.dy < _doc.height;

  void _endSelect(_ToolDrag drag) {
    final mode = drag.mode ?? SelectionMode.replace;
    switch (_tools.shape) {
      case SelectShape.rect:
      case SelectShape.ellipse:
        final r = _rectFrom(drag.start, drag.current);
        if (!drag.moved || r.width < 2 || r.height < 2) {
          if (mode == SelectionMode.replace) _c.deselect();
          return;
        }
        _tools.shape == SelectShape.rect
            ? _c.selectRect(r, mode)
            : _c.selectEllipse(r, mode);
      case SelectShape.lasso:
        if (drag.points.length < 3) {
          if (mode == SelectionMode.replace) _c.deselect();
          return;
        }
        _c.selectPolygon([
          for (final p in drag.points) DocPoint(x: p.dx, y: p.dy),
        ], mode);
      case SelectShape.wand:
        final p = drag.start;
        if (p.dx < 0 || p.dy < 0 || p.dx >= _doc.width || p.dy >= _doc.height) {
          if (mode == SelectionMode.replace) _c.deselect();
          return;
        }
        _c.selectWand(
          p.dx.floor(),
          p.dy.floor(),
          tolerance: _tools.tolerance,
          contiguous: _tools.contiguous,
          mode: mode,
        );
    }
  }

  void _endStroke(_ToolDrag drag) {
    final brush = _tools.currentBrush;
    final pending = _PendingStroke(List.of(drag.points), brush, drag.tool);
    _pending = pending;
    final points = [for (final p in drag.points) DocPoint(x: p.dx, y: p.dy)];
    final Future<bool> done;
    switch (drag.tool) {
      case Tool.clone:
      case Tool.heal:
        final off = _tools.offsetForStroke(drag.points.first) ?? Offset.zero;
        done = _c.cloneStroke(
          points,
          brush,
          off.dx,
          off.dy,
          heal: drag.tool == Tool.heal,
        );
      case Tool.blur:
        done = _c.effectStroke(points, brush, _tools.effect, _tools.strength);
      default:
        done = _c.paintStroke(points, brush, erase: drag.tool == Tool.eraser);
    }
    done.then((ok) {
      if (!mounted || _pending != pending) return;
      if (!ok) {
        setState(() => _pending = null);
      } else {
        // Shown until the next preview (which includes the stroke).
        pending.clearAfterSerial = _c.previewSerial;
      }
    });
  }

  void _textAt(Offset doc) {
    final info = _c.info;
    if (info == null) return;
    LayerInfo? hit;
    for (final l in info.layers.reversed) {
      if (!l.isText || !l.visible) continue;
      final (x, y, w, h) = l.bounds;
      if (Rect.fromLTWH(x, y, w, h).contains(doc)) {
        hit = l;
        break;
      }
    }
    widget.onTextRequest?.call(hit, DocPoint(x: doc.dx, y: doc.dy));
  }

  // ------------------------------------------------------------------ build

  MouseCursor get _cursor {
    if (widget.crop != null) return MouseCursor.defer;
    if (_mode == _Mode.pan) return SystemMouseCursors.grabbing;
    return switch (_tools.tool) {
      Tool.hand => SystemMouseCursors.grab,
      Tool.move => SystemMouseCursors.move,
      Tool.select => SystemMouseCursors.precise,
      Tool.brush ||
      Tool.eraser ||
      Tool.clone ||
      Tool.heal ||
      Tool.blur ||
      Tool.magic => SystemMouseCursors.precise,
      Tool.text => SystemMouseCursors.text,
      Tool.smart || Tool.depth => SystemMouseCursors.click,
    };
  }

  @override
  Widget build(BuildContext context) {
    final pending = _pending;
    if (pending?.clearAfterSerial case final s? when _c.previewSerial > s) {
      _pending = null;
    }
    return ColoredBox(
      color: AppColors.canvas,
      child: LayoutBuilder(
        builder: (context, constraints) {
          _viewport = constraints.biggest;
          _bottomInset = widget.crop != null ? 72 : 0;
          final info = _c.info;
          final rect = _docScreenRect;
          return Stack(
            children: [
              Positioned.fill(
                child: MouseRegion(
                  cursor: _cursor,
                  onHover: (e) {
                    if (_tools.tool.paints) {
                      setState(() => _hover = e.localPosition);
                    }
                  },
                  onExit: (_) => setState(() => _hover = null),
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: _onDown,
                    onPointerMove: _onMove,
                    onPointerUp: _onUp,
                    onPointerCancel: (e) => _onUp(e, cancelled: true),
                    onPointerSignal: _onSignal,
                    onPointerPanZoomStart: _onPanZoomStart,
                    onPointerPanZoomUpdate: _onPanZoomUpdate,
                    child: ClipRect(
                      child: CustomPaint(
                        size: Size.infinite,
                        painter: _CanvasPainter(this),
                      ),
                    ),
                  ),
                ),
              ),
              if (info != null)
                Positioned.fromRect(
                  rect: rect,
                  child: KeyedSubtree(
                    key: const ValueKey('canvas-image'),
                    child: widget.crop != null
                        ? CropOverlay(controller: widget.crop!)
                        : const IgnorePointer(child: SizedBox.expand()),
                  ),
                ),
              if (_c.preview == null && info != null)
                const Center(
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                ),
              if (widget.crop == null && info != null)
                Positioned(
                  right: 12,
                  bottom: 12,
                  child: _ZoomControls(
                    percent: _zoomPercent(),
                    onZoomIn: () => _zoomAt(_center, _zoom * 1.25),
                    onZoomOut: () => _zoomAt(_center, _zoom / 1.25),
                    onFit: fitToScreen,
                    onActualSize: () => _zoomAt(_center, 1 / _fitScale),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _CanvasPainter extends CustomPainter {
  _CanvasPainter(this.s);

  final _CanvasViewState s;

  static const _cell = 8.0;

  @override
  void paint(Canvas canvas, Size size) {
    final c = s._c;
    final info = c.info;
    if (info == null) return;
    final docRect = s._docScreenRect;
    final visible = docRect.intersect(Offset.zero & size);

    // Shadow and checkerboard.
    canvas.drawRect(
      docRect,
      Paint()
        ..color = const Color(0x66000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.outer, 12),
    );
    if (!visible.isEmpty) {
      canvas.save();
      canvas.clipRect(visible);
      canvas.drawRect(visible, Paint()..color = const Color(0xFF3A3B40));
      final dark = Path();
      final x0 = ((visible.left - docRect.left) / _cell).floor();
      final y0 = ((visible.top - docRect.top) / _cell).floor();
      final x1 = ((visible.right - docRect.left) / _cell).ceil();
      final y1 = ((visible.bottom - docRect.top) / _cell).ceil();
      for (var y = y0; y < y1; y++) {
        for (var x = x0 + ((x0 + y).isOdd ? 1 : 0); x < x1; x += 2) {
          dark.addRect(
            Rect.fromLTWH(
              docRect.left + x * _cell,
              docRect.top + y * _cell,
              _cell,
              _cell,
            ),
          );
        }
      }
      canvas.drawPath(dark, Paint()..color = const Color(0xFF2B2C30));
      canvas.restore();
    }

    final preview = c.preview;
    if (preview != null) {
      final src = Rect.fromLTWH(
        0,
        0,
        preview.width.toDouble(),
        preview.height.toDouble(),
      );
      // Pixel-peeping: show crisp pixels when zoomed far in.
      final screenPerPixel = docRect.width / preview.width;
      canvas.drawImageRect(
        preview,
        src,
        docRect,
        Paint()
          ..filterQuality = screenPerPixel > 2
              ? FilterQuality.none
              : FilterQuality.medium,
      );
    }

    final mask = c.selectionMask;
    if (mask != null) {
      canvas.drawImageRect(
        mask,
        Rect.fromLTWH(0, 0, mask.width.toDouble(), mask.height.toDouble()),
        docRect,
        Paint()
          ..colorFilter = ColorFilter.mode(
            AppColors.accent.withValues(alpha: 0.32),
            ui.BlendMode.srcIn,
          ),
      );
    }
    final sel = info.selection;
    if (sel != null) {
      _dashedRect(
        canvas,
        Rect.fromPoints(
          s._toScreen(Offset(sel.x.toDouble(), sel.y.toDouble())),
          s._toScreen(
            Offset(
              (sel.x + sel.width).toDouble(),
              (sel.y + sel.height).toDouble(),
            ),
          ),
        ),
      );
    }

    final drag = s._drag;
    final tool = s._tools.tool;

    // Active layer frame for the move tool.
    if (tool == Tool.move && s.widget.crop == null) {
      final layer = c.activeLayer;
      if (layer != null) {
        final live = drag?.layer?.id == layer.id ? drag?.live : null;
        final (x, y, w, h) = layer.bounds;
        final r = live == null
            ? s._layerScreenRect(x, y, w, h)
            : s._layerScreenRect(
                live.$1,
                live.$2,
                layer.width * live.$3,
                layer.height * live.$3,
              );
        canvas.drawRect(
          r,
          Paint()
            ..color = AppColors.accent
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5,
        );
        for (final p in [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft]) {
          final h = Rect.fromCenter(center: p, width: 10, height: 10);
          canvas.drawRect(h, Paint()..color = Colors.white);
          canvas.drawRect(
            h,
            Paint()
              ..color = AppColors.accent
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5,
          );
        }
      }
    }

    if (drag != null && drag.tool == Tool.select && drag.moved) {
      final shape = s._tools.shape;
      final a = s._toScreen(drag.start);
      final b = s._toScreen(drag.current);
      final stroke = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2;
      final shadow = Paint()
        ..color = Colors.black54
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3;
      Path? path;
      if (shape == SelectShape.rect) {
        path = Path()..addRect(Rect.fromPoints(a, b));
      } else if (shape == SelectShape.ellipse) {
        path = Path()..addOval(Rect.fromPoints(a, b));
      } else if (shape == SelectShape.lasso && drag.points.length > 1) {
        path = Path()
          ..addPolygon([for (final p in drag.points) s._toScreen(p)], true);
      }
      if (path != null) {
        canvas.drawPath(path, shadow);
        canvas.drawPath(path, stroke);
      }
    }

    // Magic eraser marks, drawn as one translucent layer.
    final magic = [
      ...s._tools.magicStrokes.map((m) => (m.points, m.size)),
      if (drag != null && drag.tool == Tool.magic)
        (drag.points, s._tools.currentBrush.size),
    ];
    if (magic.isNotEmpty && tool == Tool.magic) {
      canvas.saveLayer(
        s._docScreenRect,
        Paint()..color = const Color(0x8CFF4D6D),
      );
      for (final (pts, size) in magic) {
        _stroke(
          canvas,
          pts,
          BrushSettings(size: size, hardness: 1, opacity: 1, color: 0xFFFF4D6D),
          Tool.brush,
        );
      }
      canvas.restore();
    }

    final pending = s._pending;
    if (pending != null) {
      _stroke(canvas, pending.points, pending.brush, pending.tool);
    }
    if (drag != null && drag.tool.paints && drag.tool != Tool.magic) {
      _stroke(canvas, drag.points, s._tools.currentBrush, drag.tool);
    }

    // Smart selection clicks: + keeps, − leaves out.
    if (tool == Tool.smart) {
      for (final p in s._tools.smartPoints) {
        final c = s._toScreen(Offset(p.x, p.y));
        final color = p.include
            ? const Color(0xFF3DD68C)
            : const Color(0xFFFF5A5F);
        canvas.drawCircle(c, 9, Paint()..color = Colors.black54);
        canvas.drawCircle(c, 7.5, Paint()..color = color);
        final w = Paint()
          ..color = Colors.white
          ..strokeWidth = 2;
        canvas.drawLine(c - const Offset(4, 0), c + const Offset(4, 0), w);
        if (p.include) {
          canvas.drawLine(c - const Offset(0, 4), c + const Offset(0, 4), w);
        }
      }
    }

    // Depth blur: what stays in focus.
    final focus = s._tools.depthFocus;
    if (tool == Tool.depth && focus != null) {
      final c = s._toScreen(focus);
      for (final (r, paint) in [
        (14.0, Paint()..color = Colors.black54),
        (12.0, Paint()..color = AppColors.accent),
      ]) {
        canvas.drawCircle(
          c,
          r,
          paint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.5,
        );
      }
      canvas.drawCircle(c, 3, Paint()..color = AppColors.accent);
    }

    // Clone source marker.
    final source = s._tools.source;
    final hover = s._hover;
    if (tool.needsSource && source != null) {
      final offset = s._tools.sourceOffset;
      var at = source;
      if (offset != null) {
        if (drag != null && drag.tool.needsSource) {
          at = drag.current + offset;
        } else if (hover != null) {
          at = s._toDoc(hover) + offset;
        }
      } else if (drag != null && drag.tool.needsSource) {
        at = source + (drag.current - drag.start);
      }
      final p = s._toScreen(at);
      final r = math.max(4.0, s._tools.currentBrush.size * s._k / 2);
      final dark = Paint()
        ..color = Colors.black54
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3;
      final light = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2;
      for (final paint in [dark, light]) {
        canvas.drawCircle(p, r, paint);
        canvas.drawLine(p - const Offset(6, 0), p + const Offset(6, 0), paint);
        canvas.drawLine(p - const Offset(0, 6), p + const Offset(0, 6), paint);
      }
    }

    // Brush outline under the mouse.
    if (hover != null && tool.paints) {
      final radius = math.max(1.0, s._tools.currentBrush.size * s._k / 2);
      canvas.drawCircle(
        hover,
        radius,
        Paint()
          ..color = Colors.black54
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5,
      );
      canvas.drawCircle(
        hover,
        radius,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
  }

  void _stroke(Canvas canvas, List<Offset> pts, BrushSettings b, Tool tool) {
    if (pts.isEmpty) return;
    final width = math.max(1.0, b.size * s._k);
    final color = switch (tool) {
      Tool.brush => Color(
        b.color,
      ).withValues(alpha: Color(b.color).a * b.opacity),
      Tool.eraser => const Color(0xFFFFFFFF).withValues(alpha: 0.45),
      // Retouch previews only show where the brush went.
      _ => const Color(0xFFFFFFFF).withValues(alpha: 0.28),
    };
    final soft = (1 - b.hardness).clamp(0.0, 1.0);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = width * (1 - soft * 0.35);
    if (soft > 0.05) {
      paint.maskFilter = MaskFilter.blur(BlurStyle.normal, width * soft * 0.18);
    }
    canvas.save();
    canvas.clipRect(s._docScreenRect);
    if (pts.length == 1) {
      canvas.drawCircle(
        s._toScreen(pts.first),
        paint.strokeWidth / 2,
        paint..style = PaintingStyle.fill,
      );
    } else {
      final path = Path()
        ..moveTo(s._toScreen(pts.first).dx, s._toScreen(pts.first).dy);
      for (final p in pts.skip(1)) {
        final q = s._toScreen(p);
        path.lineTo(q.dx, q.dy);
      }
      canvas.drawPath(path, paint);
    }
    canvas.restore();
  }

  void _dashedRect(Canvas canvas, Rect r) {
    final black = Paint()
      ..color = Colors.black
      ..strokeWidth = 1;
    final white = Paint()
      ..color = Colors.white
      ..strokeWidth = 1;
    canvas.drawRect(r, black..style = PaintingStyle.stroke);
    const dash = 5.0;
    void line(Offset a, Offset b) {
      final len = (b - a).distance;
      final dir = (b - a) / math.max(len, 1);
      for (var t = 0.0; t < len; t += dash * 2) {
        canvas.drawLine(a + dir * t, a + dir * math.min(t + dash, len), white);
      }
    }

    line(r.topLeft, r.topRight);
    line(r.topRight, r.bottomRight);
    line(r.bottomRight, r.bottomLeft);
    line(r.bottomLeft, r.topLeft);
  }

  @override
  bool shouldRepaint(_CanvasPainter old) => true;
}

class _ZoomControls extends StatelessWidget {
  const _ZoomControls({
    required this.percent,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onFit,
    required this.onActualSize,
  });

  final double percent;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onFit;
  final VoidCallback onActualSize;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.panelHigh.withValues(alpha: 0.94),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: const BorderSide(color: AppColors.outlineSoft),
      ),
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Alejar',
              iconSize: 18,
              onPressed: onZoomOut,
              icon: const Icon(Icons.remove),
            ),
            Tooltip(
              message: 'Ver a tamaño real (100 %)',
              child: InkWell(
                onTap: onActualSize,
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 52,
                  child: Text(
                    '${percent.round()} %',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Acercar',
              iconSize: 18,
              onPressed: onZoomIn,
              icon: const Icon(Icons.add),
            ),
            IconButton(
              tooltip: context.isDesktop
                  ? 'Ajustar a la ventana'
                  : 'Ajustar a la pantalla',
              iconSize: 18,
              onPressed: onFit,
              icon: const Icon(Icons.fit_screen_outlined),
            ),
          ],
        ),
      ),
    );
  }
}
