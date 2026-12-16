import 'dart:typed_data';

import '../rust/api/editor.dart' as rust;
import 'engine.dart';

/// [PhotoEngine] backed by the Rust library (flutter_rust_bridge).
class RustPhotoEngine implements PhotoEngine {
  const RustPhotoEngine();

  @override
  Future<EditorDocument> open(Uint8List bytes, String name) async =>
      _RustDocument(await rust.Editor.open(bytes: bytes, name: name));

  @override
  Future<EditorDocument> openProject(Uint8List bytes) async =>
      _RustDocument(await rust.Editor.openProject(bytes: bytes));

  @override
  ModelInfo modelInfo(AiKind kind) => rust.aiModel(kind: kind);

  @override
  String? modelPath(AiKind kind, String dir) =>
      rust.aiModelPath(kind: kind, dir: dir);

  @override
  Stream<DownloadProgress> downloadModel(AiKind kind, String dir) =>
      rust.downloadAiModel(kind: kind, dir: dir);

  @override
  Future<void> deleteModel(AiKind kind, String dir) =>
      rust.deleteAiModel(kind: kind, dir: dir);

  @override
  double aiProgress() => rust.aiProgress();

  @override
  void aiCancel() => rust.aiCancel();
}

class _RustDocument implements EditorDocument {
  _RustDocument(this._e);

  final rust.Editor _e;

  @override
  DocInfo info() => _e.info();

  @override
  Future<void> addLayer(Uint8List bytes, String name) =>
      _e.addLayer(bytes: bytes, name: name);

  @override
  Future<void> addEmptyLayer() => _e.addEmptyLayer();

  @override
  Future<void> duplicateLayer(int id) => _e.duplicateLayer(id: id);

  @override
  Future<void> removeLayer(int id) => _e.removeLayer(id: id);

  @override
  Future<void> moveLayer(int id, int toIndex) =>
      _e.moveLayer(id: id, toIndex: toIndex);

  @override
  Future<void> setActive(int id) => _e.setActive(id: id);

  @override
  Future<void> setVisible(int id, bool visible) =>
      _e.setVisible(id: id, visible: visible);

  @override
  Future<void> setBlend(int id, BlendMode blend) =>
      _e.setBlend(id: id, blend: blend);

  @override
  Future<void> setOpacity(int id, double opacity, {required bool commit}) =>
      _e.setOpacity(id: id, opacity: opacity, commit: commit);

  @override
  Future<void> setAdjustments(
    int id,
    Adjustments adjustments, {
    required bool commit,
  }) => _e.setAdjustments(id: id, adjustments: adjustments, commit: commit);

  @override
  Future<void> setLayerPosition(int id, int x, int y, {required bool commit}) =>
      _e.setLayerPosition(id: id, x: x, y: y, commit: commit);

  @override
  Future<void> setLayerScale(int id, double scale, {required bool commit}) =>
      _e.setLayerScale(id: id, scale: scale, commit: commit);

  @override
  Future<void> addTextLayer(TextSpec spec) => _e.addTextLayer(spec: spec);

  @override
  Future<void> setText(int id, TextSpec spec, {required bool commit}) =>
      _e.setText(id: id, spec: spec, commit: commit);

  @override
  Future<void> rotate90({required bool clockwise}) =>
      _e.rotate90(clockwise: clockwise);

  @override
  Future<void> flip({required bool horizontal}) =>
      _e.flip(horizontal: horizontal);

  @override
  Future<void> crop(int x, int y, int width, int height) =>
      _e.crop(x: x, y: y, width: width, height: height);

  @override
  Future<void> selectRect(DocRect rect, SelectionMode mode) =>
      _e.selectRect(rect: rect, mode: mode);

  @override
  Future<void> selectEllipse(DocRect rect, SelectionMode mode) =>
      _e.selectEllipse(rect: rect, mode: mode);

  @override
  Future<void> selectPolygon(List<DocPoint> points, SelectionMode mode) =>
      _e.selectPolygon(points: points, mode: mode);

  @override
  Future<void> selectWand(
    int x,
    int y, {
    required int tolerance,
    required bool contiguous,
    required SelectionMode mode,
  }) => _e.selectWand(
    x: x,
    y: y,
    tolerance: tolerance,
    contiguous: contiguous,
    mode: mode,
  );

  @override
  Future<void> selectAll() => _e.selectAll();

  @override
  Future<void> invertSelection() => _e.invertSelection();

  @override
  Future<void> featherSelection(double radius) =>
      _e.featherSelection(radius: radius);

  @override
  Future<void> deselect() => _e.deselect();

  @override
  Future<PreviewImage?> selectionMask(int maxSide) =>
      _e.selectionMask(maxSide: maxSide);

  @override
  Future<void> deleteSelection() => _e.deleteSelection();

  @override
  Future<void> copySelectionToLayer() => _e.copySelectionToLayer();

  @override
  Future<void> paintStroke(
    List<DocPoint> points,
    BrushSettings brush, {
    required bool erase,
  }) => _e.paintStroke(points: points, brush: brush, erase: erase);

  @override
  Future<void> cloneStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double sourceDx,
    double sourceDy,
  ) => _e.cloneStroke(
    points: points,
    brush: brush,
    sourceDx: sourceDx,
    sourceDy: sourceDy,
  );

  @override
  Future<void> healStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double sourceDx,
    double sourceDy,
  ) => _e.healStroke(
    points: points,
    brush: brush,
    sourceDx: sourceDx,
    sourceDy: sourceDy,
  );

  @override
  Future<void> effectStroke(
    List<DocPoint> points,
    BrushSettings brush,
    RetouchEffect effect,
    double strength,
  ) => _e.effectStroke(
    points: points,
    brush: brush,
    effect: effect,
    strength: strength,
  );

  @override
  Future<void> applyEffectToSelection(RetouchEffect effect, double strength) =>
      _e.applyEffectToSelection(effect: effect, strength: strength);

  @override
  Future<Uint32List> histogram(int id) => _e.histogram(id: id);

  @override
  Future<void> eraseWithAi(List<Stroke> strokes, String modelPath) =>
      _e.eraseWithAi(strokes: strokes, modelPath: modelPath);

  @override
  Future<void> smartSelect(List<SmartPoint> points, String modelPath) =>
      _e.smartSelect(points: points, modelPath: modelPath);

  @override
  Future<void> upscale(int factor, String modelPath) =>
      _e.upscale(factor: factor, modelPath: modelPath);

  @override
  Future<void> depthBlur(
    double strength,
    DocPoint? focus, {
    required bool commit,
    required String modelPath,
  }) => _e.depthBlur(
    strength: strength,
    focus: focus,
    commit: commit,
    modelPath: modelPath,
  );

  @override
  Future<void> cancelDepthBlur() => _e.cancelDepthBlur();

  @override
  Future<void> addDepthLayer(String modelPath) =>
      _e.addDepthLayer(modelPath: modelPath);

  @override
  Future<void> undo() => _e.undo();

  @override
  Future<void> redo() => _e.redo();

  @override
  Future<PreviewImage> renderPreview(int maxSide) =>
      _e.renderPreview(maxSide: maxSide);

  @override
  Future<Uint8List> export(ExportFormat format, int quality) =>
      _e.export_(format: format, quality: quality);

  @override
  Future<void> removeBackground(String modelPath) =>
      _e.removeBackground(modelPath: modelPath);

  @override
  Future<Uint8List> saveProject() => _e.saveProject();

  @override
  Future<Uint8List> thumbnail(int maxSide) => _e.thumbnail(maxSide: maxSide);

  @override
  void dispose() => _e.dispose();
}
