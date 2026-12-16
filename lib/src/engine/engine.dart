import 'dart:typed_data';

import '../rust/api/editor.dart' as rust;
import '../rust/api/editor.dart' hide Rect, Point;

export '../rust/api/editor.dart'
    show
        Adjustments,
        BlendMode,
        BrushSettings,
        CurvePoint,
        DocInfo,
        DownloadProgress,
        ExportFormat,
        LayerInfo,
        LayerKind,
        ModelInfo,
        PreviewImage,
        SelectionMode,
        TextAlignment,
        TextSpec;

/// Rectangle in document pixels (the engine's `Rect`, renamed to avoid
/// clashing with Flutter's).
typedef DocRect = rust.Rect;

/// Point in document pixels.
typedef DocPoint = rust.Point;

/// Entry point to the image engine. The app talks only to this interface so
/// that widget tests can swap in a fake instead of the Rust library.
abstract interface class PhotoEngine {
  /// Decodes PNG, JPEG or WebP bytes into a new document.
  Future<EditorDocument> open(Uint8List bytes, String name);

  /// Opens bytes produced by [EditorDocument.saveProject].
  Future<EditorDocument> openProject(Uint8List bytes);

  ModelInfo backgroundModel();

  /// Path of the installed background model in [dir], or null if missing.
  String? backgroundModelPath(String dir);

  Stream<DownloadProgress> downloadBackgroundModel(String dir);

  Future<void> deleteBackgroundModel(String dir);
}

/// An open document with layers and undo history.
///
/// Methods with `commit` support dragging: `commit: false` updates the image
/// without history, the following `commit: true` adds one undo step.
abstract interface class EditorDocument {
  DocInfo info();

  Future<void> addLayer(Uint8List bytes, String name);
  Future<void> addEmptyLayer();
  Future<void> duplicateLayer(int id);
  Future<void> removeLayer(int id);

  /// [toIndex] counts from the bottom layer (0).
  Future<void> moveLayer(int id, int toIndex);
  Future<void> setActive(int id);
  Future<void> setVisible(int id, bool visible);
  Future<void> setBlend(int id, BlendMode blend);
  Future<void> setOpacity(int id, double opacity, {required bool commit});
  Future<void> setAdjustments(
    int id,
    Adjustments adjustments, {
    required bool commit,
  });

  Future<void> setLayerPosition(int id, int x, int y, {required bool commit});

  /// Scales around the layer centre (clamped to 0.05..20 by the engine).
  Future<void> setLayerScale(int id, double scale, {required bool commit});

  Future<void> addTextLayer(TextSpec spec);
  Future<void> setText(int id, TextSpec spec, {required bool commit});

  Future<void> rotate90({required bool clockwise});
  Future<void> flip({required bool horizontal});
  Future<void> crop(int x, int y, int width, int height);

  // Selection: not part of the undo history.
  Future<void> selectRect(DocRect rect, SelectionMode mode);
  Future<void> selectEllipse(DocRect rect, SelectionMode mode);
  Future<void> selectPolygon(List<DocPoint> points, SelectionMode mode);
  Future<void> selectWand(
    int x,
    int y, {
    required int tolerance,
    required bool contiguous,
    required SelectionMode mode,
  });
  Future<void> selectAll();
  Future<void> invertSelection();
  Future<void> featherSelection(double radius);
  Future<void> deselect();

  /// White RGB, alpha = coverage, scaled like [renderPreview].
  Future<PreviewImage?> selectionMask(int maxSide);
  Future<void> deleteSelection();
  Future<void> copySelectionToLayer();

  Future<void> paintStroke(
    List<DocPoint> points,
    BrushSettings brush, {
    required bool erase,
  });

  Future<void> undo();
  Future<void> redo();

  Future<PreviewImage> renderPreview(int maxSide);
  Future<Uint8List> export(ExportFormat format, int quality);
  Future<void> removeBackground(String modelPath);

  Future<Uint8List> saveProject();

  /// Small PNG of the composite.
  Future<Uint8List> thumbnail(int maxSide);

  void dispose();
}

extension AdjustmentsX on Adjustments {
  static const neutral = Adjustments(
    brightness: 0,
    contrast: 0,
    saturation: 0,
    curve: [],
  );

  Adjustments copyWith({
    double? brightness,
    double? contrast,
    double? saturation,
    List<CurvePoint>? curve,
  }) => Adjustments(
    brightness: brightness ?? this.brightness,
    contrast: contrast ?? this.contrast,
    saturation: saturation ?? this.saturation,
    curve: curve ?? this.curve,
  );

  bool get isNeutral =>
      brightness == 0 && contrast == 0 && saturation == 0 && curve.isEmpty;
}

extension TextSpecX on TextSpec {
  TextSpec copyWith({
    String? content,
    double? size,
    int? color,
    bool? bold,
    TextAlignment? align,
  }) => TextSpec(
    content: content ?? this.content,
    size: size ?? this.size,
    color: color ?? this.color,
    bold: bold ?? this.bold,
    align: align ?? this.align,
  );
}

extension BrushSettingsX on BrushSettings {
  BrushSettings copyWith({
    double? size,
    double? hardness,
    double? opacity,
    int? color,
  }) => BrushSettings(
    size: size ?? this.size,
    hardness: hardness ?? this.hardness,
    opacity: opacity ?? this.opacity,
    color: color ?? this.color,
  );
}

extension LayerInfoX on LayerInfo {
  bool get isText => kind == LayerKind.text;

  /// On-canvas bounds in document pixels: (left, top, width, height).
  (double, double, double, double) get bounds =>
      (x.toDouble(), y.toDouble(), width * scale, height * scale);
}

extension DocInfoX on DocInfo {
  LayerInfo? get active {
    for (final l in layers) {
      if (l.id == activeLayer) return l;
    }
    return null;
  }
}
