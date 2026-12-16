import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';

import '../engine/engine.dart';

enum Tool { hand, move, select, brush, eraser, clone, heal, blur, magic, text }

extension ToolX on Tool {
  /// Tools that paint strokes with a round brush.
  bool get paints => switch (this) {
    Tool.brush ||
    Tool.eraser ||
    Tool.clone ||
    Tool.heal ||
    Tool.blur ||
    Tool.magic => true,
    _ => false,
  };

  /// Clone stamp and healing brush need a source point.
  bool get needsSource => this == Tool.clone || this == Tool.heal;

  /// Tools that only work on image layers.
  bool get imageOnly => paints;
}

enum SelectShape { rect, ellipse, lasso, wand }

class ToolInfo {
  const ToolInfo(this.label, this.shortcut, this.key, this.help, this.touchHelp);

  final String label;
  final String shortcut;
  final LogicalKeyboardKey key;

  /// Short help shown in the options bar (desktop / touch).
  final String help;
  final String touchHelp;
}

const toolInfo = {
  Tool.hand: ToolInfo(
    'Navegar',
    'H',
    LogicalKeyboardKey.keyH,
    'Arrastra para moverte por la imagen; rueda del ratón para el zoom.',
    'Arrastra para moverte; pellizca para el zoom.',
  ),
  Tool.move: ToolInfo(
    'Mover',
    'V',
    LogicalKeyboardKey.keyV,
    'Arrastra la capa activa. Tira de una esquina para cambiar su tamaño.',
    'Arrastra la capa activa. Esquinas o dos dedos sobre ella: tamaño.',
  ),
  Tool.select: ToolInfo(
    'Selección',
    'M',
    LogicalKeyboardKey.keyM,
    'Mayús suma, Alt resta. Supr borra lo seleccionado.',
    'Elige forma y modo arriba; las acciones están en «Selección».',
  ),
  Tool.brush: ToolInfo(
    'Pincel',
    'B',
    LogicalKeyboardKey.keyB,
    'Pinta sobre la capa activa. [ y ] cambian el tamaño.',
    'Pinta con un dedo; dos dedos para moverte.',
  ),
  Tool.eraser: ToolInfo(
    'Borrador',
    'E',
    LogicalKeyboardKey.keyE,
    'Borra a transparente en la capa activa. [ y ] cambian el tamaño.',
    'Borra con un dedo; dos dedos para moverte.',
  ),
  Tool.clone: ToolInfo(
    'Tampón',
    'S',
    LogicalKeyboardKey.keyS,
    'Alt+clic elige el origen; después pinta para copiar desde allí.',
    'Mantén pulsado (o «Fijar origen») para elegir el origen; luego pinta.',
  ),
  Tool.heal: ToolInfo(
    'Corrector',
    'J',
    LogicalKeyboardKey.keyJ,
    'Alt+clic elige una zona limpia; pinta encima de manchas para corregirlas.',
    'Mantén pulsado (o «Fijar origen») sobre una zona limpia; luego pinta.',
  ),
  Tool.blur: ToolInfo(
    'Desenfocar',
    'R',
    LogicalKeyboardKey.keyR,
    'Pinta para desenfocar o pixelar. Con una selección, aplícalo de golpe.',
    'Pinta para desenfocar o pixelar; dos dedos para moverte.',
  ),
  Tool.magic: ToolInfo(
    'Borrador mágico',
    'Q',
    LogicalKeyboardKey.keyQ,
    'Pinta sobre lo que quieras quitar (varios trazos) y pulsa «Borrar».',
    'Pinta sobre lo que quieras quitar y pulsa «Borrar».',
  ),
  Tool.text: ToolInfo(
    'Texto',
    'T',
    LogicalKeyboardKey.keyT,
    'Haz clic para añadir texto; clic sobre un texto para editarlo.',
    'Toca para añadir texto; toca un texto para editarlo.',
  ),
};

const toolIcons = {
  Tool.hand: Icons.pan_tool_outlined,
  Tool.move: Icons.open_with,
  Tool.select: Icons.highlight_alt,
  Tool.brush: Icons.brush_outlined,
  Tool.eraser: Icons.cleaning_services_outlined,
  Tool.clone: Icons.approval_outlined,
  Tool.heal: Icons.healing_outlined,
  Tool.blur: Icons.blur_on,
  Tool.magic: Icons.auto_awesome_outlined,
  Tool.text: Icons.text_fields,
};

const shapeIcons = {
  SelectShape.rect: Icons.crop_square,
  SelectShape.ellipse: Icons.circle_outlined,
  SelectShape.lasso: Icons.gesture,
  SelectShape.wand: Icons.auto_fix_normal_outlined,
};

const modeIcons = {
  SelectionMode.replace: Icons.filter_none,
  SelectionMode.add: Icons.add_box_outlined,
  SelectionMode.subtract: Icons.indeterminate_check_box_outlined,
  SelectionMode.intersect: Icons.join_inner,
};

const shapeLabels = {
  SelectShape.rect: 'Rectángulo',
  SelectShape.ellipse: 'Elipse',
  SelectShape.lasso: 'Lazo',
  SelectShape.wand: 'Varita mágica',
};

const modeLabels = {
  SelectionMode.replace: 'Nueva selección',
  SelectionMode.add: 'Añadir (Mayús)',
  SelectionMode.subtract: 'Restar (Alt)',
  SelectionMode.intersect: 'Intersecar (Mayús+Alt)',
};

/// A magic eraser stroke in document pixels.
class MagicStroke {
  const MagicStroke(this.points, this.size);

  final List<Offset> points;
  final double size;

  Stroke toEngine() => Stroke(
    points: [for (final p in points) DocPoint(x: p.dx, y: p.dy)],
    size: size,
  );
}

const effectLabels = {
  RetouchEffect.blur: 'Desenfocar',
  RetouchEffect.pixelate: 'Pixelar',
};

/// Current tool and its options. Pure UI state.
class ToolController extends ChangeNotifier {
  Tool _tool = Tool.hand;
  SelectShape _shape = SelectShape.rect;
  SelectionMode _mode = SelectionMode.replace;
  int _tolerance = 32;
  bool _contiguous = true;
  BrushSettings _brush = const BrushSettings(
    size: 24,
    hardness: 0.7,
    opacity: 1,
    color: 0xFFFFFFFF,
  );
  BrushSettings _eraser = const BrushSettings(
    size: 40,
    hardness: 0.6,
    opacity: 1,
    color: 0xFF000000,
  );
  BrushSettings _retouch = const BrushSettings(
    size: 40,
    hardness: 0.5,
    opacity: 1,
    color: 0xFF000000,
  );
  BrushSettings _effectBrush = const BrushSettings(
    size: 60,
    hardness: 0.4,
    opacity: 1,
    color: 0xFF000000,
  );
  BrushSettings _magicBrush = const BrushSettings(
    size: 40,
    hardness: 1,
    opacity: 1,
    color: 0xFFFF4D6D,
  );
  RetouchEffect _effect = RetouchEffect.blur;
  double _strength = 0.6;
  int _textColor = 0xFFFFFFFF;

  Offset? _source;
  Offset? _sourceOffset;
  bool _pickingSource = false;
  final List<MagicStroke> _magicStrokes = [];

  Tool get tool => _tool;
  SelectShape get shape => _shape;
  SelectionMode get mode => _mode;
  int get tolerance => _tolerance;
  bool get contiguous => _contiguous;
  BrushSettings get brush => _brush;
  BrushSettings get eraser => _eraser;
  int get textColor => _textColor;
  RetouchEffect get effect => _effect;

  /// Blur / pixelate strength, 0..1.
  double get strength => _strength;

  /// Clone source in document pixels, set with Alt+click or long press.
  Offset? get source => _source;

  /// Source minus destination, fixed by the first stroke after choosing the
  /// source so that later strokes stay aligned. Null until then.
  Offset? get sourceOffset => _sourceOffset;

  /// Touch: the next tap on the canvas chooses the clone source.
  bool get pickingSource => _pickingSource;

  /// Strokes waiting for "Borrar" with the magic eraser.
  List<MagicStroke> get magicStrokes => List.unmodifiable(_magicStrokes);

  /// Settings of the active painting tool.
  BrushSettings get currentBrush => switch (_tool) {
    Tool.eraser => _eraser,
    Tool.clone || Tool.heal => _retouch,
    Tool.blur => _effectBrush,
    Tool.magic => _magicBrush,
    _ => _brush,
  };

  set tool(Tool t) => _set(() => _tool = t);
  set shape(SelectShape s) => _set(() => _shape = s);
  set mode(SelectionMode m) => _set(() => _mode = m);
  set tolerance(int t) => _set(() => _tolerance = t.clamp(0, 255));
  set contiguous(bool c) => _set(() => _contiguous = c);
  set brush(BrushSettings b) => _set(() => _brush = b);
  set eraser(BrushSettings b) => _set(() => _eraser = b);
  set textColor(int c) => _set(() => _textColor = c);
  set effect(RetouchEffect e) => _set(() => _effect = e);
  set strength(double s) => _set(() => _strength = s.clamp(0.0, 1.0));
  set pickingSource(bool v) => _set(() => _pickingSource = v);

  set currentBrush(BrushSettings b) => _set(() {
    switch (_tool) {
      case Tool.eraser:
        _eraser = b;
      case Tool.clone || Tool.heal:
        _retouch = b;
      case Tool.blur:
        _effectBrush = b;
      case Tool.magic:
        _magicBrush = b;
      default:
        _brush = b;
    }
  });

  /// Chooses a new clone source; the next stroke fixes the offset.
  void setSource(Offset doc) => _set(() {
    _source = doc;
    _sourceOffset = null;
    _pickingSource = false;
  });

  /// Offset to use for a stroke starting at [start]; fixes it on first use.
  Offset? offsetForStroke(Offset start) {
    final s = _source;
    if (s == null) return null;
    return _sourceOffset ??= s - start;
  }

  void addMagicStroke(MagicStroke s) => _set(() => _magicStrokes.add(s));

  void clearMagicStrokes() {
    if (_magicStrokes.isEmpty) return;
    _set(_magicStrokes.clear);
  }

  /// Forgets document-specific state (new document opened).
  void resetForDocument() => _set(() {
    _source = null;
    _sourceOffset = null;
    _pickingSource = false;
    _magicStrokes.clear();
  });

  /// `[` / `]` shortcuts.
  void resizeBrush({required bool bigger}) {
    final b = currentBrush;
    final f = bigger ? 1.25 : 0.8;
    currentBrush = b.copyWith(size: (b.size * f).clamp(1.0, 1000.0));
  }

  void _set(VoidCallback f) {
    f();
    notifyListeners();
  }
}
