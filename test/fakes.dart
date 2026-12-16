import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:vora/src/engine/engine.dart';
import 'package:vora/src/services/platform_services.dart';
import 'package:vora/src/services/project_store.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';

class _Snapshot {
  _Snapshot(this.width, this.height, this.layers, this.active);

  final int width;
  final int height;
  final List<LayerInfo> layers;
  final int active;
}

LayerInfo fakeLayer(
  int id,
  String name, {
  int x = 0,
  int y = 0,
  int width = 100,
  int height = 100,
  double scale = 1,
  TextSpec? text,
}) => LayerInfo(
  id: id,
  name: name,
  visible: true,
  opacity: 1,
  blend: BlendMode.normal,
  adjustments: AdjustmentsX.neutral,
  kind: text == null ? LayerKind.image : LayerKind.text,
  x: x,
  y: y,
  width: width,
  height: height,
  scale: scale,
  text: text,
);

/// In-memory document that records every call.
class FakeDocument implements EditorDocument {
  FakeDocument(
    this.engine,
    this.width,
    this.height,
    String name, {
    this.opDelay,
  }) : layers = [fakeLayer(1, name, width: width, height: height)],
       active = 1;

  final FakeEngine engine;
  int width;
  int height;
  List<LayerInfo> layers;
  int active;
  int _nextId = 2;
  int revision = 0;
  DocRect? selection;

  /// Simulated engine latency for every async call.
  final Duration? opDelay;

  final calls = <String>[];
  final adjustmentCalls = <(Adjustments, bool)>[];
  final strokes = <(List<DocPoint>, BrushSettings, bool)>[];
  final polygons = <List<DocPoint>>[];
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
    revision++;
  }

  void _live() {
    _beforeDrag ??= _snap();
    revision++;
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

  static LayerInfo copy(
    LayerInfo l, {
    String? name,
    int? id,
    bool? visible,
    double? opacity,
    BlendMode? blend,
    Adjustments? adjustments,
    int? x,
    int? y,
    int? width,
    int? height,
    double? scale,
    TextSpec? text,
  }) => LayerInfo(
    id: id ?? l.id,
    name: name ?? l.name,
    visible: visible ?? l.visible,
    opacity: opacity ?? l.opacity,
    blend: blend ?? l.blend,
    adjustments: adjustments ?? l.adjustments,
    kind: l.kind,
    x: x ?? l.x,
    y: y ?? l.y,
    width: width ?? l.width,
    height: height ?? l.height,
    scale: scale ?? l.scale,
    text: text ?? l.text,
  );

  LayerInfo get activeLayer => layers[_indexOf(active)];

  @override
  DocInfo info() => DocInfo(
    width: width,
    height: height,
    layers: List.unmodifiable(layers),
    activeLayer: active,
    canUndo: _undo.isNotEmpty,
    canRedo: _redo.isNotEmpty,
    selection: selection,
    revision: revision,
  );

  @override
  Future<void> addLayer(Uint8List bytes, String name) => _op('addLayer', () {
    _push();
    final l = fakeLayer(
      _nextId++,
      name,
      x: (width - 400) ~/ 2,
      y: (height - 300) ~/ 2,
      width: 400,
      height: 300,
    );
    layers.add(l);
    active = l.id;
  });

  @override
  Future<void> addEmptyLayer() => _op('addEmptyLayer', () {
    _push();
    final l = fakeLayer(
      _nextId++,
      'Capa ${_nextId - 1}',
      width: width,
      height: height,
    );
    layers.add(l);
    active = l.id;
  });

  static (int, int) textSize(TextSpec s) {
    final lines = s.content.split('\n');
    final longest = lines.map((l) => l.length).fold(1, (a, b) => a > b ? a : b);
    return (
      (longest * s.size * 0.6).round(),
      (lines.length * s.size * 1.2).round(),
    );
  }

  @override
  Future<void> addTextLayer(TextSpec spec) => _op('addTextLayer', () {
    _push();
    final (w, h) = textSize(spec);
    final l = fakeLayer(
      _nextId++,
      spec.content.split('\n').first,
      x: (width - w) ~/ 2,
      y: (height - h) ~/ 2,
      width: w,
      height: h,
      text: spec,
    );
    layers.add(l);
    active = l.id;
  });

  @override
  Future<void> setText(int id, TextSpec spec, {required bool commit}) =>
      _op('setText:$commit', () {
        commit ? _push() : _live();
        final (w, h) = textSize(spec);
        _replace(id, (l) {
          final cx = l.x + l.width * l.scale / 2;
          final cy = l.y + l.height * l.scale / 2;
          return copy(
            l,
            text: spec,
            name: spec.content.split('\n').first,
            width: w,
            height: h,
            x: (cx - w * l.scale / 2).round(),
            y: (cy - h * l.scale / 2).round(),
          );
        });
      });

  @override
  Future<void> duplicateLayer(int id) => _op('duplicateLayer', () {
    final i = _indexOf(id);
    _push();
    final l = copy(layers[i], id: _nextId++, name: '${layers[i].name} copia');
    layers.insert(i + 1, l);
    active = l.id;
  });

  @override
  Future<void> removeLayer(int id) => _op('removeLayer', () {
    if (layers.length < 2) {
      throw AnyhowException('no se puede eliminar la única capa');
    }
    final i = _indexOf(id);
    _push();
    layers.removeAt(i);
    if (active == id) active = layers[(i - 1).clamp(0, layers.length - 1)].id;
  });

  @override
  Future<void> moveLayer(int id, int toIndex) =>
      _op('moveLayer:$id:$toIndex', () {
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
  Future<void> setVisible(int id, bool visible) =>
      _op('setVisible:$id:$visible', () {
        _push();
        _replace(id, (l) => copy(l, visible: visible));
      });

  @override
  Future<void> setBlend(int id, BlendMode blend) =>
      _op('setBlend:$id:${blend.name}', () {
        _push();
        _replace(id, (l) => copy(l, blend: blend));
      });

  @override
  Future<void> setOpacity(int id, double opacity, {required bool commit}) =>
      _op('setOpacity:$commit', () {
        commit ? _push() : _live();
        _replace(id, (l) => copy(l, opacity: opacity));
      });

  @override
  Future<void> setAdjustments(
    int id,
    Adjustments adjustments, {
    required bool commit,
  }) => _op('setAdjustments:$commit', () {
    adjustmentCalls.add((adjustments, commit));
    commit ? _push() : _live();
    _replace(id, (l) => copy(l, adjustments: adjustments));
  });

  @override
  Future<void> setLayerPosition(int id, int x, int y, {required bool commit}) =>
      _op('setLayerPosition:$commit', () {
        commit ? _push() : _live();
        _replace(id, (l) => copy(l, x: x, y: y));
      });

  @override
  Future<void> setLayerScale(int id, double scale, {required bool commit}) =>
      _op('setLayerScale:$commit', () {
        commit ? _push() : _live();
        _replace(id, (l) {
          final cx = l.x + l.width * l.scale / 2;
          final cy = l.y + l.height * l.scale / 2;
          return copy(
            l,
            scale: scale,
            x: (cx - l.width * scale / 2).round(),
            y: (cy - l.height * scale / 2).round(),
          );
        });
      });

  @override
  Future<void> rotate90({required bool clockwise}) =>
      _op('rotate90:$clockwise', () {
        _push();
        selection = null;
        final w = width;
        width = height;
        height = w;
      });

  @override
  Future<void> flip({required bool horizontal}) => _op('flip:$horizontal', () {
    _push();
    selection = null;
  });

  @override
  Future<void> crop(int x, int y, int width, int height) =>
      _op('crop:$x,$y,$width,$height', () {
        _push();
        selection = null;
        this.width = width;
        this.height = height;
      });

  String _r(DocRect r) => '${r.x},${r.y},${r.width},${r.height}';

  @override
  Future<void> selectRect(DocRect rect, SelectionMode mode) =>
      _op('selectRect:${_r(rect)}:${mode.name}', () => selection = rect);

  @override
  Future<void> selectEllipse(DocRect rect, SelectionMode mode) =>
      _op('selectEllipse:${_r(rect)}:${mode.name}', () => selection = rect);

  @override
  Future<void> selectPolygon(List<DocPoint> points, SelectionMode mode) =>
      _op('selectPolygon:${mode.name}', () {
        polygons.add(points);
        var l = double.infinity, t = double.infinity, r = -1.0, b = -1.0;
        for (final p in points) {
          if (p.x < l) l = p.x;
          if (p.y < t) t = p.y;
          if (p.x > r) r = p.x;
          if (p.y > b) b = p.y;
        }
        selection = DocRect(
          x: l.round(),
          y: t.round(),
          width: (r - l).round(),
          height: (b - t).round(),
        );
      });

  @override
  Future<void> selectWand(
    int x,
    int y, {
    required int tolerance,
    required bool contiguous,
    required SelectionMode mode,
  }) => _op('selectWand:$x,$y:$tolerance:$contiguous:${mode.name}', () {
    selection = DocRect(x: 0, y: 0, width: width, height: height ~/ 2);
  });

  @override
  Future<void> selectAll() => _op('selectAll', () {
    selection = DocRect(x: 0, y: 0, width: width, height: height);
  });

  @override
  Future<void> invertSelection() => _op('invertSelection', () {
    selection = DocRect(x: 0, y: 0, width: width, height: height);
  });

  @override
  Future<void> featherSelection(double radius) =>
      _op('featherSelection:${radius.round()}', () {});

  @override
  Future<void> deselect() => _op('deselect', () => selection = null);

  @override
  Future<PreviewImage?> selectionMask(int maxSide) => _op('selectionMask', () {
    final s = selection;
    if (s == null) return null;
    // Encodes the bounds as fractions so [fakeDecoder] can draw them.
    int f(int v, int of) => (v / of * 255).round().clamp(0, 255);
    final p = _previewSize();
    return PreviewImage(
      width: p.$1,
      height: p.$2,
      rgba: Uint8List.fromList([
        f(s.x, width),
        f(s.y, height),
        f(s.width, width),
        f(s.height, height),
      ]),
    );
  });

  @override
  Future<void> deleteSelection() => _op('deleteSelection', _push);

  @override
  Future<void> copySelectionToLayer() => _op('copySelectionToLayer', () {
    _push();
    final l = fakeLayer(_nextId++, 'Selección', width: width, height: height);
    layers.add(l);
    active = l.id;
  });

  @override
  Future<void> paintStroke(
    List<DocPoint> points,
    BrushSettings brush, {
    required bool erase,
  }) => _op('paintStroke:$erase', () {
    if (activeLayer.kind == LayerKind.text) {
      throw AnyhowException('no se puede pintar en una capa de texto');
    }
    strokes.add((points, brush, erase));
    _push();
  });

  /// Recorded retouch calls: (kind, points, brush, dx, dy).
  final retouches = <(String, List<DocPoint>, BrushSettings, double, double)>[];
  final effects = <(RetouchEffect, double, int)>[];
  final aiErases = <(List<Stroke>, String)>[];

  void _imageOnly() {
    if (activeLayer.kind == LayerKind.text) {
      throw AnyhowException('la capa activa es de texto');
    }
  }

  @override
  Future<void> cloneStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double sourceDx,
    double sourceDy,
  ) => _op('cloneStroke', () {
    _imageOnly();
    retouches.add(('clone', points, brush, sourceDx, sourceDy));
    _push();
  });

  @override
  Future<void> healStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double sourceDx,
    double sourceDy,
  ) => _op('healStroke', () {
    _imageOnly();
    retouches.add(('heal', points, brush, sourceDx, sourceDy));
    _push();
  });

  @override
  Future<void> effectStroke(
    List<DocPoint> points,
    BrushSettings brush,
    RetouchEffect effect,
    double strength,
  ) => _op('effectStroke:${effect.name}', () {
    _imageOnly();
    effects.add((effect, strength, points.length));
    _push();
  });

  @override
  Future<void> applyEffectToSelection(RetouchEffect effect, double strength) =>
      _op('applyEffectToSelection:${effect.name}', () {
        _imageOnly();
        if (selection == null) throw AnyhowException('no hay selección');
        effects.add((effect, strength, 0));
        _push();
      });

  /// Histogram returned by the fake: a ramp.
  Uint32List histogramData = Uint32List.fromList(
    List.generate(256, (i) => i * 10),
  );

  @override
  Future<Uint32List> histogram(int id) => _op('histogram:$id', () {
    _indexOf(id);
    return histogramData;
  });

  @override
  Future<void> eraseWithAi(List<Stroke> strokes, String modelPath) =>
      _op('eraseWithAi:${strokes.length}:$modelPath', () {
        _imageOnly();
        if (strokes.isEmpty && selection == null) {
          throw AnyhowException('no hay nada que borrar');
        }
        aiErases.add((strokes, modelPath));
        _push();
      });

  /// Every smartSelect call with its points.
  final smartCalls = <List<SmartPoint>>[];

  @override
  Future<void> smartSelect(List<SmartPoint> points, String modelPath) =>
      _op('smartSelect:${points.length}', () {
        smartCalls.add(List.of(points));
        final inc = points.where((p) => p.include).toList();
        if (inc.isEmpty) {
          selection = null;
          return;
        }
        final x = inc.map((p) => p.x).reduce((a, b) => a < b ? a : b);
        final y = inc.map((p) => p.y).reduce((a, b) => a < b ? a : b);
        selection = DocRect(
          x: (x - 50).round().clamp(0, width),
          y: (y - 50).round().clamp(0, height),
          width: 100,
          height: 100,
        );
      });

  @override
  Future<void> upscale(int factor, String modelPath) async {
    calls.add('upscale:$factor');
    final gate = engine.upscaleGate;
    if (gate != null) await gate.future;
    if (engine.cancelRequested) {
      engine.cancelRequested = false;
      throw AnyhowException('operación cancelada');
    }
    _push();
    width *= factor;
    height *= factor;
  }

  /// Depth blur preview state: (strength, focus) while uncommitted.
  (double, DocPoint?)? depthPreview;
  final depthCalls = <(double, DocPoint?, bool)>[];

  @override
  Future<void> depthBlur(
    double strength,
    DocPoint? focus, {
    required bool commit,
    required String modelPath,
  }) => _op('depthBlur:$commit', () {
    _imageOnly();
    depthCalls.add((strength, focus, commit));
    if (commit) {
      depthPreview = null;
      _push();
    } else {
      depthPreview = (strength, focus);
      revision++;
    }
  });

  @override
  Future<void> cancelDepthBlur() => _op('cancelDepthBlur', () {
    if (depthPreview != null) revision++;
    depthPreview = null;
  });

  @override
  Future<void> addDepthLayer(String modelPath) => _op('addDepthLayer', () {
    _imageOnly();
    _push();
    final l = fakeLayer(_nextId++, 'Profundidad', width: width, height: height);
    layers.add(l);
    active = l.id;
  });

  @override
  Future<void> undo() => _op('undo', () {
    _redo.add(_snap());
    _restore(_undo.removeLast());
    revision++;
  });

  @override
  Future<void> redo() => _op('redo', () {
    _undo.add(_snap());
    _restore(_redo.removeLast());
    revision++;
  });

  (int, int) _previewSize() {
    final scale = 240 / (width > height ? width : height);
    return (
      (width * scale).round().clamp(1, 240),
      (height * scale).round().clamp(1, 240),
    );
  }

  @override
  Future<PreviewImage> renderPreview(int maxSide) => _op('render', () {
    renders++;
    final p = _previewSize();
    return PreviewImage(width: p.$1, height: p.$2, rgba: Uint8List(0));
  });

  @override
  Future<Uint8List> export(ExportFormat format, int quality) => _op(
    'export:${format.name}:$quality',
    () => Uint8List.fromList([1, 2, 3]),
  );

  @override
  Future<void> removeBackground(String modelPath) =>
      _op('removeBackground:$modelPath', _push);

  @override
  Future<Uint8List> saveProject() => _op('saveProject', () {
    final key = 'proyecto-${engine._saved.length}';
    engine._saved[key] = _snap();
    return Uint8List.fromList(utf8.encode(key));
  });

  @override
  Future<Uint8List> thumbnail(int maxSide) =>
      _op('thumbnail', () => Uint8List.fromList([0x89, 0x50]));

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
  final _saved = <String, _Snapshot>{};

  /// Installed models.
  final installed = <AiKind>{};

  /// Background model installed (kept for older tests).
  bool get modelInstalled => installed.contains(AiKind.background);
  set modelInstalled(bool v) => v
      ? installed.add(AiKind.background)
      : installed.remove(AiKind.background);

  int downloads = 0;
  AiKind? lastDownload;
  final deleted = <AiKind>[];

  /// Controls the download stream; created on each download.
  StreamController<DownloadProgress>? download;

  static final model = ModelInfo(
    name: 'Segmentador de prueba',
    license: 'Apache-2.0',
    sizeBytes: BigInt.from(44 * 1024 * 1024),
  );

  static final eraser = ModelInfo(
    name: 'Rellenador de prueba',
    license: 'Apache-2.0',
    sizeBytes: BigInt.from(200 * 1024 * 1024),
  );

  @override
  Future<EditorDocument> open(Uint8List bytes, String name) async {
    if (bytes.isEmpty) throw AnyhowException('formato de imagen no reconocido');
    final d = FakeDocument(this, width, height, name, opDelay: opDelay);
    docs.add(d);
    return d;
  }

  /// Builds project bytes that [openProject] understands, for seeding stores.
  Uint8List seedProject(String name, {int width = 800, int height = 600}) {
    final key = 'semilla-${_saved.length}';
    _saved[key] = _Snapshot(width, height, [
      fakeLayer(1, name, width: width, height: height),
    ], 1);
    return Uint8List.fromList(utf8.encode(key));
  }

  @override
  Future<EditorDocument> openProject(Uint8List bytes) async {
    final snap = _saved[utf8.decode(bytes, allowMalformed: true)];
    if (snap == null) throw AnyhowException('el proyecto está dañado');
    final d = FakeDocument(this, snap.width, snap.height, '', opDelay: opDelay);
    d._restore(snap);
    d._nextId = snap.layers.fold(0, (a, l) => l.id > a ? l.id : a) + 1;
    docs.add(d);
    return d;
  }

  @override
  ModelInfo modelInfo(AiKind m) => switch (m) {
    AiKind.background => model,
    AiKind.eraser => eraser,
    AiKind.segment => ModelInfo(
      name: 'Segmentador interactivo',
      license: 'Apache-2.0',
      sizeBytes: BigInt.from(40 * 1024 * 1024),
    ),
    AiKind.upscale => ModelInfo(
      name: 'Ampliador de prueba',
      license: 'BSD-3-Clause',
      sizeBytes: BigInt.from(64 * 1024 * 1024),
    ),
    AiKind.depth => ModelInfo(
      name: 'Profundidad de prueba',
      license: 'Apache-2.0',
      sizeBytes: BigInt.from(100 * 1024 * 1024),
    ),
  };

  @override
  String? modelPath(AiKind m, String dir) => installed.contains(m)
      ? switch (m) {
          AiKind.background => '$dir/modelo.onnx',
          AiKind.eraser => '$dir/borrador.onnx',
          _ => '$dir/${m.name}.onnx',
        }
      : null;

  @override
  Stream<DownloadProgress> downloadModel(AiKind m, String dir) {
    downloads++;
    lastDownload = m;
    download = StreamController<DownloadProgress>();
    return download!.stream;
  }

  @override
  Future<void> deleteModel(AiKind m, String dir) async {
    deleted.add(m);
    installed.remove(m);
  }

  /// When set, upscale waits for it to complete.
  Completer<void>? upscaleGate;
  double progress = 0;
  bool cancelRequested = false;
  int cancels = 0;

  @override
  double aiProgress() => progress;

  @override
  void aiCancel() {
    cancels++;
    cancelRequested = true;
    upscaleGate?.complete();
    upscaleGate = null;
  }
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
  Future<PickedImage?> pickImage({String? dialogTitle}) async => picks.isEmpty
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

class FakeProjectStore implements ProjectStore {
  final entries = <String, ProjectEntry>{};
  final data = <String, Uint8List>{};
  Uint8List? autosaveData;
  AutosaveInfo? autosaveInfo;
  int autosaveWrites = 0;
  int _next = 1;
  DateTime now = DateTime(2026, 12, 15, 10, 30);

  void seed(String name, Uint8List bytes, {DateTime? modified}) {
    final id = 'p${_next++}';
    entries[id] = ProjectEntry(
      id: id,
      name: name,
      modified: modified ?? now,
      width: 800,
      height: 600,
    );
    data[id] = bytes;
  }

  @override
  Future<List<ProjectEntry>> list() async =>
      entries.values.toList()..sort((a, b) => b.modified.compareTo(a.modified));

  @override
  Future<ProjectEntry> save({
    String? id,
    required String name,
    required Uint8List data,
    required Uint8List thumbnail,
    required int width,
    required int height,
  }) async {
    final pid = id ?? 'p${_next++}';
    final e = ProjectEntry(
      id: pid,
      name: name,
      modified: now,
      width: width,
      height: height,
      thumbnail: thumbnail,
    );
    entries[pid] = e;
    this.data[pid] = data;
    return e;
  }

  @override
  Future<Uint8List> load(String id) async => data[id]!;

  @override
  Future<ProjectEntry> rename(String id, String name) async =>
      entries[id] = entries[id]!.copyWith(name: name);

  @override
  Future<void> delete(String id) async {
    entries.remove(id);
    data.remove(id);
  }

  @override
  Future<void> writeAutosave(Uint8List data, AutosaveInfo info) async {
    autosaveWrites++;
    autosaveData = data;
    autosaveInfo = info;
  }

  @override
  Future<AutosaveInfo?> readAutosaveInfo() async => autosaveInfo;

  @override
  Future<Uint8List?> readAutosaveData() async => autosaveData;

  @override
  Future<void> clearAutosave() async {
    autosaveData = null;
    autosaveInfo = null;
  }
}

/// Decoder that needs no real pixels: paints a landscape-like gradient, or a
/// white rectangle for fake selection masks.
Future<ui.Image> fakeDecoder(PreviewImage p) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final w = p.width.toDouble(), h = p.height.toDouble();
  if (p.rgba.length == 4) {
    final r = p.rgba;
    canvas.drawRect(
      ui.Rect.fromLTWH(
        r[0] / 255 * w,
        r[1] / 255 * h,
        r[2] / 255 * w,
        r[3] / 255 * h,
      ),
      ui.Paint()..color = const ui.Color(0xFFFFFFFF),
    );
    return recorder.endRecording().toImageSync(p.width, p.height);
  }
  final rect = ui.Rect.fromLTWH(0, 0, w, h);
  canvas.drawRect(
    rect,
    ui.Paint()
      ..shader = ui.Gradient.linear(
        rect.topCenter,
        rect.bottomCenter,
        const [
          ui.Color(0xFF3F6FA8),
          ui.Color(0xFFE9B77E),
          ui.Color(0xFF2E3B2C),
        ],
        const [0, 0.62, 0.63],
      ),
  );
  canvas.drawCircle(
    ui.Offset(w * 0.7, h * 0.42),
    h * 0.12,
    ui.Paint()..color = const ui.Color(0xFFFFE3B0),
  );
  final path = ui.Path()
    ..moveTo(0, h * 0.7)
    ..lineTo(w * 0.3, h * 0.45)
    ..lineTo(w * 0.55, h * 0.68)
    ..lineTo(w * 0.8, h * 0.5)
    ..lineTo(w, h * 0.66)
    ..lineTo(w, h)
    ..lineTo(0, h)
    ..close();
  canvas.drawPath(path, ui.Paint()..color = const ui.Color(0xFF243127));
  return recorder.endRecording().toImageSync(p.width, p.height);
}
