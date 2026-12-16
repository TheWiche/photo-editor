import 'package:vora/src/services/project_store.dart';
import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';
import 'helpers.dart';

String status(WidgetTester t) =>
    t.widget<Text>(find.byKey(const ValueKey('save-status'))).data ?? '';

Future<void> flip(WidgetTester t) async {
  await t.tap(find.byTooltip('Voltear horizontalmente (espejo)'));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('Ctrl+S asks a name the first time, then saves in place', (
    t,
  ) async {
    final store = FakeProjectStore();
    final (engine, _) = await pumpApp(t, store: store);
    await openPhoto(t);
    expect(find.byKey(const ValueKey('save-status')), findsNothing);
    await flip(t);
    expect(status(t), 'Sin guardar');

    await ctrl(t, LogicalKeyboardKey.keyS);
    expect(find.text('Guardar proyecto'), findsOneWidget);
    final field = find.byKey(const ValueKey('project-name'));
    expect(t.widget<TextField>(field).controller!.text, 'foto');
    await t.enterText(field, 'Viaje');
    await t.tap(find.widgetWithText(FilledButton, 'Guardar'));
    await t.pumpAndSettle();

    expect(store.entries.values.single.name, 'Viaje');
    expect(store.entries.values.single.width, 1200);
    expect(engine.doc.calls, containsAll(['saveProject', 'thumbnail']));
    expect(status(t), 'Guardado');
    expect(find.text('Viaje'), findsOneWidget);
    expect(find.textContaining('Proyecto «Viaje» guardado'), findsOneWidget);

    await flip(t);
    expect(status(t), 'Sin guardar');
    await t.tap(find.widgetWithText(OutlinedButton, 'Guardar'));
    await t.pumpAndSettle();
    expect(
      find.text('Guardar proyecto'),
      findsNothing,
      reason: 'no name dialog',
    );
    expect(store.entries, hasLength(1));
    expect(status(t), 'Guardado');

    // "Save as" creates a second project.
    await ctrl(t, LogicalKeyboardKey.keyS, shift: true);
    expect(find.text('Guardar como proyecto nuevo'), findsOneWidget);
    expect(t.widget<TextField>(field).controller!.text, 'Viaje (copia)');
    await t.tap(find.widgetWithText(FilledButton, 'Guardar'));
    await t.pumpAndSettle();
    expect(store.entries, hasLength(2));
  });

  testWidgets('Mis proyectos: open, rename and delete', (t) async {
    final engine = FakeEngine();
    final store = FakeProjectStore()
      ..seed(
        'Montaña',
        engine.seedProject('Montaña'),
        modified: DateTime(2025, 3, 4, 9, 5),
      )
      ..seed('Playa', engine.seedProject('Playa', width: 640, height: 480));
    await pumpApp(t, engine: engine, store: store);

    // The welcome screen lists them.
    expect(find.text('Mis proyectos'), findsOneWidget);
    expect(find.text('Montaña'), findsOneWidget);
    expect(find.text('Playa'), findsOneWidget);
    expect(find.text('4 mar 2025, 09:05'), findsOneWidget);

    await t.tap(find.byTooltip('Opciones de «Playa»'));
    await t.pumpAndSettle();
    await t.tap(find.text('Renombrar'));
    await t.pumpAndSettle();
    expect(find.text('Renombrar proyecto'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('project-name')), 'Playa 2');
    await t.tap(find.widgetWithText(FilledButton, 'Renombrar'));
    await t.pumpAndSettle();
    expect(find.text('Playa 2'), findsOneWidget);
    expect(store.entries.values.map((e) => e.name), contains('Playa 2'));

    await t.tap(find.byTooltip('Opciones de «Montaña»'));
    await t.pumpAndSettle();
    await t.tap(find.text('Eliminar'));
    await t.pumpAndSettle();
    expect(find.text('¿Eliminar el proyecto?'), findsOneWidget);
    await t.tap(find.widgetWithText(FilledButton, 'Eliminar'));
    await t.pumpAndSettle();
    expect(find.text('Montaña'), findsNothing);
    expect(store.entries, hasLength(1));

    await t.tap(find.text('Playa 2'));
    await t.pumpAndSettle();
    expect(engine.docs, hasLength(1));
    expect(find.text('640 × 480 px'), findsOneWidget);
    expect(status(t), 'Guardado');

    // From the editor, the projects page lists them too.
    await t.tap(find.byTooltip('Mis proyectos'));
    await t.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'Mis proyectos'), findsOneWidget);
    expect(find.text('Playa 2'), findsOneWidget);
  });

  testWidgets('autosave runs after changes settle', (t) async {
    final store = FakeProjectStore();
    await pumpApp(t, store: store, autosaveDelay: const Duration(seconds: 2));
    await openPhoto(t);
    await t.pump(const Duration(seconds: 5));
    expect(store.autosaveWrites, 0, reason: 'nothing changed');

    // Tap and let the (instant) fake engine finish without advancing time.
    Future<void> quickFlip() async {
      await t.tap(find.byTooltip('Voltear horizontalmente (espejo)'));
      await t.pump();
      await t.pump();
    }

    await quickFlip();
    await t.pump(const Duration(seconds: 1));
    await quickFlip();
    await t.pump(const Duration(milliseconds: 1500));
    expect(store.autosaveWrites, 0, reason: 'debounced');
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(store.autosaveWrites, 1);
    expect(store.autosaveInfo!.name, 'foto.jpg');
    expect(store.autosaveInfo!.projectId, isNull);
  });

  testWidgets('offers to recover unsaved work after a crash', (t) async {
    final engine = FakeEngine();
    final store = FakeProjectStore()
      ..autosaveData = engine.seedProject('Retrato', width: 500, height: 700)
      ..autosaveInfo = AutosaveInfo(
        name: 'retrato.jpg',
        savedAt: DateTime(2026, 2, 1, 18, 30),
      );
    await pumpApp(t, engine: engine, store: store);
    expect(find.text('Recuperar trabajo sin guardar'), findsOneWidget);
    expect(find.textContaining('«retrato.jpg»'), findsOneWidget);
    await t.tap(find.text('Recuperar'));
    await t.pumpAndSettle();
    expect(engine.docs, hasLength(1));
    expect(find.text('500 × 700 px'), findsOneWidget);
    expect(status(t), 'Sin guardar');
    expect(find.textContaining('Trabajo recuperado'), findsOneWidget);
  });

  testWidgets('discarding the recovery deletes the autosave', (t) async {
    final engine = FakeEngine();
    final store = FakeProjectStore()
      ..autosaveData = engine.seedProject('Retrato')
      ..autosaveInfo = AutosaveInfo(
        name: 'retrato.jpg',
        savedAt: DateTime(2026, 2, 1),
      );
    await pumpApp(t, engine: engine, store: store);
    await t.tap(find.text('Descartar'));
    await t.pumpAndSettle();
    expect(engine.docs, isEmpty);
    expect(store.autosaveInfo, isNull);
    expect(find.text('Abrir foto'), findsOneWidget);
  });

  testWidgets('warns before replacing unsaved work', (t) async {
    final (engine, _) = await pumpApp(t);
    await openPhoto(t);

    // No changes: no question.
    await ctrl(t, LogicalKeyboardKey.keyO);
    expect(find.text('Hay cambios sin guardar'), findsNothing);
    expect(engine.docs, hasLength(2));

    await flip(t);
    await ctrl(t, LogicalKeyboardKey.keyO);
    expect(find.text('Hay cambios sin guardar'), findsOneWidget);
    await t.tap(find.text('Cancelar'));
    await t.pumpAndSettle();
    expect(engine.docs, hasLength(2));

    await t.tap(find.byTooltip('Abrir otra foto (Ctrl+O)'));
    await t.pumpAndSettle();
    await t.tap(find.text('Descartar cambios'));
    await t.pumpAndSettle();
    expect(engine.docs, hasLength(3));
  });
}
