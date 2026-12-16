import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import '../services/platform_services.dart';
import '../services/project_store.dart';
import 'errors.dart';
import 'preview_decoder.dart';

/// A notice for the user (snackbar).
/// Result of a long AI operation that can be cancelled.
enum AiOutcome { done, cancelled, failed }

class AppNotice {
  const AppNotice(this.text, {this.isError = false});

  final String text;
  final bool isError;
}

/// Owns the open document and serialises every engine call.
///
/// Engine calls run one at a time, in order. Drags are coalesced: while one
/// live update is running only the newest pending value is kept, and at most
/// one preview render is queued, so the latest value always wins.
class EditorController extends ChangeNotifier {
  EditorController({
    required this.engine,
    required this.services,
    required this.store,
    PreviewDecoder? decoder,
    this.previewMaxSide = 2048,
    this.autosaveDelay = const Duration(seconds: 3),
  }) : decoder = decoder ?? decodePreview;

  final PhotoEngine engine;
  final PlatformServices services;
  final ProjectStore store;
  final PreviewDecoder decoder;
  final int previewMaxSide;
  final Duration autosaveDelay;

  EditorDocument? _doc;
  String? _docName;
  DocInfo? _info;
  ui.Image? _preview;
  ui.Image? _selectionMask;
  int _previewSerial = 0;
  int _documentSerial = 0;
  String? _busyLabel;
  int _busyCount = 0;
  bool _disposed = false;

  ProjectEntry? _project;
  int? _baselineRevision;
  int? _autosavedRevision;
  Timer? _autosaveTimer;
  List<ProjectEntry> _projects = const [];

  final _notices = StreamController<AppNotice>.broadcast();

  Future<void> _tail = Future.value();
  bool _renderQueued = false;
  bool _liveQueued = false;
  Future<void> Function(EditorDocument doc)? _pendingLive;

  bool get hasDocument => _doc != null;
  String? get documentName => _project?.name ?? _docName;
  DocInfo? get info => _info;
  LayerInfo? get activeLayer => _info?.active;
  ui.Image? get preview => _preview;

  /// Selection coverage (white, alpha = coverage), same scale as [preview].
  ui.Image? get selectionMask => _selectionMask;

  /// Increases every time a new preview is shown.
  int get previewSerial => _previewSerial;

  /// Increases every time another document is opened.
  int get documentSerial => _documentSerial;
  bool get isBusy => _busyCount > 0;
  String? get busyLabel => _busyLabel;
  bool get canUndo => _depthPreview || (_info?.canUndo ?? false);
  bool get canRedo => _info?.canRedo ?? false;
  bool get hasSelection => _info?.selection != null;
  Stream<AppNotice> get notices => _notices.stream;

  /// The saved project this document belongs to, if any.
  ProjectEntry? get project => _project;

  /// True when there are changes that are not in a saved project.
  bool get isDirty {
    final info = _info;
    if (info == null) return false;
    return info.revision != _baselineRevision;
  }

  List<ProjectEntry> get projects => _projects;

  /// Base file name without extension, for exports.
  String get baseName {
    final n = documentName ?? 'imagen';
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
      try {
        _refreshInfo();
      } catch (_) {}
      _scheduleRender();
      return false;
    } finally {
      _clearBusy(busy);
    }
  }

  void _refreshInfo() {
    final doc = _doc;
    if (doc == null) return;
    _info = doc.info();
    _maybeScheduleAutosave();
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
      ui.Image? mask;
      if (doc.info().selection != null) {
        final m = await doc.selectionMask(previewMaxSide);
        if (m != null) mask = await decoder(m);
      }
      if (_disposed || doc != _doc) {
        image.dispose();
        mask?.dispose();
        return;
      }
      final old = _preview;
      final oldMask = _selectionMask;
      _preview = image;
      _selectionMask = mask;
      _previewSerial++;
      _notify();
      old?.dispose();
      oldMask?.dispose();
    }).catchError((Object e) {
      _report('No se pudo actualizar la vista previa', e);
    });
  }

  /// Non-committing update (drag). Coalesced: only the newest wins.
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
    }).then(
      (_) => _scheduleRender(),
      onError: (Object e) {
        _report('No se pudo aplicar el cambio', e);
      },
    );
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

  void _install(EditorDocument doc, {required String name}) {
    final old = _doc;
    _doc = doc;
    _docName = name;
    _documentSerial++;
    _info = doc.info();
    _pendingLive = null;
    _autosaveTimer?.cancel();
    _autosavedRevision = null;
    _depthPreview = false;
    final oldPreview = _preview;
    final oldMask = _selectionMask;
    _preview = null;
    _selectionMask = null;
    oldPreview?.dispose();
    oldMask?.dispose();
    old?.dispose();
  }

  Future<bool> _openWith(
    String busy,
    String fail,
    Future<void> Function() body,
  ) async {
    _setBusy(busy);
    try {
      await body();
      _notify();
      _scheduleRender();
      return true;
    } catch (e) {
      _report(fail, e);
      return false;
    } finally {
      _clearBusy('');
    }
  }

  /// Opens a photo as a new, unsaved document. Any autosave is discarded,
  /// so callers must have confirmed that earlier work can be dropped.
  Future<bool> openImage(PickedImage file) => _openWith(
    'Abriendo ${file.name}…',
    'No se pudo abrir «${file.name}»',
    () async {
      final doc = await _serial(() => engine.open(file.bytes, file.name));
      _install(doc, name: file.name);
      _project = null;
      _baselineRevision = _info!.revision;
      await _clearAutosaveQuietly();
    },
  );

  Future<bool> openProject(ProjectEntry entry) => _openWith(
    'Abriendo «${entry.name}»…',
    'No se pudo abrir el proyecto «${entry.name}»',
    () async {
      final bytes = await store.load(entry.id);
      final doc = await _serial(() => engine.openProject(bytes));
      _install(doc, name: entry.name);
      _project = entry;
      _baselineRevision = _info!.revision;
      await _clearAutosaveQuietly();
    },
  );

  /// Reopens the work left by an unclean exit. It stays "unsaved" (and the
  /// autosave is kept) until the user saves it.
  Future<bool> recoverAutosave(AutosaveInfo info) => _openWith(
    'Recuperando «${info.name}»…',
    'No se pudo recuperar el trabajo',
    () async {
      final bytes = await store.readAutosaveData();
      if (bytes == null) throw StateError('la copia de seguridad no existe');
      final doc = await _serial(() => engine.openProject(bytes));
      _install(doc, name: info.name);
      ProjectEntry? entry;
      final id = info.projectId;
      if (id != null) {
        for (final p in await store.list()) {
          if (p.id == id) entry = p;
        }
      }
      _project = entry;
      _baselineRevision = null;
      _autosavedRevision = _info!.revision;
    },
  );

  Future<void> discardAutosave() => _clearAutosaveQuietly();

  Future<void> _clearAutosaveQuietly() async {
    _autosaveTimer?.cancel();
    try {
      await store.clearAutosave();
    } catch (e) {
      debugPrint('clearAutosave: $e');
    }
  }

  /// Closes the document, dropping unsaved work and its autosave.
  Future<void> closeDocument() async {
    final old = _doc;
    _doc = null;
    _docName = null;
    _info = null;
    _project = null;
    final p = _preview;
    final m = _selectionMask;
    _preview = null;
    _selectionMask = null;
    p?.dispose();
    m?.dispose();
    old?.dispose();
    await _clearAutosaveQuietly();
    _notify();
  }

  // -------------------------------------------------------------- projects

  /// Saves into "Mis proyectos", overwriting the current project unless
  /// [asNew]. [name] renames it (defaults to the current name).
  Future<bool> saveProject({String? name, bool asNew = false}) async {
    final doc = _doc;
    if (doc == null) return false;
    // A depth blur preview is not part of the work until it is applied.
    await cancelDepthBlur();
    final projectName = name ?? _project?.name ?? baseName;
    _setBusy('Guardando proyecto…');
    try {
      final (data, thumb, info) = await _serial(() async {
        final data = await doc.saveProject();
        final thumb = await doc.thumbnail(320);
        return (data, thumb, doc.info());
      });
      final entry = await store.save(
        id: asNew ? null : _project?.id,
        name: projectName,
        data: data,
        thumbnail: thumb,
        width: info.width,
        height: info.height,
      );
      _project = entry;
      _baselineRevision = info.revision;
      await _clearAutosaveQuietly();
      await refreshProjects();
      notify('Proyecto «${entry.name}» guardado');
      return true;
    } catch (e) {
      _report('No se pudo guardar el proyecto', e);
      return false;
    } finally {
      _clearBusy('');
    }
  }

  Future<void> refreshProjects() async {
    try {
      _projects = await store.list();
    } catch (e) {
      _report('No se pudo leer «Mis proyectos»', e);
    }
    _notify();
  }

  Future<void> renameProject(ProjectEntry entry, String name) async {
    try {
      final updated = await store.rename(entry.id, name);
      if (_project?.id == entry.id) _project = updated;
      await refreshProjects();
    } catch (e) {
      _report('No se pudo renombrar el proyecto', e);
    }
  }

  Future<void> deleteProject(ProjectEntry entry) async {
    try {
      await store.delete(entry.id);
      if (_project?.id == entry.id) {
        // The open document is now unsaved work again.
        _project = null;
        _baselineRevision = null;
        _maybeScheduleAutosave();
      }
      await refreshProjects();
    } catch (e) {
      _report('No se pudo eliminar el proyecto', e);
    }
  }

  void _maybeScheduleAutosave() {
    final info = _info;
    if (info == null || !isDirty || info.revision == _autosavedRevision) {
      return;
    }
    _autosaveTimer?.cancel();
    _autosaveTimer = Timer(autosaveDelay, _autosave);
  }

  Future<void> _autosave() async {
    final doc = _doc;
    if (doc == null || _disposed || !isDirty) return;
    try {
      final (data, revision) = await _serial(
        () async => (await doc.saveProject(), doc.info().revision),
      );
      if (doc != _doc) return;
      await store.writeAutosave(
        data,
        AutosaveInfo(
          projectId: _project?.id,
          name: documentName ?? 'Sin título',
          savedAt: DateTime.now(),
        ),
      );
      _autosavedRevision = revision;
    } catch (e) {
      debugPrint('autosave failed: $e');
    }
  }

  // ---------------------------------------------------------------- layers

  Future<bool> addLayer(PickedImage file) => _run(
    'No se pudo añadir la capa',
    (d) => d.addLayer(file.bytes, file.name),
    busy: 'Añadiendo capa…',
  );

  Future<bool> addEmptyLayer() =>
      _run('No se pudo añadir la capa', (d) => d.addEmptyLayer());

  Future<bool> duplicateLayer(int id) =>
      _run('No se pudo duplicar la capa', (d) => d.duplicateLayer(id));

  Future<bool> removeLayer(int id) =>
      _run('No se pudo eliminar la capa', (d) => d.removeLayer(id));

  Future<bool> moveLayer(int id, int toIndex) =>
      _run('No se pudo mover la capa', (d) => d.moveLayer(id, toIndex));

  Future<bool> setActive(int id) async {
    if (_info?.activeLayer == id) return true;
    await cancelDepthBlur();
    return _run('No se pudo seleccionar la capa', (d) => d.setActive(id));
  }

  Future<bool> setVisible(int id, bool visible) => _run(
    'No se pudo cambiar la visibilidad',
    (d) => d.setVisible(id, visible),
  );

  Future<bool> setBlend(int id, BlendMode blend) => _run(
    'No se pudo cambiar el modo de fusión',
    (d) => d.setBlend(id, blend),
  );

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

  Future<bool> setLayerPosition(int id, int x, int y, {required bool commit}) {
    if (!commit) {
      _live((d) => d.setLayerPosition(id, x, y, commit: false));
      return Future.value(true);
    }
    return _commit(
      'No se pudo mover la capa',
      (d) => d.setLayerPosition(id, x, y, commit: true),
    );
  }

  Future<bool> setLayerScale(int id, double scale, {required bool commit}) {
    final s = scale.clamp(0.05, 20.0);
    if (!commit) {
      _live((d) => d.setLayerScale(id, s, commit: false));
      return Future.value(true);
    }
    return _commit(
      'No se pudo escalar la capa',
      (d) => d.setLayerScale(id, s, commit: true),
    );
  }

  /// Adds a text layer; when [center] is given it is placed there.
  Future<bool> addTextLayer(TextSpec spec, {DocPoint? center}) =>
      _run('No se pudo añadir el texto', (d) async {
        await d.addTextLayer(spec);
        if (center == null) return;
        final layer = d.info().active;
        if (layer == null) return;
        final (_, _, w, h) = layer.bounds;
        await d.setLayerPosition(
          layer.id,
          (center.x - w / 2).round(),
          (center.y - h / 2).round(),
          commit: true,
        );
      });

  Future<bool> setText(int id, TextSpec spec) => _commit(
    'No se pudo cambiar el texto',
    (d) => d.setText(id, spec, commit: true),
  );

  // ------------------------------------------------------------- transform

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

  // ------------------------------------------------------------- selection

  static const _selFail = 'No se pudo seleccionar';

  Future<bool> selectRect(DocRect r, SelectionMode mode) =>
      _run(_selFail, (d) => d.selectRect(r, mode));

  Future<bool> selectEllipse(DocRect r, SelectionMode mode) =>
      _run(_selFail, (d) => d.selectEllipse(r, mode));

  Future<bool> selectPolygon(List<DocPoint> points, SelectionMode mode) =>
      _run(_selFail, (d) => d.selectPolygon(points, mode));

  Future<bool> selectWand(
    int x,
    int y, {
    required int tolerance,
    required bool contiguous,
    required SelectionMode mode,
  }) => _run(
    _selFail,
    (d) => d.selectWand(
      x,
      y,
      tolerance: tolerance,
      contiguous: contiguous,
      mode: mode,
    ),
  );

  Future<bool> selectAll() => _run(_selFail, (d) => d.selectAll());

  Future<bool> invertSelection() =>
      _run('No se pudo invertir la selección', (d) => d.invertSelection());

  Future<bool> featherSelection(double radius) => _run(
    'No se pudo difuminar la selección',
    (d) => d.featherSelection(radius),
  );

  Future<bool> deselect() {
    if (!hasSelection) return Future.value(true);
    return _run('No se pudo quitar la selección', (d) => d.deselect());
  }

  Future<bool> deleteSelection() =>
      _run('No se pudo borrar la selección', (d) => d.deleteSelection());

  Future<bool> copySelectionToLayer() => _run(
    'No se pudo copiar a una capa nueva',
    (d) => d.copySelectionToLayer(),
  );

  // --------------------------------------------------------------- painting

  Future<bool> paintStroke(
    List<DocPoint> points,
    BrushSettings brush, {
    required bool erase,
  }) => _run(
    erase ? 'No se pudo borrar' : 'No se pudo pintar',
    (d) => d.paintStroke(points, brush, erase: erase),
  );

  /// Clone stamp ([heal] false) or healing brush, copying from the pixel
  /// offset by ([dx], [dy]).
  Future<bool> cloneStroke(
    List<DocPoint> points,
    BrushSettings brush,
    double dx,
    double dy, {
    required bool heal,
  }) => _run(
    heal ? 'No se pudo corregir' : 'No se pudo clonar',
    (d) => heal
        ? d.healStroke(points, brush, dx, dy)
        : d.cloneStroke(points, brush, dx, dy),
  );

  Future<bool> effectStroke(
    List<DocPoint> points,
    BrushSettings brush,
    RetouchEffect effect,
    double strength,
  ) => _run(
    'No se pudo aplicar el efecto',
    (d) => d.effectStroke(points, brush, effect, strength),
  );

  Future<bool> applyEffectToSelection(RetouchEffect effect, double strength) =>
      _run(
        'No se pudo aplicar el efecto',
        (d) => d.applyEffectToSelection(effect, strength),
        busy: effect == RetouchEffect.blur ? 'Desenfocando…' : 'Pixelando…',
      );

  /// Luminance histogram of layer [id]; null on failure (not reported).
  Future<Uint32List?> histogram(int id) async {
    final doc = _doc;
    if (doc == null) return null;
    try {
      return await _serial(() async => _doc == doc ? doc.histogram(id) : null);
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------- smart selection

  bool _smartSelecting = false;

  /// True while a smart selection is being computed.
  bool get smartSelecting => _smartSelecting;

  /// Replaces the selection with the object marked by [points].
  Future<bool> smartSelect(List<SmartPoint> points, String modelPath) async {
    _smartSelecting = true;
    _notify();
    try {
      return await _run(
        'No se pudo seleccionar el objeto',
        (d) => d.smartSelect(points, modelPath),
      );
    } finally {
      _smartSelecting = false;
      _notify();
    }
  }

  // ---------------------------------------------------------------- upscale

  bool _cancelRequested = false;
  bool _longAiRunning = false;

  /// True while an upscale runs (it can be cancelled with [cancelAi]).
  bool get longAiRunning => _longAiRunning;

  /// Progress of the running upscale, 0..1.
  double aiProgress() {
    try {
      return engine.aiProgress().clamp(0.0, 1.0);
    } catch (_) {
      return 0;
    }
  }

  /// Asks the running upscale to stop. The document stays unchanged.
  void cancelAi() {
    if (!_longAiRunning) return;
    _cancelRequested = true;
    try {
      engine.aiCancel();
    } catch (_) {}
  }

  /// Enlarges the whole document. A cancelled run only shows a calm notice.
  Future<AiOutcome> upscale(int factor, String modelPath) async {
    final doc = _doc;
    if (doc == null) return AiOutcome.failed;
    await cancelDepthBlur();
    _cancelRequested = false;
    _longAiRunning = true;
    _notify();
    try {
      await _serial(() async {
        if (_doc != doc) return;
        await doc.upscale(factor, modelPath);
        _refreshInfo();
      });
      _scheduleRender();
      return AiOutcome.done;
    } catch (e) {
      if (_cancelRequested) {
        notify('Ampliación cancelada. La imagen no ha cambiado.');
        return AiOutcome.cancelled;
      }
      _report('No se pudo ampliar la imagen', e);
      return AiOutcome.failed;
    } finally {
      _longAiRunning = false;
      _cancelRequested = false;
      _notify();
    }
  }

  // -------------------------------------------------------------- depth blur

  bool _depthPreview = false;

  /// True while an uncommitted depth blur preview is shown.
  bool get depthPreviewActive => _depthPreview;

  /// Shows (commit false) or applies (commit true) the portrait blur.
  Future<bool> depthBlur(
    double strength,
    DocPoint? focus, {
    required bool commit,
    required String modelPath,
  }) async {
    final ok = await _run(
      commit ? 'No se pudo aplicar el desenfoque' : 'No se pudo desenfocar',
      (d) => d.depthBlur(strength, focus, commit: commit, modelPath: modelPath),
      busy: commit ? 'Aplicando desenfoque…' : 'Calculando desenfoque…',
    );
    _depthPreview = ok && !commit;
    _notify();
    return ok;
  }

  /// Drops the depth blur preview, if any.
  Future<void> cancelDepthBlur() async {
    if (!_depthPreview) return;
    _depthPreview = false;
    await _run('No se pudo cancelar el desenfoque', (d) => d.cancelDepthBlur());
  }

  Future<bool> addDepthLayer(String modelPath) async {
    await cancelDepthBlur();
    return _run(
      'No se pudo crear el mapa de profundidad',
      (d) => d.addDepthLayer(modelPath),
      busy: 'Calculando profundidad…',
    );
  }

  /// Magic eraser over [strokes], or over the selection when empty.
  Future<bool> eraseWithAi(List<Stroke> strokes, String modelPath) => _run(
    'No se pudo borrar con IA',
    (d) => d.eraseWithAi(strokes, modelPath),
    busy: 'Borrando objetos…',
  );

  // ------------------------------------------------------------------ misc

  /// While a depth blur preview is shown, undo just drops the preview.
  Future<bool> undo() async {
    if (_depthPreview) {
      await cancelDepthBlur();
      return true;
    }
    if (!canUndo) return false;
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
    _autosaveTimer?.cancel();
    _doc?.dispose();
    _doc = null;
    _preview?.dispose();
    _preview = null;
    _selectionMask?.dispose();
    _selectionMask = null;
    _notices.close();
    super.dispose();
  }
}
