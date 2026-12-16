import 'dart:typed_data';

import '../rust/api/editor.dart' as rust;
import '../rust/api/editor.dart' hide Rect, Point;

export '../rust/api/editor.dart'
    show
        Adjustments,
        AiKind,
        BlendMode,
        BrushSettings,
        CurvePoint,
        DocInfo,
        DownloadProgress,
        ExportFormat,
        HslShift,
        LayerInfo,
        LayerKind,
        Levels,
        ModelInfo,
        PreviewImage,
        RetouchEffect,
        SelectionMode,
        SmartPoint,
        Stroke,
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

  /// Name, licence and total download size.
  ModelInfo modelInfo(AiKind kind);

  /// Path of the installed model in [dir], or null if missing or incomplete.
  String? modelPath(AiKind kind, String dir);

  Stream<DownloadProgress> downloadModel(AiKind kind, String dir);

  Future<void> deleteModel(AiKind kind, String dir);

  /// Progress (0..1) of the running long AI operation (upscale).
  double aiProgress();

  /// Asks the running long AI operation to stop; it then fails and leaves
  /// the document unchanged.
  void aiCancel();
}

/// Older name of [AiKind].
typedef AiModel = AiKind;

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

  // Retouch: image layers only, limited to the selection, one undo step each.

  /// Copies from the pixel offset by ([sourceDx], [sourceDy]).
  Future<void> cloneStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double sourceDx,
    double sourceDy,
  );

  /// Like [cloneStroke] but blends with the destination's colour and light.
  Future<void> healStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double sourceDx,
    double sourceDy,
  );

  /// [strength] is 0..1.
  Future<void> effectStroke(
    List<DocPoint> points,
    BrushSettings brush,
    RetouchEffect effect,
    double strength,
  );

  Future<void> applyEffectToSelection(RetouchEffect effect, double strength);

  /// 256 luminance bins of the layer before adjustments.
  Future<Uint32List> histogram(int id);

  /// Fills [strokes] (or the selection when empty) with plausible background.
  Future<void> eraseWithAi(List<Stroke> strokes, String modelPath);

  /// Replaces the selection with the object indicated by every point of the
  /// session (document coordinates).
  Future<void> smartSelect(List<SmartPoint> points, String modelPath);

  /// Enlarges the whole document by [factor] (2 or 4) as one undo step.
  Future<void> upscale(int factor, String modelPath);

  /// Portrait blur of the active image layer around [focus] (null: nearest
  /// subject). `commit: false` previews; `commit: true` adds history.
  Future<void> depthBlur(
    double strength,
    DocPoint? focus, {
    required bool commit,
    required String modelPath,
  });

  /// Drops an uncommitted [depthBlur] preview; no-op when there is none.
  Future<void> cancelDepthBlur();

  /// Adds the depth map of the active layer as a greyscale layer.
  Future<void> addDepthLayer(String modelPath);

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
    levels: neutralLevels,
    hsl: [],
  );

  static const neutralLevels = Levels(black: 0, white: 1, gamma: 1);
  static const neutralHsl = HslShift(hue: 0, saturation: 0, lightness: 0);

  Adjustments copyWith({
    double? brightness,
    double? contrast,
    double? saturation,
    List<CurvePoint>? curve,
    Levels? levels,
    List<HslShift>? hsl,
  }) => Adjustments(
    brightness: brightness ?? this.brightness,
    contrast: contrast ?? this.contrast,
    saturation: saturation ?? this.saturation,
    curve: curve ?? this.curve,
    levels: levels ?? this.levels,
    hsl: hsl ?? this.hsl,
  );

  bool get basicNeutral => brightness == 0 && contrast == 0 && saturation == 0;
  bool get levelsNeutral => levels == neutralLevels;
  bool get hslNeutral => hsl.isEmpty || hsl.every((h) => h == neutralHsl);

  bool get isNeutral =>
      basicNeutral && curve.isEmpty && levelsNeutral && hslNeutral;

  /// Shift for colour band [i] (0 = red … 7 = magenta).
  HslShift band(int i) => i < hsl.length ? hsl[i] : neutralHsl;

  /// Copy with band [i] replaced; always 8 entries, or none when all neutral.
  Adjustments withBand(int i, HslShift shift) {
    final list = [for (var b = 0; b < 8; b++) b == i ? shift : band(b)];
    return copyWith(hsl: list.every((h) => h == neutralHsl) ? const [] : list);
  }
}

extension LevelsX on Levels {
  Levels copyWith({double? black, double? white, double? gamma}) => Levels(
    black: black ?? this.black,
    white: white ?? this.white,
    gamma: gamma ?? this.gamma,
  );
}

extension HslShiftX on HslShift {
  HslShift copyWith({double? hue, double? saturation, double? lightness}) =>
      HslShift(
        hue: hue ?? this.hue,
        saturation: saturation ?? this.saturation,
        lightness: lightness ?? this.lightness,
      );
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
