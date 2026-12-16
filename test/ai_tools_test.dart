import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vora/src/editor/editor_controller.dart';
import 'package:vora/src/editor/tools.dart';
import 'package:vora/src/engine/engine.dart';
import 'package:vora/src/ui/ai_tools.dart';
import 'package:vora/src/ui/app_scope.dart';
import 'package:vora/src/ui/canvas_view.dart';

import 'fakes.dart';
import 'helpers.dart';

EditorController controllerOf(WidgetTester t) =>
    AppScope.of(t.element(find.byType(CanvasView))).controller;

ToolController toolsOf(WidgetTester t) =>
    AppScope.of(t.element(find.byType(CanvasView))).tools;

FakeEngine readyEngine({int width = 1200, int height = 800}) =>
    FakeEngine(width: width, height: height)..installed.addAll(AiKind.values);

Future<void> shiftClick(WidgetTester t, Offset at) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await t.tapAt(at, kind: PointerDeviceKind.mouse);
  await t.pumpAndSettle();
  await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await t.pumpAndSettle();
}

void main() {
  group('Selección inteligente', () {
    testWidgets('asks consent for the segment model first', (t) async {
      final (engine, _) = await pumpApp(t);
      await openPhoto(t);
      await press(t, LogicalKeyboardKey.keyW);
      await t.tapAt(docToScreen(t, engine.doc, 600, 400));
      await t.pumpAndSettle();
      expect(
        find.text('Descargar el modelo de selección inteligente'),
        findsOneWidget,
      );
      expect(find.text('Segmentador interactivo'), findsOneWidget);
      await t.tap(find.text('Descargar (40 MB)'));
      await t.pump();
      expect(engine.lastDownload, AiKind.segment);
      engine.installed.add(AiKind.segment);
      await engine.download!.close();
      await t.pumpAndSettle();
      expect(engine.doc.smartCalls, hasLength(1));
      expect(engine.doc.selection, isNotNull);
    });

    testWidgets('clicks include; Shift+click and «Quitar» exclude; '
        'every point is sent', (t) async {
      final (engine, _) = await pumpApp(t, engine: readyEngine());
      await openPhoto(t);
      await press(t, LogicalKeyboardKey.keyW);
      expect(find.text('Sin puntos'), findsOneWidget);

      await t.tapAt(docToScreen(t, engine.doc, 600, 400));
      await t.pumpAndSettle();
      expect(find.text('1 punto'), findsOneWidget);
      await shiftClick(t, docToScreen(t, engine.doc, 300, 200));
      await t.tap(find.text('Quitar'));
      await t.pumpAndSettle();
      await t.tapAt(docToScreen(t, engine.doc, 900, 600));
      await t.pumpAndSettle();

      expect(find.text('3 puntos'), findsOneWidget);
      final last = engine.doc.smartCalls.last;
      expect(last.map((p) => p.include), [true, false, false]);
      expect(last.first.x, closeTo(600, 2));
      expect(last.first.y, closeTo(400, 2));

      await t.ensureVisible(find.byKey(const ValueKey('smart-reset')));
      await t.tap(find.byKey(const ValueKey('smart-reset')));
      await t.pumpAndSettle();
      expect(find.text('Sin puntos'), findsOneWidget);
      expect(engine.doc.selection, isNull);
    });

    testWidgets('shows that it is working', (t) async {
      final engine = FakeEngine(opDelay: const Duration(milliseconds: 200))
        ..installed.addAll(AiKind.values);
      await pumpApp(t, engine: engine);
      await openPhoto(t);
      await settle(t);
      await press(t, LogicalKeyboardKey.keyW);
      await t.tapAt(docToScreen(t, engine.doc, 600, 400));
      await t.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('smart-working')), findsOneWidget);
      expect(find.text('Buscando el objeto…'), findsOneWidget);
      await settle(t);
      expect(find.byKey(const ValueKey('smart-working')), findsNothing);
      expect(find.text('1 punto'), findsOneWidget);
      await settle(t);
      await t.pump(const Duration(seconds: 1));
    });

    testWidgets('points reset when the tool, layer or image changes', (
      t,
    ) async {
      final (engine, _) = await pumpApp(t, engine: readyEngine());
      await openPhoto(t);
      final tools = toolsOf(t);
      final c = controllerOf(t);
      await press(t, LogicalKeyboardKey.keyW);

      await t.tapAt(docToScreen(t, engine.doc, 600, 400));
      await t.pumpAndSettle();
      expect(tools.smartPoints, hasLength(1));
      await press(t, LogicalKeyboardKey.keyH);
      await press(t, LogicalKeyboardKey.keyW);
      expect(tools.smartPoints, isEmpty);

      await t.tapAt(docToScreen(t, engine.doc, 600, 400));
      await t.pumpAndSettle();
      await c.duplicateLayer(c.activeLayer!.id);
      await t.pumpAndSettle();
      expect(tools.smartPoints, isEmpty);

      await t.tapAt(docToScreen(t, engine.doc, 600, 400));
      await t.pumpAndSettle();
      expect(tools.smartPoints, hasLength(1));
      await c.flip(horizontal: true);
      await t.pumpAndSettle();
      expect(tools.smartPoints, isEmpty);
    });
  });

  group('Ampliar', () {
    testWidgets('dialog shows the resulting sizes; progress; done', (t) async {
      final (engine, _) = await pumpApp(t, engine: readyEngine());
      await openPhoto(t);
      await t.tap(find.byTooltip('Ampliar la imagen ×2 o ×4 con IA'));
      await t.pumpAndSettle();
      expect(find.text('Ampliar la imagen'), findsOneWidget);
      expect(find.text('2400 × 1600 px'), findsOneWidget);
      expect(find.text('4800 × 3200 px'), findsOneWidget);
      expect(find.text('3,8 MP'), findsOneWidget);
      expect(find.text('15 MP'), findsOneWidget);

      engine.upscaleGate = Completer<void>();
      final gate = engine.upscaleGate!;
      await t.tap(find.byKey(const ValueKey('upscale-4')));
      await t.tap(find.byKey(const ValueKey('upscale-go')));
      await t.pump();
      await t.pump();
      expect(find.text('Ampliando ×4…'), findsOneWidget);
      engine.progress = 0.4;
      await t.pump(const Duration(milliseconds: 250));
      expect(find.textContaining('40 %'), findsOneWidget);
      final bar = t.widget<LinearProgressIndicator>(
        find.byKey(const ValueKey('upscale-progress')),
      );
      expect(bar.value, closeTo(0.4, 1e-9));

      engine.upscaleGate = null;
      gate.complete();
      await t.pumpAndSettle();
      expect(engine.doc.calls, contains('upscale:4'));
      expect(find.text('Ampliando ×4…'), findsNothing);
      expect(
        find.textContaining('Imagen ampliada a 4800 × 3200 px'),
        findsOneWidget,
      );
    });

    testWidgets('cancel calls aiCancel and is not an error', (t) async {
      final (engine, _) = await pumpApp(t, engine: readyEngine());
      await openPhoto(t);
      await t.tap(find.byTooltip('Ampliar la imagen ×2 o ×4 con IA'));
      await t.pumpAndSettle();
      engine.upscaleGate = Completer<void>();
      await t.tap(find.byKey(const ValueKey('upscale-go')));
      await t.pump();
      await t.pump();
      await t.tap(find.byKey(const ValueKey('upscale-cancel')));
      await t.pumpAndSettle();
      expect(engine.cancels, 1);
      expect(find.byKey(const ValueKey('upscale-progress')), findsNothing);
      expect(find.textContaining('Ampliación cancelada'), findsOneWidget);
      expect(find.textContaining('No se pudo'), findsNothing);
      expect(engine.doc.width, 1200);
    });

    testWidgets('disabled with an explanation over 128 MP', (t) async {
      await pumpApp(t, engine: readyEngine(width: 8000, height: 6000));
      await openPhoto(t);
      await t.tap(find.byTooltip('Ampliar la imagen ×2 o ×4 con IA'));
      await t.pumpAndSettle();
      expect(find.text('Supera el máximo de 128 MP'), findsNWidgets(2));
      expect(find.textContaining('demasiado grande'), findsOneWidget);
      final go = t.widget<FilledButton>(
        find.byKey(const ValueKey('upscale-go')),
      );
      expect(go.onPressed, isNull);
    });

    test('formatMegapixels', () {
      expect(formatMegapixels(1200, 800), '1,0 MP');
      expect(formatMegapixels(4800, 3200), '15 MP');
    });
  });

  group('Desenfoque de fondo', () {
    Future<FakeEngine> startDepth(WidgetTester t) async {
      final (engine, _) = await pumpApp(t, engine: readyEngine());
      await openPhoto(t);
      await press(t, LogicalKeyboardKey.keyF);
      await t.tapAt(docToScreen(t, engine.doc, 300, 200));
      await t.pumpAndSettle();
      return engine;
    }

    testWidgets('tap previews without history; Apply commits', (t) async {
      final engine = await startDepth(t);
      final (strength, focus, commit) = engine.doc.depthCalls.single;
      expect(commit, isFalse);
      expect(strength, closeTo(0.6, 1e-9));
      expect(focus!.x, closeTo(300, 2));
      expect(engine.doc.depthPreview, isNotNull);

      final slider = find.byKey(const ValueKey('depth-strength'));
      await t.ensureVisible(slider);
      await t.drag(slider, const Offset(-40, 0));
      await t.pumpAndSettle();
      expect(engine.doc.depthCalls.last.$1, lessThan(0.6));
      expect(engine.doc.depthCalls.last.$3, isFalse);

      await t.ensureVisible(find.byKey(const ValueKey('depth-apply')));
      await t.tap(find.byKey(const ValueKey('depth-apply')));
      await t.pumpAndSettle();
      expect(engine.doc.depthCalls.last.$3, isTrue);
      expect(engine.doc.depthPreview, isNull);
      expect(find.textContaining('Desenfoque aplicado'), findsOneWidget);
    });

    testWidgets('Cancel drops the preview', (t) async {
      final engine = await startDepth(t);
      await t.ensureVisible(find.byKey(const ValueKey('depth-cancel')));
      await t.tap(find.byKey(const ValueKey('depth-cancel')));
      await t.pumpAndSettle();
      expect(engine.doc.calls, contains('cancelDepthBlur'));
      expect(engine.doc.depthPreview, isNull);
    });

    testWidgets('leaving the tool cancels the preview', (t) async {
      final engine = await startDepth(t);
      await press(t, LogicalKeyboardKey.keyH);
      expect(engine.doc.depthPreview, isNull);
    });

    testWidgets('undo cancels the preview without undoing more', (t) async {
      final engine = await startDepth(t);
      await ctrl(t, LogicalKeyboardKey.keyZ);
      expect(engine.doc.depthPreview, isNull);
      expect(engine.doc.calls, isNot(contains('undo')));
    });

    testWidgets('switching layer cancels the preview', (t) async {
      final engine = await startDepth(t);
      final c = controllerOf(t);
      await c.duplicateLayer(c.activeLayer!.id);
      await t.pumpAndSettle();
      expect(engine.doc.depthPreview, isNull);
    });

    testWidgets('saving cancels the preview first', (t) async {
      final engine = await startDepth(t);
      await ctrl(t, LogicalKeyboardKey.keyS);
      await t.tap(find.widgetWithText(FilledButton, 'Guardar'));
      await t.pumpAndSettle();
      final calls = engine.doc.calls;
      expect(
        calls.indexOf('cancelDepthBlur'),
        lessThan(calls.indexOf('saveProject')),
      );
      expect(engine.doc.depthPreview, isNull);
    });

    testWidgets('adds the depth map as a layer', (t) async {
      final engine = await startDepth(t);
      await t.ensureVisible(find.byKey(const ValueKey('depth-layer')));
      await t.tap(find.byKey(const ValueKey('depth-layer')));
      await t.pumpAndSettle();
      expect(engine.doc.layers.last.name, 'Profundidad');
      expect(
        find.textContaining('Mapa de profundidad añadido'),
        findsOneWidget,
      );
    });
  });

  testWidgets('the models dialog lists the five models', (t) async {
    await pumpApp(t);
    await openPhoto(t);
    await t.tap(find.byTooltip('Modelos de IA descargados'));
    await t.pumpAndSettle();
    for (final name in [
      'Segmentador de prueba',
      'Rellenador de prueba',
      'Segmentador interactivo',
      'Ampliador de prueba',
      'Profundidad de prueba',
    ]) {
      expect(find.textContaining(name), findsOneWidget, reason: name);
    }
  });
}
