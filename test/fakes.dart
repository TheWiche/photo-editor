import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:estudio_foto/src/engine/engine.dart';
import 'package:estudio_foto/src/services/platform_services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';

class _Snapshot {
  _Snapshot(this.width, this.height, this.layers, this.active);

  final int width;
  final int height;
  final List<LayerInfo> layers;
  final int active;
}

/// In-memory document that records every call.
class FakeDocument implements EditorDocument {
  FakeDocument(this.width, this.height, String name, {this.opDelay})
    : layers = [_layer(1, name)],
      active = 1;

  static LayerInfo _layer(int id, String name) => LayerInfo(
    id: id,
    name: name,
    visible: true,
    opacity: 1,
    blend: BlendMode.normal,
    adjustments: AdjustmentsX.neutral,
  );

  int width;
  int height;
  List<LayerInfo> layers;
  int active;
  int _nextId = 2;

  /// Simulated engine latency for every async call.
  final Duration? opDelay;

  final calls = <String>[];
  final adjustmentCalls = <(Adjustments, bool)>[];
  int renders = 0;
  int _inFlight = 0;
  int maxInFlight = 0;
  bool disposed = false;

  /// When set, the next call whose name matches throws it.
  (String, Object)? failNext;

  final _undo = <_Snapshot>[];
  final _redo = <_Snapshot>[];
  _Snapshot? _beforeDrag;

  _Snapshot _snap() => _Snapshot(width, height, List.of(layers), active);

  void _restore(_Snapshot s) {
    width = s.width;
    height = s.height;
    layers = List.of(s.layers);
    active = s.active;
  }

  void _push() {
    _undo.add(_beforeDrag ?? _snap());
    _beforeDrag = null;
    _redo.clear();
  }

  Future<T> _op<T>(String name, T Function() body) async {
    calls.add(name);
    _inFlight++;
    if (_inFlight > maxInFlight) maxInFlight = _inFlight;
    try {
      if (opDelay != null) await Future<void>.delayed(opDelay!);
      final f = failNext;
      if (f != null && name.startsWith(f.$1)) {
        failNext = null;
        throw f.$2;
      }
      return body();
    } finally {
      _inFlight--;
    }
  }

  int _indexOf(int id) {
    final i = layers.indexWhere((l) => l.id == id);
    if (i < 0) throw AnyhowException('la capa $id no existe');
    return i;
  }

  void _replace(int id, LayerInfo Function(LayerInfo l) f) {
    final i = _indexOf(id);
    layers[i] = f(layers[i]);
  }

  static LayerInfo _copy(
    LayerInfo l, {
    String? name,
    int? id,
    bool? visible,
    double? opacity,
    BlendMode? blend,
    Adjustments? adjustments,
  }) => LayerInfo(
    id: id ?? l.id,
    name: name ?? l.name,
    visible: visible ?? l.visible,
    opacity: opacity ?? l.opacity,
    blend: blend ?? l.blend,
    adjustments: adjustments ?? l.adjustments,
  );

  @override
  DocInfo info() => DocInfo(
    width: width,
    height: height,
    layers: List.unmodifiable(layers),
    activeLayer: active,
    canUndo: _undo.isNotEmpty,
    canRedo: _redo.isNotEmpty,
  );

  @override
  Future<void> addLayer(Uint8List bytes, String name) => _op('addLayer', () {
    _push();
    final l = _layer(_nextId++, name);
    layers.add(l);
    active = l.id;
  });

  @override
  Future<void> duplicateLayer(int id) => _op('duplicateLayer', () {
    final i = _indexOf(id);
    _push();
    final l = _copy(layers[i], id: _nextId++, name: '${layers[i].name} copia');
    layers.insert(i + 1, l);
    active = l.id;
  });

  @override
  Future<void> removeLayer(int id) => _op('removeLayer', () {
    if (layers.length < 2) throw AnyhowException('no se puede eliminar la única capa');
    final i = _indexOf(id);
    _push();
    layers.removeAt(i);
    if (active == id) active = layers[(i - 1).clamp(0, layers.length - 1)].id;
  });

  @override
  Future<void> moveLayer(int id, int toIndex) => _op('moveLayer:$id:$toIndex', () {
    final i = _indexOf(id);
    _push();
    final l = layers.removeAt(i);
    layers.insert(toIndex, l);
  });

  @override
  Future<void> setActive(int id) => _op('setActive:$id', () {
    _indexOf(id);
    active = id;
  });

  @override
  Future<void> setVisible(int id, bool visible) => _op('setVisible:$id:$visible', () {
    _push();
    _replace(id, (l) => _copy(l, visible: visible));
  });

  @override
  Future<void> setBlend(int id, BlendMode blend) => _op('setBlend:$id:${blend.name}', () {
    _push();
    _replace(id, (l) => _copy(l, blend: blend));
  });

  @override
  Future<void> setOpacity(int id, double opacity, {required bool commit}) =>
      _op('setOpacity:$commit', () {
        if (commit) {
          _push();
        } else {
          _beforeDrag ??= _snap();
        }
        _replace(id, (l) => _copy(l, opacity: opacity));
      });

  @override
  Future<void> setAdjustments(int id, Adjustments adjustments, {required bool commit}) =>
      _op('setAdjustments:$commit', () {
        adjustmentCalls.add((adjustments, commit));
        if (commit) {
          _push();
        } else {
          _beforeDrag ??= _snap();
        }
        _replace(id, (l) => _copy(l, adjustments: adjustments));
      });

  @override
  Future<void> rotate90({required bool clockwise}) => _op('rotate90:$clockwise', () {
    _push();
    final w = width;
    width = height;
    height = w;
  });

  @override
  Future<void> flip({required bool horizontal}) => _op('flip:$horizontal', _push);

  @override
  Future<void> crop(int x, int y, int width, int height) =>
      _op('crop:$x,$y,$width,$height', () {
        _push();
        this.width = width;
        this.height = height;
      });

  @override
  Future<void> undo() => _op('undo', () {
    _redo.add(_snap());
    _restore(_undo.removeLast());
  });

  @override
  Future<void> redo() => _op('redo', () {
    _undo.add(_snap());
    _restore(_redo.removeLast());
  });

  @override
  Future<PreviewImage> renderPreview(int maxSide) => _op('render', () {
    renders++;
    final scale = 240 / (width > height ? width : height);
    return PreviewImage(
      width: (width * scale).round().clamp(1, 240),
      height: (height * scale).round().clamp(1, 240),
      rgba: Uint8List(0),
    );
  });

  @override
  Future<Uint8List> export(ExportFormat format, int quality) =>
      _op('export:${format.name}:$quality', () => Uint8List.fromList([1, 2, 3]));

  @override
  Future<void> removeBackground(String modelPath) =>
      _op('removeBackground:$modelPath', _push);

  @override
  void dispose() => disposed = true;
}

class FakeEngine implements PhotoEngine {
  FakeEngine({this.width = 1200, this.height = 800, this.opDelay});

  final int width;
  final int height;
  final Duration? opDelay;
  final docs = <FakeDocument>[];
  FakeDocument get doc => docs.last;

  bool modelInstalled = false;
  int downloads = 0;

  /// Controls the download stream; created on each download.
  StreamController<DownloadProgress>? download;

  static final model = ModelInfo(
    name: 'Segmentador de prueba',
    license: 'Apache-2.0',
    sizeBytes: BigInt.from(44 * 1024 * 1024),
  );

  @override
  Future<EditorDocument> open(Uint8List bytes, String name) async {
    if (bytes.isEmpty) throw AnyhowException('formato de imagen no reconocido');
    final d = FakeDocument(width, height, name, opDelay: opDelay);
    docs.add(d);
    return d;
  }

  @override
  ModelInfo backgroundModel() => model;

  @override
  String? backgroundModelPath(String dir) =>
      modelInstalled ? '$dir/modelo.onnx' : null;

  @override
  Stream<DownloadProgress> downloadBackgroundModel(String dir) {
    downloads++;
    download = StreamController<DownloadProgress>();
    return download!.stream;
  }

  @override
  Future<void> deleteBackgroundModel(String dir) async => modelInstalled = false;
}

class SavedFile {
  SavedFile(this.fileName, this.mimeType, this.extension, this.bytes);

  final String fileName;
  final String mimeType;
  final String extension;
  final Uint8List bytes;
}

class FakeServices implements PlatformServices {
  FakeServices({this.tipsSeen = true});

  bool tipsSeen;
  final picks = <PickedImage?>[];
  final saved = <SavedFile>[];
  final flags = <String, bool>{};

  @override
  Future<PickedImage?> pickImage({String? dialogTitle}) async =>
      picks.isEmpty
          ? PickedImage(name: 'foto.jpg', bytes: Uint8List.fromList([1]))
          : picks.removeAt(0);

  @override
  Future<String?> saveImage({
    required Uint8List bytes,
    required String fileName,
    required String mimeType,
    required String extension,
  }) async {
    saved.add(SavedFile(fileName, mimeType, extension, bytes));
    return 'C:/Users/demo/Pictures/$fileName';
  }

  @override
  Future<String> modelDirectory() async => '/soporte/models';

  @override
  Future<bool> readFlag(String key) async => flags[key] ?? tipsSeen;

  @override
  Future<void> writeFlag(String key, bool value) async => flags[key] = value;
}

/// Decoder that needs no real pixels: paints a landscape-like gradient.
Future<ui.Image> fakeDecoder(PreviewImage p) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final rect = ui.Rect.fromLTWH(0, 0, p.width.toDouble(), p.height.toDouble());
  canvas.drawRect(
    rect,
    ui.Paint()
      ..shader = ui.Gradient.linear(rect.topCenter, rect.bottomCenter, const [
        ui.Color(0xFF3F6FA8),
        ui.Color(0xFFE9B77E),
        ui.Color(0xFF2E3B2C),
      ], const [0, 0.62, 0.63]),
  );
  canvas.drawCircle(
    ui.Offset(p.width * 0.7, p.height * 0.42),
    p.height * 0.12,
    ui.Paint()..color = const ui.Color(0xFFFFE3B0),
  );
  final path = ui.Path()
    ..moveTo(0, p.height * 0.7)
    ..lineTo(p.width * 0.3, p.height * 0.45)
    ..lineTo(p.width * 0.55, p.height * 0.68)
    ..lineTo(p.width * 0.8, p.height * 0.5)
    ..lineTo(p.width.toDouble(), p.height * 0.66)
    ..lineTo(p.width.toDouble(), p.height.toDouble())
    ..lineTo(0, p.height.toDouble())
    ..close();
  canvas.drawPath(path, ui.Paint()..color = const ui.Color(0xFF243127));
  return recorder.endRecording().toImageSync(p.width, p.height);
}
