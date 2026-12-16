import 'package:estudio_foto/src/app.dart';
import 'package:estudio_foto/src/engine/engine.dart';
import 'package:estudio_foto/src/services/platform_services.dart';
import 'package:estudio_foto/src/ui/tips.dart';
import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const desktop = Size(1280, 800);
const phone = Size(390, 844);

Future<(FakeEngine, FakeServices)> pumpApp(
  WidgetTester tester, {
  Size size = desktop,
  TargetPlatform platform = TargetPlatform.windows,
  FakeEngine? engine,
  FakeServices? services,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final e = engine ?? FakeEngine();
  final s = services ?? FakeServices();
  await tester.pumpWidget(
    EstudioApp(engine: e, services: s, decoder: fakeDecoder, platform: platform),
  );
  return (e, s);
}

Future<void> openPhoto(WidgetTester tester) async {
  await tester.tap(find.text('Abrir foto'));
  await tester.pumpAndSettle();
}

/// Lets simulated engine latency elapse.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpAndSettle();
}

Future<void> ctrl(WidgetTester tester, LogicalKeyboardKey key, {bool shift = false}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

Finder sliderOf(String label) => find.descendant(
  of: find.byKey(ValueKey(label)),
  matching: find.byType(Slider),
);

void main() {
  testWidgets('welcome screen explains the app and opens a photo', (t) async {
    final (engine, _) = await pumpApp(t);
    expect(find.text('Estudio Foto'), findsOneWidget);
    expect(find.textContaining('JPG, PNG o WebP'), findsOneWidget);

    await openPhoto(t);

    expect(engine.docs, hasLength(1));
    expect(find.text('foto.jpg'), findsOneWidget);
    expect(find.text('1200 × 800 px'), findsOneWidget);
    expect(find.text('Ajustes'), findsWidgets);
    expect(find.byType(RawImage), findsOneWidget);
    expect(engine.doc.renders, 1);
  });

  testWidgets('cancelling the picker keeps the welcome screen', (t) async {
    final services = FakeServices()..picks.add(null);
    final (engine, _) = await pumpApp(t, services: services);
    await openPhoto(t);
    expect(engine.docs, isEmpty);
    expect(find.text('Abrir foto'), findsOneWidget);
  });

  testWidgets('a file the engine cannot read shows a readable error', (t) async {
    final services = FakeServices()
      ..picks.add(PickedImage(name: 'roto.png', bytes: Uint8List(0)));
    await pumpApp(t, services: services);
    await openPhoto(t);
    expect(
      find.text('No se pudo abrir «roto.png»: formato de imagen no reconocido'),
      findsOneWidget,
    );
    expect(find.text('Abrir foto'), findsOneWidget);
  });

  testWidgets('keyboard shortcuts: Ctrl+O, Ctrl+Z, Ctrl+Shift+Z, Ctrl+S', (t) async {
    final (engine, services) = await pumpApp(t);
    await ctrl(t, LogicalKeyboardKey.keyO);
    expect(engine.docs, hasLength(1));

    await t.tap(find.byTooltip('Girar 90° a la derecha'));
    await t.pumpAndSettle();
    expect(engine.doc.width, 800);

    await ctrl(t, LogicalKeyboardKey.keyZ);
    expect(engine.doc.calls, contains('undo'));
    expect(engine.doc.width, 1200);

    await ctrl(t, LogicalKeyboardKey.keyZ, shift: true);
    expect(engine.doc.calls, contains('redo'));
    expect(engine.doc.width, 800);

    await ctrl(t, LogicalKeyboardKey.keyS);
    expect(find.text('Exportar imagen'), findsOneWidget);
    await t.tap(find.text('Cancelar'));
    await t.pumpAndSettle();
    expect(services.saved, isEmpty);
  });

  testWidgets('undo / redo buttons follow the history', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    IconButton button(String tip) => t.widget<IconButton>(
      find.ancestor(of: find.byIcon(tip == 'u' ? Icons.undo : Icons.redo), matching: find.byType(IconButton)),
    );
    expect(button('u').onPressed, isNull);
    await t.tap(find.byTooltip('Voltear horizontalmente (espejo)'));
    await t.pumpAndSettle();
    expect(engine.doc.calls, contains('flip:true'));
    expect(button('u').onPressed, isNotNull);
    expect(button('r').onPressed, isNull);
    await t.tap(find.byTooltip('Deshacer (Ctrl+Z)'));
    await t.pumpAndSettle();
    expect(button('r').onPressed, isNotNull);
  });

  testWidgets('slider drag sends live updates, one commit, one render at a time', (t) async {
    final engine = FakeEngine(opDelay: const Duration(milliseconds: 12));
    await pumpApp(t, engine: engine);
    await openPhoto(t);
    await settle(t);
    final doc = engine.doc;
    final rendersBefore = doc.renders;

    final slider = sliderOf('Brillo');
    final gesture = await t.startGesture(t.getCenter(slider));
    for (var i = 0; i < 20; i++) {
      await gesture.moveBy(const Offset(4, 0));
      await t.pump(const Duration(milliseconds: 4));
    }
    await gesture.up();
    await settle(t);

    final live = doc.adjustmentCalls.where((c) => !c.$2).toList();
    final commits = doc.adjustmentCalls.where((c) => c.$2).toList();
    expect(live, isNotEmpty);
    expect(live.length, lessThan(20), reason: 'drag updates are coalesced');
    expect(commits, hasLength(1));
    expect(commits.single.$1.brightness, greaterThan(0));
    expect(doc.maxInFlight, 1, reason: 'never more than one engine call');
    expect(doc.renders - rendersBefore, lessThanOrEqualTo(live.length + 1));
    expect(doc.layers.single.adjustments.brightness, commits.single.$1.brightness);
    // One undo step for the whole drag.
    expect(doc.info().canUndo, isTrue);
    await t.tap(find.byTooltip('Deshacer (Ctrl+Z)'));
    await settle(t);
    expect(doc.layers.single.adjustments.brightness, 0);
    expect(doc.info().canUndo, isFalse);
  });

  testWidgets('tone curve: tapping adds a point and commits', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final curve = find.byKey(const ValueKey('curve'));
    await t.ensureVisible(curve);
    final box = t.getRect(curve);
    await t.tapAt(box.topLeft + Offset(box.width * 0.5, box.height * 0.3));
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    final commits = engine.doc.adjustmentCalls.where((c) => c.$2).toList();
    expect(commits, hasLength(1));
    expect(commits.single.$1.curve, hasLength(3));
    expect(commits.single.$1.curve[1].y, greaterThan(0.5));
  });

  testWidgets('tone curve: dragging a point is live until release', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final curve = find.byKey(const ValueKey('curve'));
    await t.ensureVisible(curve);
    await t.pumpAndSettle();
    final box = t.getRect(curve);
    // Grab the top-right end point and pull it down.
    final g = await t.startGesture(box.topRight + const Offset(-10, 10));
    for (var i = 0; i < 5; i++) {
      await g.moveBy(const Offset(0, 12));
      await t.pump();
    }
    await g.up();
    await t.pumpAndSettle();
    final calls = engine.doc.adjustmentCalls;
    expect(calls.where((c) => !c.$2), isNotEmpty);
    expect(calls.last.$2, isTrue);
    expect(calls.where((c) => c.$2), hasLength(1));
    expect(calls.last.$1.curve.last.x, 1);
    expect(calls.last.$1.curve.last.y, lessThan(1));
  });

  testWidgets('layers: add, duplicate, visibility, blend, opacity, delete', (t) async {
    final services = FakeServices();
    final (engine, _) = await pumpApp(t, services: services);
    await openPhoto(t);
    await t.tap(find.text('Capas'));
    await t.pumpAndSettle();

    services.picks.add(PickedImage(name: 'logo.png', bytes: Uint8List.fromList([1])));
    await t.tap(find.byTooltip('Añadir imagen como capa'));
    await t.pumpAndSettle();
    expect(find.text('logo.png'), findsOneWidget);
    expect(engine.doc.layers.map((l) => l.name), ['foto.jpg', 'logo.png']);

    await t.tap(find.byTooltip('Duplicar capa'));
    await t.pumpAndSettle();
    expect(find.text('logo.png copia'), findsOneWidget);
    expect(engine.doc.layers, hasLength(3));

    await t.tap(find.byTooltip('Ocultar capa').first);
    await t.pumpAndSettle();
    expect(engine.doc.layers.last.visible, isFalse);
    expect(find.byTooltip('Mostrar capa'), findsOneWidget);

    await t.tap(find.byKey(const ValueKey('blend')));
    await t.pumpAndSettle();
    await t.tap(find.text('Multiplicar').last);
    await t.pumpAndSettle();
    expect(engine.doc.calls, anyElement(startsWith('setBlend:')));
    expect(engine.doc.layers.last.blend, BlendMode.multiply);

    await t.drag(sliderOf('opacity'), const Offset(-60, 0));
    await t.pumpAndSettle();
    expect(engine.doc.calls, contains('setOpacity:true'));
    expect(engine.doc.layers.last.opacity, lessThan(1));

    // Select the bottom layer and delete it.
    await t.tap(find.descendant(
      of: find.byType(ReorderableListView),
      matching: find.text('foto.jpg'),
    ));
    await t.pumpAndSettle();
    expect(engine.doc.active, 1);
    await t.tap(find.byTooltip('Eliminar capa'));
    await t.pumpAndSettle();
    expect(engine.doc.layers.map((l) => l.name), ['logo.png', 'logo.png copia']);
  });

  testWidgets('crop with the 1:1 preset', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    await t.tap(find.byTooltip('Recortar la imagen'));
    await t.pumpAndSettle();
    expect(find.text('Aplicar recorte'), findsOneWidget);
    for (final p in ['Libre', '1:1', '4:5', '16:9']) {
      expect(find.text(p), findsOneWidget);
    }
    await t.tap(find.text('1:1'));
    await t.pumpAndSettle();
    expect(find.text('800 × 800 px'), findsOneWidget);
    await t.tap(find.text('Aplicar recorte'));
    await t.pumpAndSettle();
    expect(engine.doc.calls, contains('crop:200,0,800,800'));
    expect(find.text('Aplicar recorte'), findsNothing);
    expect(find.text('800 × 800 px'), findsOneWidget); // title bar
  });

  testWidgets('crop frame can be dragged from a corner, Escape cancels', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    await t.tap(find.byTooltip('Recortar la imagen'));
    await t.pumpAndSettle();
    final image = t.getRect(find.byKey(const ValueKey('canvas-image')));
    await t.dragFrom(image.bottomRight - const Offset(2, 2), Offset(-image.width / 2, 0));
    await t.pumpAndSettle();
    expect(find.text('600 × 800 px'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.text('Aplicar recorte'), findsNothing);
    expect(engine.doc.calls.where((c) => c.startsWith('crop')), isEmpty);
  });

  testWidgets('export as JPG saves through the platform dialog', (t) async {
    final (engine, services) = await pumpApp(t);
    await openPhoto(t);
    await t.tap(find.text('Exportar'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('quality')), findsNothing);
    await t.tap(find.text('JPG'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('quality')), findsOneWidget);
    await t.tap(find.text('Exportar…'));
    await t.pumpAndSettle();

    expect(engine.doc.calls, contains('export:jpeg:90'));
    expect(services.saved.single.fileName, 'foto-editada.jpg');
    expect(services.saved.single.mimeType, 'image/jpeg');
    expect(find.textContaining('Imagen guardada'), findsOneWidget);
  });

  testWidgets('remove background asks before downloading the model', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);

    await t.tap(find.byTooltip('Quitar el fondo de la capa seleccionada'));
    await t.pumpAndSettle();
    expect(find.text('Segmentador de prueba'), findsOneWidget);
    expect(find.text('44 MB'), findsOneWidget);
    expect(find.text('Apache-2.0'), findsOneWidget);

    await t.tap(find.text('Ahora no'));
    await t.pumpAndSettle();
    expect(engine.downloads, 0);

    await t.tap(find.byTooltip('Quitar el fondo de la capa seleccionada'));
    await t.pumpAndSettle();
    await t.tap(find.text('Descargar (44 MB)'));
    await t.pump();
    expect(engine.downloads, 1);
    expect(find.text('Descargando modelo…'), findsOneWidget);

    final total = BigInt.from(44 * 1024 * 1024);
    engine.download!.add(DownloadProgress(received: total ~/ BigInt.two, total: total));
    await t.pump();
    expect(find.textContaining('50 %'), findsOneWidget);

    engine.modelInstalled = true;
    await engine.download!.close();
    await t.pumpAndSettle();

    expect(engine.doc.calls, contains('removeBackground:/soporte/models/modelo.onnx'));
    expect(find.textContaining('Fondo eliminado'), findsOneWidget);

    // Second time: no prompt, straight to work.
    await t.tap(find.byTooltip('Quitar el fondo de la capa seleccionada'));
    await t.pumpAndSettle();
    expect(engine.downloads, 1);
    expect(engine.doc.calls.where((c) => c.startsWith('removeBackground')), hasLength(2));
  });

  testWidgets('download errors are readable and can be retried', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    await t.tap(find.byTooltip('Quitar el fondo de la capa seleccionada'));
    await t.pumpAndSettle();
    await t.tap(find.text('Descargar (44 MB)'));
    await t.pump();
    engine.download!.addError(AnyhowException('HTTP 503 del servidor'));
    await t.pumpAndSettle();
    expect(find.text('Error en la descarga'), findsOneWidget);
    expect(find.textContaining('HTTP 503 del servidor'), findsOneWidget);
    await t.tap(find.text('Reintentar'));
    await t.pump();
    expect(engine.downloads, 2);
    await t.tap(find.text('Cancelar'));
    await t.pumpAndSettle();
    expect(engine.doc.calls.where((c) => c.startsWith('removeBackground')), isEmpty);
  });

  testWidgets('engine errors are shown in plain words', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    engine.doc.failNext = ('rotate90', AnyhowException('memoria insuficiente'));
    await t.tap(find.byTooltip('Girar 90° a la izquierda'));
    await t.pumpAndSettle();
    expect(find.text('No se pudo girar la imagen: memoria insuficiente'), findsOneWidget);
  });

  testWidgets('first-run tips appear once', (t) async {
    final services = FakeServices(tipsSeen: false);
    await pumpApp(t, services: services);
    await openPhoto(t);
    expect(find.text('Primeros pasos'), findsOneWidget);
    expect(find.textContaining('Rueda del ratón'), findsOneWidget);
    await t.tap(find.text('Entendido'));
    await t.pumpAndSettle();
    expect(find.text('Primeros pasos'), findsNothing);
    expect(services.flags[tipsSeenFlag], isTrue);
  });

  testWidgets('phone layout uses a bottom bar and sheets', (t) async {
    final (engine, _) = await pumpApp(t, size: phone, platform: TargetPlatform.android);
    await openPhoto(t);
    for (final label in ['Ajustes', 'Capas', 'Recortar', 'Girar', 'Quitar fondo']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.byType(TabBar), findsNothing);

    await t.tap(find.text('Capas'));
    await t.pumpAndSettle();
    expect(find.byTooltip('Duplicar capa'), findsOneWidget);
    await t.tap(find.byTooltip('Duplicar capa'));
    await t.pumpAndSettle();
    expect(engine.doc.layers, hasLength(2));
    // The photo stays visible above the docked panel.
    expect(t.getRect(find.byKey(const ValueKey('canvas-image'))).bottom,
        lessThan(t.getRect(find.byTooltip('Cerrar panel')).top));

    await t.tap(find.text('Ajustes'));
    await t.pumpAndSettle();
    expect(find.text('Curva de tonos'), findsOneWidget);
    expect(find.byTooltip('Duplicar capa'), findsNothing);
    await t.tap(find.byTooltip('Cerrar panel'));
    await t.pumpAndSettle();
    expect(find.text('Curva de tonos'), findsNothing);

    await t.tap(find.text('Girar'));
    await t.pumpAndSettle();
    await t.tap(find.text('Girar 90° a la derecha'));
    await t.pumpAndSettle();
    expect(engine.doc.calls, contains('rotate90:true'));
  });
}
