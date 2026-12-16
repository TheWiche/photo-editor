// Renders screenshots of the main screens with real fonts, for visual review.
// Only runs on demand:
//   flutter test test/screenshots_test.dart --dart-define=SCREENSHOTS=true --update-goldens
// Images are written to test/screenshots/.
import 'dart:io';

import 'package:estudio_foto/src/engine/engine.dart' show DownloadProgress;
import 'package:estudio_foto/src/services/platform_services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show pumpApp, openPhoto, desktop, phone;
import 'fakes.dart';

const enabled = bool.fromEnvironment('SCREENSHOTS');

Future<void> _loadFont(String family, List<String> paths) async {
  final loader = FontLoader(family);
  var any = false;
  for (final p in paths) {
    final f = File(p);
    if (f.existsSync()) {
      loader.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
      any = true;
    }
  }
  if (any) await loader.load();
}

Future<void> _loadFonts() async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ?? 'C:/flutter';
  final material = '$flutterRoot/bin/cache/artifacts/material_fonts';
  await _loadFont('Roboto', [
    '$material/roboto-regular.ttf',
    '$material/roboto-medium.ttf',
    '$material/roboto-bold.ttf',
  ]);
  await _loadFont('MaterialIcons', ['$material/materialicons-regular.otf']);
  await _loadFont('Segoe UI', [
    'C:/Windows/Fonts/segoeui.ttf',
    'C:/Windows/Fonts/seguisb.ttf',
    'C:/Windows/Fonts/segoeuib.ttf',
  ]);
}

Future<void> shot(WidgetTester t, String name) async {
  await t.pumpAndSettle();
  await expectLater(find.byType(MaterialApp), matchesGoldenFile('screenshots/$name.png'));
}

void main() {
  setUpAll(_loadFonts);

  testWidgets('desktop screenshots', (t) async {
    final services = FakeServices(tipsSeen: false);
    final (engine, _) = await pumpApp(t, services: services);
    await shot(t, 'desktop_1_welcome');
    await openPhoto(t);
    await shot(t, 'desktop_2_editor_tips');
    await t.tap(find.text('Entendido'));
    services.picks.add(PickedImage(name: 'logo.png', bytes: Uint8List.fromList([1])));
    await t.tap(find.text('Capas'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Añadir imagen como capa'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('blend')));
    await t.pumpAndSettle();
    await t.tap(find.text('Trama').last);
    await shot(t, 'desktop_3_layers');
    await t.tap(find.text('Ajustes').first);
    await t.pumpAndSettle();
    await t.drag(find.descendant(of: find.byKey(const ValueKey('Contraste')), matching: find.byType(Slider)), const Offset(40, 0));
    final curve = t.getRect(find.byKey(const ValueKey('curve')));
    await t.tapAt(curve.topLeft + Offset(curve.width * 0.3, curve.height * 0.62));
    await t.tapAt(curve.topLeft + Offset(curve.width * 0.7, curve.height * 0.22));
    await shot(t, 'desktop_4_adjustments');
    await t.tap(find.byTooltip('Recortar la imagen'));
    await t.pumpAndSettle();
    await t.tap(find.text('4:5'));
    await shot(t, 'desktop_5_crop');
    await t.tap(find.text('Cancelar'));
    await t.pumpAndSettle();
    await t.tap(find.text('Exportar'));
    await t.pumpAndSettle();
    await t.tap(find.text('JPG'));
    await shot(t, 'desktop_6_export');
    await t.tap(find.text('Cancelar'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Quitar el fondo de la capa seleccionada'));
    await shot(t, 'desktop_7_model_consent');
    await t.tap(find.textContaining('Descargar ('));
    await t.pump();
    final total = BigInt.from(44 * 1024 * 1024);
    engine.download!.add(DownloadProgress(received: total * BigInt.from(3) ~/ BigInt.from(10), total: total));
    await t.pump();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('screenshots/desktop_8_download.png'));
    engine.download!.addError(Exception('HTTP 404'));
    await shot(t, 'desktop_9_download_error');
    await t.tap(find.text('Cerrar'));
    await t.pumpAndSettle();
    engine.doc.failNext = ('rotate90', Exception('memoria insuficiente'));
    await t.tap(find.byTooltip('Girar 90° a la izquierda'));
    await shot(t, 'desktop_10_error');
  }, skip: !enabled);

  testWidgets('phone screenshots', (t) async {
    final services = FakeServices(tipsSeen: false);
    await pumpApp(t, size: phone, platform: TargetPlatform.android, services: services);
    await shot(t, 'phone_1_welcome');
    await openPhoto(t);
    await shot(t, 'phone_2_editor_tips');
    await t.tap(find.text('Entendido'));
    await t.tap(find.text('Ajustes'));
    await shot(t, 'phone_3_adjustments');
    await t.tap(find.text('Capas'));
    await shot(t, 'phone_4_layers');
    await t.tap(find.byTooltip('Cerrar panel'));
    await t.pumpAndSettle();
    await t.tap(find.text('Recortar'));
    await t.pumpAndSettle();
    await t.tap(find.text('1:1'));
    await shot(t, 'phone_5_crop');
  }, skip: !enabled);

  test('desktop size constant', () => expect(desktop.width, 1280));
}
