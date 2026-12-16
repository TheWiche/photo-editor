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
  ModelInfo backgroundModel() => rust.backgroundModel();

  @override
  String? backgroundModelPath(String dir) =>
      rust.backgroundModelPath(dir: dir);

  @override
  Stream<DownloadProgress> downloadBackgroundModel(String dir) =>
      rust.downloadBackgroundModel(dir: dir);

  @override
  Future<void> deleteBackgroundModel(String dir) =>
      rust.deleteBackgroundModel(dir: dir);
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
  Future<void> rotate90({required bool clockwise}) =>
      _e.rotate90(clockwise: clockwise);

  @override
  Future<void> flip({required bool horizontal}) =>
      _e.flip(horizontal: horizontal);

  @override
  Future<void> crop(int x, int y, int width, int height) =>
      _e.crop(x: x, y: y, width: width, height: height);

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
  void dispose() => _e.dispose();
}
