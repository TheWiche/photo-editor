import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:vora/src/engine/engine.dart';
import 'package:vora/src/engine/rust_engine.dart';
import 'package:vora/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

/// Drives the real Rust engine through the Dart bindings.
/// Pass `--dart-define=MODEL_DIR=dir` (a folder with the models) to also run the AI features, or
/// `MODEL_DIR=download` to download them first (real download into the app's model folder).
const modelDirArg = String.fromEnvironment('MODEL_DIR');
const skipModels = modelDirArg == '';
late String modelDir;

Future<Uint8List> samplePng({int width = 640, int height = 480}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final sx = width / 640, sy = height / 480;
  canvas.scale(sx, sy);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 640, 480), Paint()..color = const Color(0xFF3A7BD5));
  canvas.drawCircle(const Offset(320, 240), 140, Paint()..color = const Color(0xFFE8A33D));
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// Stripes everywhere (so any blur shows) with a striped disc in the middle.
Future<Uint8List> stripedPng({int width = 640, int height = 480}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(width / 640, height / 480);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 640, 480), Paint()..color = const Color(0xFF2E5E8C));
  final light = Paint()..color = const Color(0xFFD8E4F0);
  for (var x = 0.0; x < 640; x += 12) {
    canvas.drawRect(Rect.fromLTWH(x, 0, 5, 480), light);
  }
  canvas.drawCircle(const Offset(320, 260), 130, Paint()..color = const Color(0xFFC0392B));
  final dark = Paint()..color = const Color(0xFF3B0D08);
  for (var y = 130.0; y < 390; y += 10) {
    canvas.drawRect(Rect.fromLTWH(250, y, 140, 4), dark);
  }
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// Downloads the models (a no-op apart from the checksum when they are already there).
Future<void> prepareModels() async {
  if (modelDirArg == 'download') {
    final base = await getApplicationSupportDirectory();
    modelDir = '${base.path}${Platform.pathSeparator}models';
  } else {
    modelDir = modelDirArg;
  }
  const engine = RustPhotoEngine();
  for (final model in AiKind.values) {
    final watch = Stopwatch()..start();
    DownloadProgress? last;
    var updates = 0;
    await for (final p in engine.downloadModel(model, modelDir)) {
      // One combined progress for models made of several files.
      if (last != null) expect(p.received >= last.received, isTrue);
      expect(p.total, engine.modelInfo(model).sizeBytes);
      last = p;
      updates++;
    }
    debugPrint(
      'download $model: ${watch.elapsedMilliseconds} ms, ${last?.received} bytes, $updates updates',
    );
    expect(last?.received, engine.modelInfo(model).sizeBytes);
    expect(engine.modelPath(model, modelDir), isNotNull);
  }
}

/// Peak resident memory of the process in MB (Linux and Android only).
String peakMemory() {
  try {
    final status = File('/proc/self/status').readAsLinesSync();
    final line = status.firstWhere((l) => l.startsWith('VmHWM'));
    final kb = int.parse(RegExp(r'\d+').firstMatch(line)!.group(0)!);
    return '${kb ~/ 1024} MB';
  } catch (_) {
    return '?';
  }
}

bool samePixels(PreviewImage a, PreviewImage b) {
  if (a.width != b.width || a.height != b.height) return false;
  for (var i = 0; i < a.rgba.length; i++) {
    if (a.rgba[i] != b.rgba[i]) return false;
  }
  return true;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    if (!skipModels) await prepareModels();
  });

  testWidgets('edit, undo and export with the real engine', (tester) async {
    const engine = RustPhotoEngine();
    final doc = await engine.open(await samplePng(), 'muestra.png');
    var info = doc.info();
    expect((info.width, info.height), (640, 480));
    final id = info.activeLayer;

    await doc.setAdjustments(
      id,
      AdjustmentsX.neutral.copyWith(
        brightness: 30,
        contrast: 10,
        saturation: -20,
        levels: const Levels(black: 0.05, white: 0.95, gamma: 1.2),
      ).withBand(5, const HslShift(hue: 10, saturation: 20, lightness: 0)),
      commit: true,
    );
    await doc.crop(0, 0, 320, 240);
    await doc.rotate90(clockwise: true);
    info = doc.info();
    expect((info.width, info.height), (240, 320));
    expect(info.canUndo, isTrue);
    await doc.undo();
    expect(doc.info().width, 320);

    final preview = await doc.renderPreview(160);
    expect(preview.width, 160);
    expect(preview.rgba.length, preview.width * preview.height * 4);

    for (final format in ExportFormat.values) {
      final bytes = await doc.export(format, 90);
      expect(bytes.length, greaterThan(100), reason: '$format');
    }
  });

  testWidgets('layers, text, selection, painting and projects', (tester) async {
    const engine = RustPhotoEngine();
    final doc = await engine.open(await samplePng(), 'muestra.png');
    final base = doc.info().activeLayer;

    await doc.setLayerPosition(base, 10, 20, commit: true);
    await doc.setLayerScale(base, 0.5, commit: true);
    var layer = doc.info().layers.single;
    expect(layer.scale, closeTo(0.5, 1e-6));

    await doc.addTextLayer(
      const TextSpec(
        content: 'Hola',
        size: 48,
        color: 0xFFFFFFFF,
        bold: true,
        align: TextAlignment.center,
      ),
    );
    var info = doc.info();
    expect(info.layers, hasLength(2));
    layer = info.layers.last;
    expect(layer.kind, LayerKind.text);
    expect(layer.width, greaterThan(0));
    await doc.setText(
      layer.id,
      layer.text!.copyWith(content: 'Adiós'),
      commit: true,
    );
    expect(doc.info().layers.last.text!.content, 'Adiós');

    await doc.setActive(base);
    await doc.selectRect(
      const DocRect(x: 100, y: 100, width: 200, height: 100),
      SelectionMode.replace,
    );
    expect(doc.info().selection, isNotNull);
    final mask = await doc.selectionMask(320);
    expect(mask, isNotNull);
    expect(mask!.rgba.length, mask.width * mask.height * 4);
    await doc.featherSelection(4);
    await doc.copySelectionToLayer();
    expect(doc.info().layers, hasLength(3));
    await doc.invertSelection();
    await doc.deselect();
    expect(doc.info().selection, isNull);

    await doc.addEmptyLayer();
    await doc.paintStroke(
      const [DocPoint(x: 10, y: 10), DocPoint(x: 200, y: 150)],
      const BrushSettings(size: 20, hardness: 0.8, opacity: 1, color: 0xFFFF0000),
      erase: false,
    );
    info = doc.info();
    expect(info.canUndo, isTrue);

    final bytes = await doc.saveProject();
    final thumb = await doc.thumbnail(128);
    expect(thumb.sublist(1, 4), 'PNG'.codeUnits);
    final reopened = await engine.openProject(bytes);
    final again = reopened.info();
    expect(again.layers.map((l) => l.kind), info.layers.map((l) => l.kind));
    expect(again.layers[1].text!.content, 'Adiós');
    reopened.dispose();
    doc.dispose();
  });

  testWidgets('retouch tools and histogram', (tester) async {
    const engine = RustPhotoEngine();
    final doc = await engine.open(await samplePng(), 'muestra.png');
    final id = doc.info().activeLayer;
    final hist = await doc.histogram(id);
    expect(hist.length, 256);
    expect(hist.fold<int>(0, (a, b) => a + b), greaterThan(0));

    const brush = BrushSettings(size: 30, hardness: 0.5, opacity: 1, color: 0);
    const pts = [DocPoint(x: 100, y: 100), DocPoint(x: 200, y: 120)];
    await doc.cloneStroke(pts, brush, 150, 50);
    await doc.healStroke(pts, brush, -60, 30);
    await doc.effectStroke(pts, brush, RetouchEffect.blur, 0.8);
    await doc.effectStroke(pts, brush, RetouchEffect.pixelate, 0.5);
    await doc.selectRect(
      const DocRect(x: 10, y: 10, width: 100, height: 80),
      SelectionMode.replace,
    );
    await doc.applyEffectToSelection(RetouchEffect.pixelate, 0.7);
    expect(doc.info().canUndo, isTrue);
    doc.dispose();
  });

  testWidgets('magic eraser with the real model', (tester) async {
    const engine = RustPhotoEngine();
    final path = engine.modelPath(AiModel.eraser, modelDir);
    expect(path, isNotNull);
    final doc = await engine.open(await samplePng(), 'muestra.png');
    await doc.eraseWithAi(const [
      Stroke(points: [DocPoint(x: 300, y: 220), DocPoint(x: 340, y: 260)], size: 60),
    ], path!);
    expect(doc.info().canUndo, isTrue);
    doc.dispose();
  }, skip: skipModels);

  testWidgets('remove background with the real model', (tester) async {
    const engine = RustPhotoEngine();
    final path = engine.modelPath(AiModel.background, modelDir);
    expect(path, isNotNull);
    final doc = await engine.open(await samplePng(), 'muestra.png');
    final watch = Stopwatch()..start();
    await doc.removeBackground(path!);
    debugPrint('removeBackground: ${watch.elapsedMilliseconds} ms');
    final preview = await doc.renderPreview(640);
    int alphaAt(int x, int y) => preview.rgba[(y * preview.width + x) * 4 + 3];
    debugPrint('alpha center=${alphaAt(320, 240)} corner=${alphaAt(5, 5)}');
    expect(alphaAt(320, 240), greaterThan(alphaAt(5, 5)));
    doc.dispose();
  }, skip: skipModels);

  testWidgets('both models on a 12 MP photo, repeatedly', (tester) async {
    const engine = RustPhotoEngine();
    final eraser = engine.modelPath(AiModel.eraser, modelDir)!;
    final background = engine.modelPath(AiModel.background, modelDir)!;
    final doc = await engine.open(await samplePng(width: 4000, height: 3000), 'grande.png');
    for (var i = 0; i < 3; i++) {
      var watch = Stopwatch()..start();
      await doc.eraseWithAi([
        Stroke(points: [DocPoint(x: 1000.0 + 500 * i, y: 1400), DocPoint(x: 1400.0 + 500 * i, y: 1700)], size: 150),
        Stroke(points: [DocPoint(x: 3500, y: 200.0 + 800 * i)], size: 300),
      ], eraser);
      debugPrint('12 MP eraseWithAi $i: ${watch.elapsedMilliseconds} ms');
      watch = Stopwatch()..start();
      await doc.removeBackground(background);
      debugPrint('12 MP removeBackground $i: ${watch.elapsedMilliseconds} ms');
      await doc.undo();
    }
    expect(doc.info().canUndo, isTrue);
    doc.dispose();
  }, skip: skipModels);

  testWidgets('generic model functions', (tester) async {
    const engine = RustPhotoEngine();
    final tmp = await getTemporaryDirectory();
    final empty = await Directory(
      '${tmp.path}${Platform.pathSeparator}vora_no_models',
    ).create(recursive: true);
    for (final kind in AiKind.values) {
      final info = engine.modelInfo(kind);
      debugPrint('$kind: ${info.name}, ${info.license}, ${info.sizeBytes} bytes');
      expect(info.name, isNotEmpty);
      expect(info.license, isNotEmpty);
      expect(info.sizeBytes > BigInt.from(1000000), isTrue);
      expect(engine.modelPath(kind, empty.path), isNull);
      await engine.deleteModel(kind, empty.path);
      if (!skipModels) expect(engine.modelPath(kind, modelDir), isNotNull);
    }
    // Nothing is running: cancel and progress are harmless.
    engine.aiCancel();
    expect(engine.aiProgress(), inInclusiveRange(0.0, 1.0));
    await empty.delete(recursive: true);
  });

  testWidgets('smart selection with the real model', (tester) async {
    const engine = RustPhotoEngine();
    final path = engine.modelPath(AiKind.segment, modelDir)!;
    final doc = await engine.open(await samplePng(), 'muestra.png');
    var watch = Stopwatch()..start();
    await doc.smartSelect(const [SmartPoint(x: 320, y: 240, include: true)], path);
    debugPrint('smartSelect first click: ${watch.elapsedMilliseconds} ms');
    // The orange disc: centre (320, 240), radius 140.
    final sel = doc.info().selection!;
    debugPrint('selection: ${sel.x},${sel.y} ${sel.width}x${sel.height}');
    expect(sel.x, closeTo(180, 15));
    expect(sel.y, closeTo(100, 15));
    expect(sel.width, closeTo(280, 30));
    expect(sel.height, closeTo(280, 30));
    // Second click of the session: the image embedding is reused.
    watch = Stopwatch()..start();
    await doc.smartSelect(const [
      SmartPoint(x: 320, y: 240, include: true),
      SmartPoint(x: 30, y: 30, include: false),
    ], path);
    debugPrint('smartSelect second click: ${watch.elapsedMilliseconds} ms');
    expect(doc.info().selection, isNotNull);
    // Errors are readable and leave the selection alone.
    await expectLater(doc.smartSelect(const [], path), throwsA(anything));
    await expectLater(
      doc.smartSelect(const [SmartPoint(x: 5000, y: 10, include: true)], path),
      throwsA(anything),
    );
    expect(doc.info().selection, isNotNull);
    doc.dispose();
  }, skip: skipModels);

  testWidgets('upscale with progress and cancel', (tester) async {
    const engine = RustPhotoEngine();
    final path = engine.modelPath(AiKind.upscale, modelDir)!;
    final doc = await engine.open(await stripedPng(width: 1200, height: 900), 'grande.png');
    final before = await doc.renderPreview(300);
    final revision = doc.info().revision;
    Object? error;
    var finished = false;
    final run = () async {
      try {
        await doc.upscale(4, path);
      } catch (e) {
        error = e;
      } finally {
        finished = true;
      }
    }();
    final seen = <double>[];
    while (!finished) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final p = engine.aiProgress();
      seen.add(p);
      if (p > 0.15) {
        engine.aiCancel();
        break;
      }
    }
    await run;
    debugPrint('upscale cancel: $error; progress ${seen.take(3).toList()}..${seen.last}');
    expect(error, isNotNull);
    expect(error.toString(), contains('cancelada'));
    for (var i = 1; i < seen.length; i++) {
      expect(seen[i] >= seen[i - 1], isTrue);
    }
    expect(doc.info().width, 1200);
    expect(doc.info().revision, revision);
    expect(doc.info().canUndo, isFalse);
    expect(samePixels(await doc.renderPreview(300), before), isTrue);
    doc.dispose();

    // A complete run on a smaller document, as one undo step.
    final small = await engine.open(await stripedPng(width: 400, height: 300), 'muestra.png');
    final watch = Stopwatch()..start();
    await small.upscale(2, path);
    debugPrint('upscale 400x300 x2: ${watch.elapsedMilliseconds} ms, peak ${peakMemory()}');
    expect((small.info().width, small.info().height), (800, 600));
    expect(engine.aiProgress(), 1.0);
    await expectLater(small.upscale(3, path), throwsA(anything));
    await small.undo();
    expect(small.info().width, 400);
    small.dispose();
  }, skip: skipModels);

  testWidgets('portrait blur and depth layer with the real model', (tester) async {
    const engine = RustPhotoEngine();
    final path = engine.modelPath(AiKind.depth, modelDir)!;
    final doc = await engine.open(await stripedPng(), 'muestra.png');
    final original = await doc.renderPreview(640);

    // Preview then cancel: unchanged, no history.
    var watch = Stopwatch()..start();
    await doc.depthBlur(0.6, null, commit: false, modelPath: path);
    debugPrint('depthBlur first preview: ${watch.elapsedMilliseconds} ms');
    await doc.cancelDepthBlur();
    expect(samePixels(await doc.renderPreview(640), original), isTrue);
    expect(doc.info().canUndo, isFalse);
    await doc.cancelDepthBlur();

    // Slider drag then commit: one undo step that restores the photo.
    watch = Stopwatch()..start();
    for (final s in [0.3, 0.7, 1.0]) {
      await doc.depthBlur(s, const DocPoint(x: 320, y: 260), commit: false, modelPath: path);
    }
    debugPrint('depthBlur 3 previews: ${watch.elapsedMilliseconds} ms');
    await doc.depthBlur(1.0, const DocPoint(x: 320, y: 260), commit: true, modelPath: path);
    expect(samePixels(await doc.renderPreview(640), original), isFalse);
    expect(doc.info().canUndo, isTrue);
    await doc.undo();
    expect(samePixels(await doc.renderPreview(640), original), isTrue);
    await expectLater(
      doc.depthBlur(double.nan, null, commit: true, modelPath: path),
      throwsA(anything),
    );

    // Depth layer: a new greyscale layer that is not flat.
    final layers = doc.info().layers.length;
    await doc.addDepthLayer(path);
    expect(doc.info().layers, hasLength(layers + 1));
    final depth = await doc.renderPreview(160);
    final greys = <int>{};
    for (var i = 0; i < depth.rgba.length; i += 4) {
      expect(depth.rgba[i], depth.rgba[i + 1]);
      greys.add(depth.rgba[i]);
    }
    expect(greys.length, greaterThan(10));
    await doc.undo();
    doc.dispose();
  }, skip: skipModels);

  testWidgets('new models on a 12 MP photo', (tester) async {
    const engine = RustPhotoEngine();
    final segment = engine.modelPath(AiKind.segment, modelDir)!;
    final depth = engine.modelPath(AiKind.depth, modelDir)!;
    final upscale = engine.modelPath(AiKind.upscale, modelDir)!;
    final doc = await engine.open(await stripedPng(width: 4000, height: 3000), 'grande.png');
    for (var i = 0; i < 2; i++) {
      var watch = Stopwatch()..start();
      await doc.smartSelect(const [SmartPoint(x: 2000, y: 1625, include: true)], segment);
      debugPrint('12 MP smartSelect $i: ${watch.elapsedMilliseconds} ms');
      watch = Stopwatch()..start();
      await doc.depthBlur(0.5, null, commit: false, modelPath: depth);
      await doc.depthBlur(0.8, null, commit: true, modelPath: depth);
      debugPrint('12 MP depthBlur preview+commit $i: ${watch.elapsedMilliseconds} ms');
      await doc.undo();
      debugPrint('12 MP peak ${peakMemory()}');
    }
    doc.dispose();
    final mid = await engine.open(await stripedPng(width: 1600, height: 1200), 'medio.png');
    final watch = Stopwatch()..start();
    await mid.upscale(2, upscale);
    debugPrint('1600x1200 upscale x2: ${watch.elapsedMilliseconds} ms, peak ${peakMemory()}');
    expect(mid.info().width, 3200);
    mid.dispose();
  }, skip: skipModels);
}
