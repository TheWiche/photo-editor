import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';

import '../engine/engine.dart';

enum Tool { hand, move, select, brush, eraser, text }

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
  int _textColor = 0xFFFFFFFF;

  Tool get tool => _tool;
  SelectShape get shape => _shape;
  SelectionMode get mode => _mode;
  int get tolerance => _tolerance;
  bool get contiguous => _contiguous;
  BrushSettings get brush => _brush;
  BrushSettings get eraser => _eraser;
  int get textColor => _textColor;

  /// Settings of the brush or eraser, whichever is active.
  BrushSettings get currentBrush => _tool == Tool.eraser ? _eraser : _brush;

  set tool(Tool t) => _set(() => _tool = t);
  set shape(SelectShape s) => _set(() => _shape = s);
  set mode(SelectionMode m) => _set(() => _mode = m);
  set tolerance(int t) => _set(() => _tolerance = t.clamp(0, 255));
  set contiguous(bool c) => _set(() => _contiguous = c);
  set brush(BrushSettings b) => _set(() => _brush = b);
  set eraser(BrushSettings b) => _set(() => _eraser = b);
  set textColor(int c) => _set(() => _textColor = c);

  set currentBrush(BrushSettings b) =>
      _tool == Tool.eraser ? eraser = b : brush = b;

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
