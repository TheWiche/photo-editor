import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import '../services/platform_services.dart';
import 'errors.dart';
import 'preview_decoder.dart';

/// A notice for the user (snackbar).
class AppNotice {
  const AppNotice(this.text, {this.isError = false});

  final String text;
  final bool isError;
}

/// Owns the open document and serialises every engine call.
///
/// Engine calls run one at a time, in order. Slider drags are coalesced:
/// while one live update is running only the newest pending value is kept,
/// and at most one preview render is queued, so the latest value always wins.
class EditorController extends ChangeNotifier {
  EditorController({
    required this.engine,
    required this.services,
    PreviewDecoder? decoder,
    this.previewMaxSide = 2048,
  }) : decoder = decoder ?? decodePreview;

  final PhotoEngine engine;
  final PlatformServices services;
  final PreviewDecoder decoder;
  final int previewMaxSide;

  EditorDocument? _doc;
  String? _docName;
  DocInfo? _info;
  ui.Image? _preview;
  String? _busyLabel;
  int _busyCount = 0;
  bool _disposed = false;

  final _notices = StreamController<AppNotice>.broadcast();

  Future<void> _tail = Future.value();
  bool _renderQueued = false;
  bool _liveQueued = false;
  Future<void> Function(EditorDocument doc)? _pendingLive;

  bool get hasDocument => _doc != null;
  String? get documentName => _docName;
  DocInfo? get info => _info;
  LayerInfo? get activeLayer => _info?.active;
  ui.Image? get preview => _preview;
  bool get isBusy => _busyCount > 0;
  String? get busyLabel => _busyLabel;
  bool get canUndo => _info?.canUndo ?? false;
  bool get canRedo => _info?.canRedo ?? false;
  Stream<AppNotice> get notices => _notices.stream;

  /// Base file name without extension, for exports.
  String get baseName {
    final n = _docName ?? 'imagen';
    final dot = n.lastIndexOf('.');
    return dot > 0 ? n.substring(0, dot) : n;
  }

  void notify(String text, {bool isError = false}) {
    if (!_disposed) _notices.add(AppNotice(text, isError: isError));
  }

  // ---------------------------------------------------------------- queue

  Future<T> _serial<T>(Future<T> Function() task) {
    final result = _tail.then((_) => task());
    _tail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  void _setBusy(String? label) {
    if (label == null) return;
    _busyCount++;
    _busyLabel = label;
    _notify();
  }

  void _clearBusy(String? label) {
    if (label == null) return;
    _busyCount--;
    if (_busyCount == 0) _busyLabel = null;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _report(String context, Object error) {
    notify('$context: ${describeError(error)}', isError: true);
  }

  /// Runs [op] on the queue, then refreshes info and the preview.
  Future<bool> _run(
    String failMessage,
    Future<void> Function(EditorDocument doc) op, {
    String? busy,
  }) async {
    final doc = _doc;
    if (doc == null) return false;
    _setBusy(busy);
    try {
      await _serial(() async {
        if (_doc != doc) return;
        await op(doc);
        _refreshInfo();
      });
      _scheduleRender();
      return true;
    } catch (e) {
      _report(failMessage, e);
      // The document may have partially changed.
      try {
        _refreshInfo();
      } catch (_) {}
      return false;
    } finally {
      _clearBusy(busy);
    }
  }

  void _refreshInfo() {
    final doc = _doc;
    if (doc == null) return;
    _info = doc.info();
    _notify();
  }

  void _scheduleRender() {
    if (_doc == null || _renderQueued) return;
    _renderQueued = true;
    _serial(() async {
      _renderQueued = false;
      final doc = _doc;
      if (doc == null) return;
      final raw = await doc.renderPreview(previewMaxSide);
      final image = await decoder(raw);
      if (_disposed || doc != _doc) {
        image.dispose();
        return;
      }
      final old = _preview;
      _preview = image;
      _notify();
      old?.dispose();
    }).catchError((Object e) {
      _report('No se pudo actualizar la vista previa', e);
    });
  }

  /// Non-committing update (slider drag). Coalesced: only the newest wins.
  void _live(Future<void> Function(EditorDocument doc) op) {
    if (_doc == null) return;
    _pendingLive = op;
    if (_liveQueued) return;
    _liveQueued = true;
    _serial(() async {
      _liveQueued = false;
      final pending = _pendingLive;
      _pendingLive = null;
      final doc = _doc;
      if (pending != null && doc != null) await pending(doc);
    }).then((_) => _scheduleRender(), onError: (Object e) {
      _report('No se pudo aplicar el cambio', e);
    });
  }

  /// Committing update: drops any pending live value and adds history.
  Future<bool> _commit(
    String failMessage,
    Future<void> Function(EditorDocument doc) op,
  ) {
    _pendingLive = null;
    return _run(failMessage, op);
  }

  /// Completes once every queued engine call has finished.
  Future<void> idle() async {
    Future<void> t;
    do {
      t = _tail;
      await t;
    } while (t != _tail);
  }

  // ------------------------------------------------------------- document

  Future<bool> openImage(PickedImage file) async {
    _setBusy('Abriendo ${file.name}…');
    try {
      final doc = await _serial(() => engine.open(file.bytes, file.name));
      final info = doc.info();
      final old = _doc;
      _doc = doc;
      _docName = file.name;
      _info = info;
      _pendingLive = null;
      final oldPreview = _preview;
      _preview = null;
      oldPreview?.dispose();
      old?.dispose();
      _notify();
      _scheduleRender();
      return true;
    } catch (e) {
      _report('No se pudo abrir «${file.name}»', e);
      return false;
    } finally {
      _clearBusy('');
    }
  }

  void closeDocument() {
    final old = _doc;
    _doc = null;
    _docName = null;
    _info = null;
    final p = _preview;
    _preview = null;
    p?.dispose();
    old?.dispose();
    _notify();
  }

  Future<bool> addLayer(PickedImage file) => _run(
    'No se pudo añadir la capa',
    (d) => d.addLayer(file.bytes, file.name),
    busy: 'Añadiendo capa…',
  );

  Future<bool> duplicateLayer(int id) =>
      _run('No se pudo duplicar la capa', (d) => d.duplicateLayer(id));

  Future<bool> removeLayer(int id) =>
      _run('No se pudo eliminar la capa', (d) => d.removeLayer(id));

  Future<bool> moveLayer(int id, int toIndex) =>
      _run('No se pudo mover la capa', (d) => d.moveLayer(id, toIndex));

  Future<bool> setActive(int id) {
    if (_info?.activeLayer == id) return Future.value(true);
    return _run('No se pudo seleccionar la capa', (d) => d.setActive(id));
  }

  Future<bool> setVisible(int id, bool visible) => _run(
    'No se pudo cambiar la visibilidad',
    (d) => d.setVisible(id, visible),
  );

  Future<bool> setBlend(int id, BlendMode blend) =>
      _run('No se pudo cambiar el modo de fusión', (d) => d.setBlend(id, blend));

  /// While dragging pass `commit: false`; on release pass `commit: true`.
  Future<bool> setOpacity(int id, double opacity, {required bool commit}) {
    if (!commit) {
      _live((d) => d.setOpacity(id, opacity, commit: false));
      return Future.value(true);
    }
    return _commit(
      'No se pudo cambiar la opacidad',
      (d) => d.setOpacity(id, opacity, commit: true),
    );
  }

  /// While dragging pass `commit: false`; on release pass `commit: true`.
  Future<bool> setAdjustments(
    int id,
    Adjustments adjustments, {
    required bool commit,
  }) {
    if (!commit) {
      _live((d) => d.setAdjustments(id, adjustments, commit: false));
      return Future.value(true);
    }
    return _commit(
      'No se pudieron aplicar los ajustes',
      (d) => d.setAdjustments(id, adjustments, commit: true),
    );
  }

  Future<bool> rotate({required bool clockwise}) => _run(
    'No se pudo girar la imagen',
    (d) => d.rotate90(clockwise: clockwise),
    busy: 'Girando…',
  );

  Future<bool> flip({required bool horizontal}) => _run(
    'No se pudo voltear la imagen',
    (d) => d.flip(horizontal: horizontal),
    busy: 'Volteando…',
  );

  Future<bool> crop(int x, int y, int width, int height) => _run(
    'No se pudo recortar',
    (d) => d.crop(x, y, width, height),
    busy: 'Recortando…',
  );

  Future<bool> undo() {
    if (!canUndo) return Future.value(false);
    return _run('No se pudo deshacer', (d) => d.undo());
  }

  Future<bool> redo() {
    if (!canRedo) return Future.value(false);
    return _run('No se pudo rehacer', (d) => d.redo());
  }

  Future<bool> removeBackground(String modelPath) => _run(
    'No se pudo quitar el fondo',
    (d) => d.removeBackground(modelPath),
    busy: 'Quitando el fondo…',
  );

  /// Encodes the document. Null on failure (already reported).
  Future<Uint8List?> export(ExportFormat format, int quality) async {
    final doc = _doc;
    if (doc == null) return null;
    _setBusy('Exportando…');
    try {
      return await _serial(() => doc.export(format, quality));
    } catch (e) {
      _report('No se pudo exportar', e);
      return null;
    } finally {
      _clearBusy('');
    }
  }

  /// Shows a busy overlay while [task] runs outside the engine queue.
  Future<T> busyWhile<T>(String label, Future<T> Function() task) async {
    _setBusy(label);
    try {
      return await task();
    } finally {
      _clearBusy(label);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _doc?.dispose();
    _doc = null;
    _preview?.dispose();
    _preview = null;
    _notices.close();
    super.dispose();
  }
}
