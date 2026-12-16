import 'package:vora/src/editor/tools.dart';
import 'package:vora/src/engine/engine.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';
import 'helpers.dart';

String textOf(WidgetTester t, String key) =>
    t.widget<Text>(find.byKey(ValueKey(key))).data ?? '';

Future<void> drawStroke(
  WidgetTester t,
  FakeDocument doc,
  Offset from,
  Offset to, {
  PointerDeviceKind kind = PointerDeviceKind.mouse,
}) async {
  final g = await t.startGesture(
    docToScreen(t, doc, from.dx, from.dy),
    kind: kind,
  );
  for (var i = 1; i <= 5; i++) {
    final p = Offset.lerp(from, to, i / 5)!;
    await g.moveTo(docToScreen(t, doc, p.dx, p.dy));
    await t.pump();
  }
  await g.up();
  await t.pumpAndSettle();
}

Future<void> tapAt(WidgetTester t, FakeDocument doc, double x, double y) =>
    mouseDrag(t, [docToScreen(t, doc, x, y)]);

void main() {
  testWidgets('clone stamp: Alt+click sets the source, offset stays aligned', (
    t,
  ) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyS);
    expect(find.text(toolInfo[Tool.clone]!.help), findsOneWidget);
    expect(textOf(t, 'source-status'), 'Sin origen');

    // Without a source the stroke is refused with a hint.
    await drawStroke(t, doc, const Offset(300, 300), const Offset(400, 300));
    expect(doc.retouches, isEmpty);
    expect(find.textContaining('Alt+clic'), findsWidgets);

    await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tapAt(t, doc, 100, 100);
    await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    expect(textOf(t, 'source-status'), 'Origen fijado');
    expect(doc.retouches, isEmpty);

    await drawStroke(t, doc, const Offset(300, 300), const Offset(400, 300));
    var (kind, points, brush, dx, dy) = doc.retouches.single;
    expect(kind, 'clone');
    expect(points.first.x, closeTo(300, 3));
    expect(dx, closeTo(-200, 3));
    expect(dy, closeTo(-200, 3));
    expect(brush.size, 40);

    // A later stroke keeps the same offset (aligned).
    await drawStroke(t, doc, const Offset(600, 500), const Offset(650, 520));
    (kind, points, brush, dx, dy) = doc.retouches.last;
    expect(dx, closeTo(-200, 3));
    expect(dy, closeTo(-200, 3));

    // The healing brush uses the same source.
    await press(t, LogicalKeyboardKey.keyJ);
    await drawStroke(t, doc, const Offset(700, 400), const Offset(750, 400));
    expect(doc.retouches.last.$1, 'heal');
    expect(doc.retouches.last.$4, closeTo(-200, 3));

    // A new source resets the offset for the next stroke.
    await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tapAt(t, doc, 900, 100);
    await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await drawStroke(t, doc, const Offset(800, 300), const Offset(820, 300));
    expect(doc.retouches.last.$4, closeTo(100, 3));
    expect(doc.retouches.last.$5, closeTo(-200, 3));

    await ctrl(t, LogicalKeyboardKey.keyZ);
    expect(doc.calls, contains('undo'));
  });

  testWidgets('touch: «Fijar origen» and long press choose the source', (
    t,
  ) async {
    final (engine, _) = await pumpApp(
      t,
      size: phone,
      platform: TargetPlatform.android,
    );
    await openPhoto(t);
    final doc = engine.doc;
    await t.tap(find.byTooltip('Elegir herramienta'));
    await t.pumpAndSettle();
    await t.tap(find.text('Tampón'));
    await t.pumpAndSettle();
    expect(find.text(toolInfo[Tool.clone]!.touchHelp), findsOneWidget);

    await t.tap(find.byKey(const ValueKey('pick-source')));
    await t.pumpAndSettle();
    expect(find.text('Toca el origen…'), findsOneWidget);
    final g = await t.startGesture(
      docToScreen(t, doc, 200, 200),
      kind: PointerDeviceKind.touch,
    );
    await g.up();
    await t.pumpAndSettle();
    expect(textOf(t, 'source-status'), 'Origen fijado');
    expect(find.text('Fijar origen'), findsOneWidget);

    await drawStroke(
      t,
      doc,
      const Offset(600, 400),
      const Offset(700, 400),
      kind: PointerDeviceKind.touch,
    );
    expect(doc.retouches.single.$4, closeTo(-400, 6));

    // Long press elsewhere picks a new source without painting.
    final lp = await t.startGesture(
      docToScreen(t, doc, 1000, 600),
      kind: PointerDeviceKind.touch,
    );
    await t.pump(const Duration(milliseconds: 700));
    await lp.up();
    await t.pumpAndSettle();
    expect(doc.retouches, hasLength(1));
    await drawStroke(
      t,
      doc,
      const Offset(500, 300),
      const Offset(560, 300),
      kind: PointerDeviceKind.touch,
    );
    expect(doc.retouches.last.$4, closeTo(500, 6));
    expect(doc.retouches.last.$5, closeTo(300, 6));
  });

  testWidgets('blur / pixelate brush and apply to selection', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyR);
    await drawStroke(t, doc, const Offset(200, 200), const Offset(400, 250));
    expect(doc.calls, contains('effectStroke:blur'));
    expect(doc.effects.single.$2, closeTo(0.6, 1e-9));

    await t.tap(find.text('Pixelar'));
    await t.pumpAndSettle();
    final apply = find.byKey(const ValueKey('effect-selection'));
    await t.ensureVisible(apply);
    expect(t.widget<OutlinedButton>(apply).onPressed, isNull);

    await ctrl(t, LogicalKeyboardKey.keyA);
    expect(t.widget<OutlinedButton>(apply).onPressed, isNotNull);
    await t.tap(apply);
    await t.pumpAndSettle();
    expect(doc.calls, contains('applyEffectToSelection:pixelate'));
  });

  testWidgets('retouch tools refuse text layers', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await doc.addTextLayer(
      const TextSpec(
        content: 'Hola',
        size: 40,
        color: 0xFFFFFFFF,
        bold: false,
        align: TextAlignment.center,
      ),
    );
    await t.tap(find.byTooltip('Girar 90° a la derecha'));
    await t.pumpAndSettle();
    await press(t, LogicalKeyboardKey.keyR);
    await drawStroke(t, doc, const Offset(100, 100), const Offset(200, 100));
    expect(doc.effects, isEmpty);
    expect(
      find.textContaining('solo funciona sobre capas de imagen'),
      findsOneWidget,
    );
  });

  testWidgets('magic eraser: strokes, download consent, erase and clear', (
    t,
  ) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyQ);
    expect(textOf(t, 'magic-count'), 'Sin marcar');
    final apply = find.byKey(const ValueKey('magic-apply'));
    expect(t.widget<FilledButton>(apply).onPressed, isNull);

    await drawStroke(t, doc, const Offset(200, 200), const Offset(300, 220));
    await drawStroke(t, doc, const Offset(500, 300), const Offset(520, 400));
    expect(textOf(t, 'magic-count'), '2 trazos');
    expect(doc.calls.where((c) => c.startsWith('eraseWithAi')), isEmpty);

    await t.tap(find.byKey(const ValueKey('magic-clear')));
    await t.pumpAndSettle();
    expect(textOf(t, 'magic-count'), 'Sin marcar');

    await drawStroke(t, doc, const Offset(200, 200), const Offset(300, 220));
    await t.tap(apply);
    await t.pumpAndSettle();
    expect(
      find.text('Descargar el modelo del borrador mágico'),
      findsOneWidget,
    );
    expect(find.text('Rellenador de prueba'), findsOneWidget);
    await t.tap(find.text('Descargar (200 MB)'));
    await t.pump();
    expect(engine.lastDownload, AiKind.eraser);
    engine.installed.add(AiKind.eraser);
    await engine.download!.close();
    await t.pumpAndSettle();

    final (strokes, path) = doc.aiErases.single;
    expect(path, '/soporte/models/borrador.onnx');
    expect(strokes.single.size, 40);
    expect(strokes.single.points.first.x, closeTo(200, 3));
    expect(textOf(t, 'magic-count'), 'Sin marcar');
    expect(find.textContaining('Objetos borrados'), findsOneWidget);

    // With a selection: "Borrar selección", no download prompt this time.
    await ctrl(t, LogicalKeyboardKey.keyA);
    await t.ensureVisible(find.byKey(const ValueKey('magic-selection')));
    await t.tap(find.byKey(const ValueKey('magic-selection')));
    await t.pumpAndSettle();
    expect(doc.aiErases, hasLength(2));
    expect(doc.aiErases.last.$1, isEmpty);
    expect(engine.downloads, 1);

    // Escape drops pending marks.
    await drawStroke(t, doc, const Offset(200, 200), const Offset(300, 220));
    expect(textOf(t, 'magic-count'), '1 trazo');
    await press(t, LogicalKeyboardKey.escape);
    expect(textOf(t, 'magic-count'), 'Sin marcar');
  });

  testWidgets('AI models dialog lists and deletes models', (t) async {
    final engine = FakeEngine()..modelInstalled = true;
    await pumpApp(t, engine: engine);
    await openPhoto(t);
    await t.tap(find.byTooltip('Modelos de IA descargados'));
    await t.pumpAndSettle();
    expect(find.text('Modelos de IA'), findsOneWidget);
    expect(
      find.textContaining('Segmentador de prueba · 44 MB · Descargado'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Rellenador de prueba · 200 MB · No descargado'),
      findsOneWidget,
    );
    await t.tap(find.byTooltip('Eliminar «Segmentador de prueba»'));
    await t.pumpAndSettle();
    expect(engine.deleted, [AiKind.background]);
    expect(
      find.textContaining('Segmentador de prueba · 44 MB · No descargado'),
      findsOneWidget,
    );
    await t.tap(find.text('Cerrar'));
    await t.pumpAndSettle();
  });

  testWidgets('levels with histogram and per-section reset', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    final header = find.byKey(const ValueKey('section-levels'));
    await t.ensureVisible(header);
    await t.tap(header);
    await t.pumpAndSettle();
    expect(doc.calls, contains('histogram:1'));
    expect(find.byKey(const ValueKey('histogram')), findsOneWidget);

    final black = sliderOf('levels-black');
    await t.ensureVisible(black);
    await t.pumpAndSettle();
    await t.drag(black, const Offset(40, 0));
    await t.pumpAndSettle();
    final levels = doc.layers.single.adjustments.levels;
    expect(levels.black, greaterThan(0.05));
    expect(levels.white, 1);
    expect(doc.adjustmentCalls.last.$2, isTrue);

    await t.tap(find.byTooltip('Restablecer «Niveles»'));
    await t.pumpAndSettle();
    expect(doc.layers.single.adjustments.levels, AdjustmentsX.neutralLevels);
  });

  testWidgets('HSL changes only the chosen colour band', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    // Collapse the open sections so the colour section is in view.
    for (final id in ['basic', 'curve']) {
      await t.tap(find.byKey(ValueKey('section-$id')));
      await t.pumpAndSettle();
    }
    expect(find.byKey(const ValueKey('curve')), findsNothing);
    final header = find.byKey(const ValueKey('section-hsl'));
    await t.tap(header);
    await t.pumpAndSettle();
    await t.ensureVisible(find.byKey(const ValueKey('band-5')));
    await t.tap(find.byKey(const ValueKey('band-5')));
    await t.pumpAndSettle();
    expect(find.text('Azules'), findsOneWidget);
    final sat = sliderOf('hsl-saturation');
    await t.ensureVisible(sat);
    await t.pumpAndSettle();
    await t.drag(sat, const Offset(40, 0));
    await t.pumpAndSettle();
    final hsl = doc.layers.single.adjustments.hsl;
    expect(hsl, hasLength(8));
    expect(hsl[5].saturation, greaterThan(0));
    for (var i = 0; i < 8; i++) {
      if (i != 5) expect(hsl[i], AdjustmentsX.neutralHsl);
    }
    expect(find.byTooltip('Azules (modificado)'), findsOneWidget);
    await t.tap(find.byTooltip('Restablecer «Color por tonos (HSL)»'));
    await t.pumpAndSettle();
    expect(doc.layers.single.adjustments.hsl, isEmpty);
  });

  testWidgets('shortcuts keep working after focus falls back to a scope', (
    t,
  ) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    await t.tap(find.byTooltip('Voltear horizontalmente (espejo)'));
    await t.pumpAndSettle();
    FocusManager.instance.primaryFocus!.unfocus(
      disposition: UnfocusDisposition.scope,
    );
    await t.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
    await ctrl(t, LogicalKeyboardKey.keyZ);
    expect(engine.doc.calls, contains('undo'));
    await press(t, LogicalKeyboardKey.keyB);
    expect(find.text(toolInfo[Tool.brush]!.help), findsOneWidget);

    // Typing in a text field does not trigger tool letters.
    await press(t, LogicalKeyboardKey.keyT);
    await tapAt(t, engine.doc, 600, 400);
    expect(find.text('Añadir texto'), findsWidgets);
    await t.sendKeyEvent(LogicalKeyboardKey.keyB);
    await t.pumpAndSettle();
    await t.tap(find.text('Cancelar'));
    await t.pumpAndSettle();
    expect(find.text(toolInfo[Tool.text]!.help), findsOneWidget);
  });
}
