import 'dart:typed_data';

import 'package:estudio_foto/src/editor/editor_controller.dart';
import 'package:estudio_foto/src/editor/errors.dart';
import 'package:estudio_foto/src/editor/preview_decoder.dart';
import 'package:estudio_foto/src/engine/engine.dart';
import 'package:estudio_foto/src/services/platform_services.dart';
import 'package:estudio_foto/src/ui/background_removal.dart';
import 'package:estudio_foto/src/ui/crop.dart';
import 'package:estudio_foto/src/ui/curve_editor.dart';
import 'package:flutter/painting.dart' show Size, Rect;
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('premultiply leaves opaque pixels alone and scales the rest', () {
    final opaque = Uint8List.fromList([10, 20, 30, 255]);
    expect(identical(premultiply(opaque), opaque), isTrue);
    final half = premultiply(Uint8List.fromList([200, 100, 0, 128, 9, 9, 9, 255]));
    expect(half.sublist(0, 4), [100, 50, 0, 128]);
    expect(half.sublist(4), [9, 9, 9, 255]);
  });

  test('curve evaluation is identity for two points and monotone', () {
    expect(evaluateCurve(identityCurve, 0.3), closeTo(0.3, 1e-9));
    const s = [
      CurvePoint(x: 0, y: 0),
      CurvePoint(x: 0.5, y: 0.7),
      CurvePoint(x: 1, y: 1),
    ];
    var prev = -1.0;
    for (var i = 0; i <= 100; i++) {
      final y = evaluateCurve(s, i / 100);
      expect(y, greaterThanOrEqualTo(prev));
      prev = y;
    }
    expect(evaluateCurve(s, 0.5), closeTo(0.7, 1e-9));
  });

  test('crop presets fit the largest centred rect', () {
    final c = CropController(const Size(1200, 800));
    c.setPreset(aspectPresets[3]); // 16:9
    expect(c.pixelRect, (0, 63, 1200, 675));
    c.setPreset(aspectPresets[2]); // 4:5
    expect(c.pixelRect, (280, 0, 640, 800));
    c.rect = const Rect.fromLTWH(0, 0, 1200, 800);
    expect(c.isFullImage, isTrue);
  });

  test('errors are described without noise', () {
    expect(describeError(AnyhowException('falta el archivo\nbacktrace...')), 'falta el archivo');
    expect(describeError(Exception('algo')), 'algo');
    expect(formatBytes(BigInt.from(176 * 1024 * 1024)), '176 MB');
  });

  test('controller coalesces live updates and keeps one call in flight', () async {
    final engine = FakeEngine(opDelay: const Duration(milliseconds: 5));
    final c = EditorController(
      engine: engine,
      services: FakeServices(),
      decoder: fakeDecoder,
    );
    await c.openImage(PickedImage(name: 'a.png', bytes: Uint8List.fromList([1])));
    await c.idle();
    final doc = engine.doc;
    final id = c.activeLayer!.id;
    for (var i = 1; i <= 30; i++) {
      c.setAdjustments(id, AdjustmentsX.neutral.copyWith(brightness: i.toDouble()), commit: false);
    }
    await c.setAdjustments(id, AdjustmentsX.neutral.copyWith(brightness: 30), commit: true);
    await c.idle();
    final live = doc.adjustmentCalls.where((x) => !x.$2).toList();
    expect(live.length, lessThanOrEqualTo(2));
    expect(doc.adjustmentCalls.last.$1.brightness, 30);
    expect(doc.adjustmentCalls.last.$2, isTrue);
    expect(doc.maxInFlight, 1);
    expect(c.info!.layers.single.adjustments.brightness, 30);
    c.dispose();
    expect(doc.disposed, isTrue);
  });
}
