// Renders screenshots of the main screens with real fonts, for visual review.
// Only runs on demand:
//   flutter test test/screenshots_test.dart --dart-define=SCREENSHOTS=true --update-goldens
// Images are written to test/screenshots/.
import 'dart:io';

import 'package:vora/src/engine/engine.dart';
import 'package:vora/src/services/project_store.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';
import 'helpers.dart';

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
  await expectLater(
    find.byType(MaterialApp),
    matchesGoldenFile('screenshots/$name.png'),
  );
}

void main() {
  setUpAll(_loadFonts);

  testWidgets('desktop screenshots', (t) async {
    final engine = FakeEngine();
    final store = FakeProjectStore()
      ..seed('Atardecer', engine.seedProject('Atardecer'))
      ..seed(
        'Montaña',
        engine.seedProject('Montaña'),
        modified: DateTime(2025, 6, 2, 9, 30),
      );
    final services = FakeServices(tipsSeen: false);
    await pumpApp(t, engine: engine, store: store, services: services);
    await shot(t, 'desktop_1_welcome');
    await openPhoto(t);
    final doc = engine.doc;
    await shot(t, 'desktop_2_editor_tips');
    await t.tap(find.text('Entendido'));

    await press(t, LogicalKeyboardKey.keyM);
    await mouseDrag(t, [
      docToScreen(t, doc, 150, 120),
      docToScreen(t, doc, 700, 520),
    ]);
    await shot(t, 'desktop_3_selection');

    await t.tap(find.byTooltip('Varita mágica'));
    await shot(t, 'desktop_4_wand');
    await ctrl(t, LogicalKeyboardKey.keyD);

    await press(t, LogicalKeyboardKey.keyB);
    final g = await t.startGesture(
      docToScreen(t, doc, 200, 600),
      kind: PointerDeviceKind.mouse,
    );
    for (var i = 1; i <= 20; i++) {
      await g.moveTo(docToScreen(t, doc, 200 + i * 35.0, 600 - (i % 5) * 30.0));
      await t.pump();
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('screenshots/desktop_5_brush_live.png'),
    );
    await g.up();
    await t.pumpAndSettle();

    await press(t, LogicalKeyboardKey.keyT);
    await mouseDrag(t, [docToScreen(t, doc, 600, 300)]);
    await t.enterText(
      find.byKey(const ValueKey('text-content')),
      'Verano 2026',
    );
    await shot(t, 'desktop_6_text_dialog');
    await t.tap(find.widgetWithText(FilledButton, 'Añadir'));
    await t.pumpAndSettle();

    await press(t, LogicalKeyboardKey.keyV);
    await shot(t, 'desktop_7_move');

    await ctrl(t, LogicalKeyboardKey.keyS);
    await shot(t, 'desktop_8_save');
    await t.tap(find.widgetWithText(FilledButton, 'Guardar'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Mis proyectos'));
    await shot(t, 'desktop_9_projects');
    await t.pageBack();
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Voltear horizontalmente (espejo)'));
    await t.pumpAndSettle();
    await ctrl(t, LogicalKeyboardKey.keyO);
    await shot(t, 'desktop_10_unsaved');
  }, skip: !enabled);

  testWidgets('desktop recovery screenshot', (t) async {
    final engine = FakeEngine();
    final store = FakeProjectStore()
      ..autosaveData = engine.seedProject('Retrato')
      ..autosaveInfo = AutosaveInfo(
        name: 'retrato.jpg',
        savedAt: DateTime(2026, 2, 1, 18, 30),
      );
    await pumpApp(t, engine: engine, store: store);
    await shot(t, 'desktop_11_recovery');
  }, skip: !enabled);

  testWidgets('phone screenshots', (t) async {
    final services = FakeServices(tipsSeen: false);
    final (engine, _) = await pumpApp(
      t,
      size: phone,
      platform: TargetPlatform.android,
      services: services,
    );
    await shot(t, 'phone_1_welcome');
    await openPhoto(t);
    await shot(t, 'phone_2_editor_tips');
    await t.tap(find.text('Entendido'));
    await t.tap(find.byTooltip('Elegir herramienta'));
    await shot(t, 'phone_3_tools');
    await t.tap(find.text('Selección'));
    await t.pumpAndSettle();
    final doc = engine.doc;
    final a = docToScreen(t, doc, 200, 150);
    final b = docToScreen(t, doc, 900, 650);
    final g = await t.startGesture(a, kind: PointerDeviceKind.touch);
    await g.moveTo(Offset.lerp(a, b, 0.5)!);
    await t.pump();
    await g.moveTo(b);
    await t.pump();
    await g.up();
    await shot(t, 'phone_4_selection');
    await t.tap(find.byTooltip('Elegir herramienta'));
    await t.pumpAndSettle();
    await t.tap(find.text('Pincel'));
    await shot(t, 'phone_5_brush');
    await t.tap(find.text('Capas'));
    await shot(t, 'phone_6_layers');
    await t.tap(find.byTooltip('Cerrar panel'));
    await t.tap(find.text('Más'));
    await shot(t, 'phone_7_more');
    await t.tap(find.text('Girar 90° a la derecha'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Más opciones'));
    await shot(t, 'phone_8_menu');
    await t.tap(find.text('Guardar como proyecto nuevo'));
    await shot(t, 'phone_9_save');
  }, skip: !enabled);

  testWidgets('retouch screenshots', (t) async {
    final engine = FakeEngine()..modelInstalled = true;
    await pumpApp(t, engine: engine);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyS);
    await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await mouseDrag(t, [docToScreen(t, doc, 850, 300)]);
    await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    final g = await t.startGesture(
      docToScreen(t, doc, 300, 300),
      kind: PointerDeviceKind.mouse,
    );
    for (var i = 1; i <= 8; i++) {
      await g.moveTo(docToScreen(t, doc, 300 + i * 20.0, 300 + i * 8.0));
      await t.pump();
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('screenshots/retouch_1_clone.png'),
    );
    await g.up();
    await t.pumpAndSettle();

    await press(t, LogicalKeyboardKey.keyQ);
    await mouseDrag(t, [
      for (var i = 0; i < 8; i++)
        docToScreen(t, doc, 500 + i * 30.0, 560 - i * 12.0),
    ]);
    await mouseDrag(t, [
      for (var i = 0; i < 5; i++)
        docToScreen(t, doc, 200 + i * 10.0, 200 + i * 40.0),
    ]);
    await shot(t, 'retouch_2_magic');

    await press(t, LogicalKeyboardKey.keyR);
    await shot(t, 'retouch_3_blur');

    for (final id in ['curve', 'levels', 'hsl']) {
      await t.ensureVisible(find.byKey(ValueKey('section-$id')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(ValueKey('section-$id')));
      await t.pumpAndSettle();
    }
    await t.ensureVisible(find.byKey(const ValueKey('section-levels')));
    await shot(t, 'retouch_4_levels');
    await t.ensureVisible(find.byKey(const ValueKey('band-5')));
    await t.tap(find.byKey(const ValueKey('band-5')));
    await shot(t, 'retouch_5_hsl');

    await t.tap(find.byTooltip('Modelos de IA descargados'));
    await shot(t, 'retouch_6_models');
  }, skip: !enabled);

  testWidgets('phone retouch screenshots', (t) async {
    final (engine, _) = await pumpApp(
      t,
      size: phone,
      platform: TargetPlatform.android,
    );
    await openPhoto(t);
    await t.tap(find.byTooltip('Elegir herramienta'));
    await shot(t, 'phone_r1_tools');
    await t.tap(find.text('Corrector'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('pick-source')));
    final doc = engine.doc;
    final g = await t.startGesture(
      docToScreen(t, doc, 300, 300),
      kind: PointerDeviceKind.touch,
    );
    await g.up();
    await shot(t, 'phone_r2_heal');
    await t.tap(find.byTooltip('Elegir herramienta'));
    await t.pumpAndSettle();
    await t.tap(find.text('Borrador mágico'));
    await t.pumpAndSettle();
    final a = docToScreen(t, doc, 400, 300);
    final m = await t.startGesture(a, kind: PointerDeviceKind.touch);
    for (var i = 1; i <= 6; i++) {
      await m.moveTo(a + Offset(i * 12.0, i * 6.0));
      await t.pump();
    }
    await m.up();
    await shot(t, 'phone_r3_magic');
    await t.tap(find.text('Ajustes'));
    await shot(t, 'phone_r4_adjustments');
  }, skip: !enabled);

  testWidgets('stage 4 screenshots', (t) async {
    final engine = FakeEngine()..installed.addAll(AiKind.values);
    await pumpApp(t, engine: engine, size: const Size(1280, 681));
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyW);
    await t.tapAt(docToScreen(t, doc, 600, 400));
    await t.pumpAndSettle();
    await t.tap(find.text('Quitar'));
    await t.pumpAndSettle();
    await t.tapAt(docToScreen(t, doc, 640, 430));
    await shot(t, 's4_1_rail_smart');
    await press(t, LogicalKeyboardKey.keyF);
    await t.tapAt(docToScreen(t, doc, 300, 250));
    await shot(t, 's4_2_depth');
    await press(t, LogicalKeyboardKey.keyH);
    await t.tap(find.byTooltip('Ampliar la imagen ×2 o ×4 con IA'));
    await shot(t, 's4_3_upscale');
    await t.tap(find.text('Cancelar').last);
    await t.pumpAndSettle();
    engine.installed.remove(AiKind.depth);
    await press(t, LogicalKeyboardKey.keyF);
    await t.tapAt(docToScreen(t, doc, 300, 250));
    await shot(t, 's4_4_consent');
  }, skip: !enabled);

  testWidgets('stage 4 phone screenshots', (t) async {
    final engine = FakeEngine()..installed.addAll(AiKind.values);
    await pumpApp(
      t,
      engine: engine,
      size: phone,
      platform: TargetPlatform.android,
    );
    await openPhoto(t);
    await t.tap(find.byTooltip('Elegir herramienta'));
    await shot(t, 'phone_s4_1_tools');
    await t.tap(find.text('Desenfoque de fondo'));
    await t.pumpAndSettle();
    await t.tapAt(docToScreen(t, engine.doc, 300, 250));
    await shot(t, 'phone_s4_2_depth');
    await t.tap(find.byTooltip('Girar, voltear, quitar fondo y ampliar'));
    await shot(t, 'phone_s4_3_more');
  }, skip: !enabled);

  test('desktop size constant', () => expect(desktop.width, 1280));
}
