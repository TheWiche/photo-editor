import 'package:vora/src/editor/tools.dart';
import 'package:vora/src/engine/engine.dart';
import 'package:vora/src/services/platform_services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';
import 'helpers.dart';

String helpText(WidgetTester t) =>
    t.widget<Text>(find.byKey(const ValueKey('tool-help'))).data ?? '';

Rect imageRect(WidgetTester t) =>
    t.getRect(find.byKey(const ValueKey('canvas-image')));

void main() {
  testWidgets('tool letters switch tools and show short help', (t) async {
    await pumpApp(t);
    await openPhoto(t);
    expect(find.byTooltip('Mover (V)'), findsOneWidget);
    expect(find.byTooltip('Pincel (B)'), findsOneWidget);

    await press(t, LogicalKeyboardKey.keyV);
    expect(helpText(t), toolInfo[Tool.move]!.help);
    expect(find.text('Tamaño original'), findsOneWidget);

    await press(t, LogicalKeyboardKey.keyM);
    expect(helpText(t), toolInfo[Tool.select]!.help);
    expect(find.byTooltip('Varita mágica'), findsOneWidget);

    await press(t, LogicalKeyboardKey.keyB);
    expect(helpText(t), toolInfo[Tool.brush]!.help);
    expect(find.text('Tamaño 24 px'), findsOneWidget);
    await press(t, LogicalKeyboardKey.bracketRight);
    expect(find.text('Tamaño 30 px'), findsOneWidget);
    await press(t, LogicalKeyboardKey.bracketLeft);
    expect(find.text('Tamaño 24 px'), findsOneWidget);

    await press(t, LogicalKeyboardKey.keyE);
    expect(find.text('Tamaño 40 px'), findsOneWidget);
    expect(find.byKey(const ValueKey('brush-color')), findsNothing);

    await press(t, LogicalKeyboardKey.keyT);
    expect(find.text('Añadir texto'), findsWidgets);

    await t.tap(find.byTooltip('Navegar (H)'));
    await t.pumpAndSettle();
    expect(helpText(t), toolInfo[Tool.hand]!.help);
  });

  testWidgets('move tool drags the active layer with one undo step', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyV);
    final start = docToScreen(t, doc, 600, 400);
    await mouseDrag(t, [
      start,
      for (var i = 1; i <= 5; i++) start + Offset(i * 20.0, i * 10.0),
    ]);
    expect(doc.calls, contains('setLayerPosition:false'));
    expect(doc.calls.where((c) => c == 'setLayerPosition:true'), hasLength(1));
    expect(doc.layers.single.x, greaterThan(50));
    expect(doc.layers.single.y, greaterThan(25));

    await ctrl(t, LogicalKeyboardKey.keyZ);
    expect(doc.layers.single.x, 0);
    expect(doc.layers.single.y, 0);
  });

  testWidgets('move tool scales from a corner handle', (t) async {
    final services = FakeServices();
    final (engine, _) = await pumpApp(t, services: services);
    await openPhoto(t);
    final d2 = engine.doc;
    await t.tap(find.text('Capas'));
    await t.pumpAndSettle();
    services.picks.add(
      PickedImage(name: 'logo.png', bytes: Uint8List.fromList([1])),
    );
    await t.tap(find.byTooltip('Añadir imagen como capa'));
    await t.pumpAndSettle();
    final layer = d2.layers.last;
    expect(layer.width, 400);

    await press(t, LogicalKeyboardKey.keyV);
    final corner = docToScreen(
      t,
      d2,
      (layer.x + layer.width).toDouble(),
      (layer.y + layer.height).toDouble(),
    );
    await mouseDrag(t, [
      corner,
      for (var i = 1; i <= 4; i++) corner + Offset(i * 15.0, i * 10.0),
    ]);
    expect(d2.calls, contains('setLayerScale:false'));
    expect(d2.calls, contains('setLayerScale:true'));
    expect(d2.layers.last.scale, greaterThan(1.1));
    expect(d2.calls.where((c) => c.startsWith('setLayerPosition')), isEmpty);
  });

  testWidgets('rectangle selection, modifiers and selection actions', (
    t,
  ) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyM);

    await mouseDrag(t, [
      docToScreen(t, doc, 100, 100),
      docToScreen(t, doc, 300, 250),
      docToScreen(t, doc, 500, 400),
    ]);
    final sel = doc.calls.lastWhere((c) => c.startsWith('selectRect:'));
    expect(sel, endsWith(':replace'));
    expect(doc.selection!.x, closeTo(100, 3));
    expect(doc.selection!.width, closeTo(400, 4));
    expect(doc.calls, contains('selectionMask'));
    expect(find.byTooltip('Quitar selección (Ctrl+D)'), findsOneWidget);

    // Shift adds, Alt subtracts.
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await mouseDrag(t, [
      docToScreen(t, doc, 700, 100),
      docToScreen(t, doc, 900, 300),
    ]);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(
      doc.calls.lastWhere((c) => c.startsWith('selectRect:')),
      endsWith(':add'),
    );
    await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await mouseDrag(t, [
      docToScreen(t, doc, 150, 150),
      docToScreen(t, doc, 250, 250),
    ]);
    await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    expect(
      doc.calls.lastWhere((c) => c.startsWith('selectRect:')),
      endsWith(':subtract'),
    );

    // The mode buttons work without modifiers.
    await t.tap(find.byTooltip('Elipse'));
    await t.tap(find.byTooltip('Intersecar (Mayús+Alt)'));
    await t.pumpAndSettle();
    await mouseDrag(t, [
      docToScreen(t, doc, 200, 200),
      docToScreen(t, doc, 400, 400),
    ]);
    expect(
      doc.calls.lastWhere((c) => c.startsWith('selectEllipse:')),
      endsWith(':intersect'),
    );

    await ctrl(t, LogicalKeyboardKey.keyA);
    expect(doc.calls, contains('selectAll'));
    await ctrl(t, LogicalKeyboardKey.keyI, shift: true);
    expect(doc.calls, contains('invertSelection'));

    await t.tap(find.byTooltip('Difuminar borde…'));
    await t.pumpAndSettle();
    expect(find.text('Difuminar el borde'), findsOneWidget);
    await t.tap(find.text('Difuminar'));
    await t.pumpAndSettle();
    expect(doc.calls, contains('featherSelection:8'));

    await ctrl(t, LogicalKeyboardKey.keyJ);
    expect(doc.calls, contains('copySelectionToLayer'));
    expect(doc.layers, hasLength(2));

    await press(t, LogicalKeyboardKey.delete);
    expect(doc.calls, contains('deleteSelection'));
    expect(doc.info().canUndo, isTrue);

    await ctrl(t, LogicalKeyboardKey.keyD);
    expect(doc.selection, isNull);
    expect(find.byTooltip('Quitar selección (Ctrl+D)'), findsOneWidget);
    final deselect = t.widget<IconButton>(
      find.ancestor(
        of: find.byIcon(Icons.deselect),
        matching: find.byType(IconButton),
      ),
    );
    expect(deselect.onPressed, isNull);
  });

  testWidgets('magic wand uses tolerance and contiguous options', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyM);
    await t.tap(find.byTooltip('Varita mágica'));
    await t.pumpAndSettle();
    expect(find.text('Tolerancia 32'), findsOneWidget);
    await t.ensureVisible(find.byKey(const ValueKey('wand-contiguous')));
    await t.pumpAndSettle();
    await t.drag(
      find.byKey(const ValueKey('wand-tolerance')),
      const Offset(-300, 0),
    );
    await t.pumpAndSettle();
    expect(find.text('Tolerancia 0'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('wand-contiguous')));
    await t.pumpAndSettle();

    await mouseDrag(t, [docToScreen(t, doc, 300.5, 200.5)]);
    final call = doc.calls.lastWhere((c) => c.startsWith('selectWand:'));
    expect(call, endsWith(':0:false:replace'));
    final xy = call.split(':')[1].split(',').map(int.parse).toList();
    expect(xy[0], closeTo(300, 2));
    expect(xy[1], closeTo(200, 2));
    expect(doc.selection, isNotNull);
  });

  testWidgets('lasso sends a polygon', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyM);
    await t.tap(find.byTooltip('Lazo'));
    await t.pumpAndSettle();
    await mouseDrag(t, [
      docToScreen(t, doc, 100, 100),
      docToScreen(t, doc, 400, 120),
      docToScreen(t, doc, 380, 400),
      docToScreen(t, doc, 120, 380),
    ]);
    expect(doc.calls, contains('selectPolygon:replace'));
    expect(doc.polygons.single.length, greaterThanOrEqualTo(4));
  });

  testWidgets(
    'brush paints on release with the chosen settings; eraser erases',
    (t) async {
      final (engine, _) = await pumpApp(t);
      await openPhoto(t);
      final doc = engine.doc;
      await press(t, LogicalKeyboardKey.keyB);

      // Pick a colour from the palette.
      await t.ensureVisible(find.byKey(const ValueKey('brush-color')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('brush-color')));
      await t.pumpAndSettle();
      expect(find.text('Elegir color'), findsOneWidget);
      final swatch = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('swatch-#') &&
            (w.key! as ValueKey<String>).value != 'swatch-#FFFFFF',
      );
      await t.tap(swatch.first);
      await t.tap(find.text('Aceptar'));
      await t.pumpAndSettle();

      final g = await t.startGesture(
        docToScreen(t, doc, 200, 200),
        kind: PointerDeviceKind.mouse,
      );
      for (var i = 1; i <= 10; i++) {
        await g.moveTo(docToScreen(t, doc, 200 + i * 30.0, 200 + i * 10.0));
        await t.pump();
      }
      expect(
        doc.strokes,
        isEmpty,
        reason: 'only the Flutter preview while dragging',
      );
      await g.up();
      await t.pumpAndSettle();
      final (points, brush, erase) = doc.strokes.single;
      expect(erase, isFalse);
      expect(points.length, greaterThan(5));
      expect(points.first.x, closeTo(200, 3));
      expect(points.last.x, closeTo(500, 3));
      expect(brush.size, 24);
      expect(brush.color, isNot(0xFFFFFFFF));
      expect(doc.info().canUndo, isTrue);

      await press(t, LogicalKeyboardKey.keyE);
      await mouseDrag(t, [
        docToScreen(t, doc, 600, 300),
        docToScreen(t, doc, 650, 300),
        docToScreen(t, doc, 700, 300),
      ]);
      expect(doc.strokes.last.$3, isTrue);
      expect(doc.strokes.last.$2.size, 40);
    },
  );

  testWidgets('text tool adds a text layer where clicked and edits it', (
    t,
  ) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyT);
    await mouseDrag(t, [docToScreen(t, doc, 600, 400)]);
    expect(find.text('Añadir texto'), findsWidgets);
    expect(find.text('Escribe aquí tu texto'), findsOneWidget);
    final add = find.widgetWithText(FilledButton, 'Añadir');
    expect(t.widget<FilledButton>(add).onPressed, isNull);

    await t.enterText(find.byKey(const ValueKey('text-content')), 'Hola');
    await t.tap(find.text('Negrita'));
    await t.tap(find.byTooltip('Alinear a la izquierda'));
    await t.pumpAndSettle();
    await t.tap(add);
    await t.pumpAndSettle();

    expect(doc.calls, contains('addTextLayer'));
    final layer = doc.layers.last;
    expect(layer.kind, LayerKind.text);
    expect(layer.text!.content, 'Hola');
    expect(layer.text!.bold, isFalse);
    expect(layer.text!.align, TextAlignment.left);
    expect(layer.text!.size, 80);
    expect(layer.x + layer.width / 2, closeTo(600, 2));

    // Brushes refuse text layers.
    await press(t, LogicalKeyboardKey.keyB);
    await mouseDrag(t, [
      docToScreen(t, doc, 100, 100),
      docToScreen(t, doc, 200, 200),
    ]);
    expect(doc.strokes, isEmpty);
    expect(
      find.textContaining('No se puede pintar sobre una capa de texto'),
      findsOneWidget,
    );

    // Clicking the text with the text tool edits it.
    await press(t, LogicalKeyboardKey.keyT);
    await mouseDrag(t, [docToScreen(t, doc, 600, 400)]);
    expect(find.text('Editar texto'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('text-content')), 'Adiós');
    await t.tap(find.widgetWithText(FilledButton, 'Aplicar'));
    await t.pumpAndSettle();
    expect(doc.calls, contains('setText:true'));
    expect(doc.layers.last.text!.content, 'Adiós');
    expect(doc.layers, hasLength(2));
  });

  testWidgets('navigation works while a tool is active', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);
    final doc = engine.doc;
    await press(t, LogicalKeyboardKey.keyB);
    final before = imageRect(t);

    // Middle button pans without painting.
    await mouseDrag(t, [
      before.center,
      before.center + const Offset(40, 0),
      before.center + const Offset(80, 30),
    ], buttons: kMiddleMouseButton);
    expect(imageRect(t).left, closeTo(before.left + 80, 1));
    expect(doc.strokes, isEmpty);

    // Space + drag pans too.
    final mid = imageRect(t);
    await t.sendKeyDownEvent(LogicalKeyboardKey.space);
    await mouseDrag(t, [
      mid.center,
      mid.center + const Offset(-30, 0),
      mid.center + const Offset(-60, 0),
    ]);
    await t.sendKeyUpEvent(LogicalKeyboardKey.space);
    expect(imageRect(t).left, closeTo(mid.left - 60, 1));
    expect(doc.strokes, isEmpty);

    // Wheel zooms.
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    t.binding.handlePointerEvent(pointer.hover(imageRect(t).center));
    t.binding.handlePointerEvent(pointer.scroll(const Offset(0, -200)));
    await t.pumpAndSettle();
    expect(imageRect(t).width, greaterThan(mid.width * 1.2));

    // Two fingers pinch-zoom on touch, never painting.
    final z = imageRect(t);
    final c = z.center;
    final a = await t.startGesture(
      c - const Offset(40, 0),
      kind: PointerDeviceKind.touch,
    );
    final b = await t.startGesture(
      c + const Offset(40, 0),
      kind: PointerDeviceKind.touch,
      pointer: 7,
    );
    for (var i = 1; i <= 5; i++) {
      await a.moveTo(c - Offset(40.0 + i * 15, 0));
      await b.moveTo(c + Offset(40.0 + i * 15, 0));
      await t.pump();
    }
    await a.up();
    await b.up();
    await t.pumpAndSettle();
    expect(imageRect(t).width, greaterThan(z.width * 1.5));
    expect(doc.strokes, isEmpty);
    expect(doc.calls.where((c) => c.startsWith('paintStroke')), isEmpty);
  });

  testWidgets('two fingers on the active layer scale it with the move tool', (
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
    await t.tap(find.text('Mover'));
    await t.pumpAndSettle();
    final c = imageRect(t).center;
    final a = await t.startGesture(
      c - const Offset(20, 0),
      kind: PointerDeviceKind.touch,
    );
    final b = await t.startGesture(
      c + const Offset(20, 0),
      kind: PointerDeviceKind.touch,
      pointer: 9,
    );
    for (var i = 1; i <= 4; i++) {
      await a.moveTo(c - Offset(20.0 + i * 10, 0));
      await b.moveTo(c + Offset(20.0 + i * 10, 0));
      await t.pump();
    }
    await a.up();
    await b.up();
    await t.pumpAndSettle();
    expect(doc.calls, contains('setLayerScale:true'));
    expect(doc.layers.single.scale, greaterThan(1.5));
  });
}
