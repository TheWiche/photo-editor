import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:estudio_foto/src/engine/engine.dart';
import 'package:estudio_foto/src/engine/rust_engine.dart';
import 'package:estudio_foto/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Drives the real Rust engine through the Dart bindings.
/// Pass --dart-define=MODEL_DIR=... to also run background removal.
const modelDir = String.fromEnvironment('MODEL_DIR');

Future<Uint8List> samplePng() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 640, 480), Paint()..color = const Color(0xFF3A7BD5));
  canvas.drawCircle(const Offset(320, 240), 140, Paint()..color = const Color(0xFFE8A33D));
  final image = await recorder.endRecording().toImage(640, 480);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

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
  }, skip: modelDir.isEmpty || !Directory(modelDir).existsSync());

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
  }, skip: modelDir.isEmpty || !Directory(modelDir).existsSync());
}
