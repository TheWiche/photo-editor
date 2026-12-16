import 'package:estudio_foto/src/app.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';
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
  FakeProjectStore? store,
  Duration autosaveDelay = const Duration(seconds: 3),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final e = engine ?? FakeEngine();
  final s = services ?? FakeServices();
  await tester.pumpWidget(
    EstudioApp(
      engine: e,
      services: s,
      store: store ?? FakeProjectStore(),
      decoder: fakeDecoder,
      platform: platform,
      autosaveDelay: autosaveDelay,
    ),
  );
  await tester.pumpAndSettle();
  return (e, s);
}

/// Screen position of a document pixel.
Offset docToScreen(WidgetTester t, FakeDocument doc, double x, double y) {
  final r = t.getRect(find.byKey(const ValueKey('canvas-image')));
  return r.topLeft + Offset(x / doc.width * r.width, y / doc.height * r.height);
}

Future<void> press(WidgetTester tester, LogicalKeyboardKey k) async {
  await tester.sendKeyEvent(k);
  await tester.pumpAndSettle();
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

Future<void> ctrl(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool shift = false,
}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

/// Drags with the mouse through [points] (screen coordinates).
Future<void> mouseDrag(
  WidgetTester t,
  List<Offset> points, {
  int buttons = kPrimaryButton,
}) async {
  final g = await t.startGesture(
    points.first,
    kind: PointerDeviceKind.mouse,
    buttons: buttons,
  );
  for (final p in points.skip(1)) {
    await g.moveTo(p);
    await t.pump();
  }
  await g.up();
  await t.pumpAndSettle();
}

Finder sliderOf(String label) => find.descendant(
  of: find.byKey(ValueKey(label)),
  matching: find.byType(Slider),
);
