import 'dart:typed_data';

import '../rust/api/editor.dart';

export '../rust/api/editor.dart'
    show
        Adjustments,
        BlendMode,
        CurvePoint,
        DocInfo,
        DownloadProgress,
        ExportFormat,
        LayerInfo,
        ModelInfo,
        PreviewImage;

/// Entry point to the image engine. The app talks only to this interface so
/// that widget tests can swap in a fake instead of the Rust library.
abstract interface class PhotoEngine {
  /// Decodes PNG, JPEG or WebP bytes into a new document.
  Future<EditorDocument> open(Uint8List bytes, String name);

  ModelInfo backgroundModel();

  /// Path of the installed background model in [dir], or null if missing.
  String? backgroundModelPath(String dir);

  Stream<DownloadProgress> downloadBackgroundModel(String dir);

  Future<void> deleteBackgroundModel(String dir);
}

/// An open document with layers and undo history.
///
/// Methods with `commit` support slider dragging: `commit: false` updates the
/// image without history, the following `commit: true` adds one undo step.
abstract interface class EditorDocument {
  DocInfo info();

  Future<void> addLayer(Uint8List bytes, String name);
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

  Future<void> rotate90({required bool clockwise});
  Future<void> flip({required bool horizontal});
  Future<void> crop(int x, int y, int width, int height);

  Future<void> undo();
  Future<void> redo();

  Future<PreviewImage> renderPreview(int maxSide);
  Future<Uint8List> export(ExportFormat format, int quality);
  Future<void> removeBackground(String modelPath);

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

extension DocInfoX on DocInfo {
  LayerInfo? get active {
    for (final l in layers) {
      if (l.id == activeLayer) return l;
    }
    return null;
  }
}
