import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import 'app_scope.dart';
import 'crop.dart';
import 'theme.dart';

/// Shows the preview with zoom and pan (mouse wheel + drag, or pinch).
class CanvasView extends StatefulWidget {
  const CanvasView({super.key, required this.controller, this.crop});

  final EditorController controller;

  /// When set, the crop frame is shown and zoom / pan are locked.
  final CropController? crop;

  @override
  State<CanvasView> createState() => _CanvasViewState();
}

class _CanvasViewState extends State<CanvasView> {
  final _transform = TransformationController();
  Size _viewport = Size.zero;
  Size _fit = Size.zero;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_onTransform);
  }

  @override
  void didUpdateWidget(CanvasView old) {
    super.didUpdateWidget(old);
    if (widget.crop != null && old.crop == null) fitToScreen();
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _onTransform() => setState(() {});

  double get _scale => _transform.value.getMaxScaleOnAxis();

  void fitToScreen() => _transform.value = Matrix4.identity();

  void _zoomBy(double factor) {
    final target = (_scale * factor).clamp(0.1, 32.0);
    _setScale(target);
  }

  void _setScale(double target) {
    final center = Offset(_viewport.width / 2, _viewport.height / 2);
    final k = target / _scale;
    final m = Matrix4.identity()
      ..translateByDouble(center.dx, center.dy, 0, 1)
      ..scaleByDouble(k, k, 1, 1)
      ..translateByDouble(-center.dx, -center.dy, 0, 1);
    _transform.value = m * _transform.value;
  }

  /// Percent of real document pixels per logical pixel.
  double _zoomPercent() {
    final info = widget.controller.info;
    if (info == null || info.width == 0 || _fit.width == 0) return 100;
    return _scale * _fit.width / info.width * 100;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final info = c.info;
    final preview = c.preview;
    final cropping = widget.crop != null;

    return ColoredBox(
      color: AppColors.canvas,
      child: LayoutBuilder(
        builder: (context, constraints) {
          _viewport = constraints.biggest;
          final pad = cropping ? 32.0 : 20.0;
          final avail = Size(
            (constraints.maxWidth - pad * 2).clamp(1, double.infinity),
            (constraints.maxHeight - pad * 2 - (cropping ? 72 : 0))
                .clamp(1, double.infinity),
          );
          final docSize = info == null
              ? const Size(1, 1)
              : Size(info.width.toDouble(), info.height.toDouble());
          _fit = applyBoxFit(BoxFit.contain, docSize, avail).destination;

          final picture = SizedBox(
            key: const ValueKey('canvas-image'),
            width: _fit.width,
            height: _fit.height,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: const BoxDecoration(
                    boxShadow: [
                      BoxShadow(color: Color(0x66000000), blurRadius: 24),
                    ],
                  ),
                  child: CustomPaint(painter: const _CheckerPainter()),
                ),
                if (preview != null)
                  RawImage(
                    image: preview,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                  )
                else
                  const Center(
                    child: SizedBox(
                      width: 28,
                      height: 28,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                  ),
                if (widget.crop case final crop?)
                  CropOverlay(controller: crop),
              ],
            ),
          );

          return Stack(
            children: [
              Positioned.fill(
                child: InteractiveViewer(
                  transformationController: _transform,
                  minScale: 0.1,
                  maxScale: 32,
                  panEnabled: !cropping,
                  scaleEnabled: !cropping,
                  boundaryMargin: const EdgeInsets.all(double.infinity),
                  child: SizedBox(
                    width: constraints.maxWidth,
                    height: constraints.maxHeight,
                    child: Padding(
                      padding: EdgeInsets.only(
                        bottom: cropping ? 72 : 0,
                      ),
                      child: Center(child: picture),
                    ),
                  ),
                ),
              ),
              if (!cropping && info != null)
                Positioned(
                  right: 12,
                  bottom: 12,
                  child: _ZoomControls(
                    percent: _zoomPercent(),
                    onZoomIn: () => _zoomBy(1.25),
                    onZoomOut: () => _zoomBy(1 / 1.25),
                    onFit: fitToScreen,
                    onActualSize: () {
                      final p = _zoomPercent();
                      if (p > 0) _setScale(_scale * 100 / p);
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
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

/// Grey checkerboard shown behind transparent pixels.
class _CheckerPainter extends CustomPainter {
  const _CheckerPainter();

  static const _cell = 8.0;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF3A3B40));
    final dark = Path();
    final cols = (size.width / _cell).ceil();
    final rows = (size.height / _cell).ceil();
    for (var y = 0; y < rows; y++) {
      for (var x = (y.isEven ? 0 : 1); x < cols; x += 2) {
        dark.addRect(Rect.fromLTWH(x * _cell, y * _cell, _cell, _cell));
      }
    }
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.drawPath(dark, Paint()..color = const Color(0xFF2B2C30));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CheckerPainter old) => false;
}
