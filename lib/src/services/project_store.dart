import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

class ProjectEntry {
  const ProjectEntry({
    required this.id,
    required this.name,
    required this.modified,
    required this.width,
    required this.height,
    this.thumbnail,
  });

  final String id;
  final String name;
  final DateTime modified;
  final int width;
  final int height;

  /// PNG bytes, may be missing.
  final Uint8List? thumbnail;

  ProjectEntry copyWith({String? name, DateTime? modified}) => ProjectEntry(
    id: id,
    name: name ?? this.name,
    modified: modified ?? this.modified,
    width: width,
    height: height,
    thumbnail: thumbnail,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'modified': modified.toIso8601String(),
    'width': width,
    'height': height,
  };

  static ProjectEntry fromJson(Map<String, Object?> j, Uint8List? thumb) =>
      ProjectEntry(
        id: j['id'] as String,
        name: j['name'] as String? ?? 'Sin título',
        modified:
            DateTime.tryParse(j['modified'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        width: (j['width'] as num?)?.toInt() ?? 0,
        height: (j['height'] as num?)?.toInt() ?? 0,
        thumbnail: thumb,
      );
}

/// What an autosave belongs to.
class AutosaveInfo {
  const AutosaveInfo({
    required this.name,
    required this.savedAt,
    this.projectId,
  });

  /// Project it was saved from, null when the work was never saved.
  final String? projectId;
  final String name;
  final DateTime savedAt;

  Map<String, Object?> toJson() => {
    'projectId': projectId,
    'name': name,
    'savedAt': savedAt.toIso8601String(),
  };

  static AutosaveInfo fromJson(Map<String, Object?> j) => AutosaveInfo(
    projectId: j['projectId'] as String?,
    name: j['name'] as String? ?? 'Sin título',
    savedAt:
        DateTime.tryParse(j['savedAt'] as String? ?? '') ?? DateTime.now(),
  );
}

/// "Mis proyectos" plus the crash-recovery autosave.
abstract interface class ProjectStore {
  /// Most recently modified first.
  Future<List<ProjectEntry>> list();

  /// Creates a project (null [id]) or overwrites an existing one.
  Future<ProjectEntry> save({
    String? id,
    required String name,
    required Uint8List data,
    required Uint8List thumbnail,
    required int width,
    required int height,
  });

  Future<Uint8List> load(String id);
  Future<ProjectEntry> rename(String id, String name);
  Future<void> delete(String id);

  Future<void> writeAutosave(Uint8List data, AutosaveInfo info);
  Future<AutosaveInfo?> readAutosaveInfo();
  Future<Uint8List?> readAutosaveData();
  Future<void> clearAutosave();
}

/// Stores projects as files in `<app support>/projects`.
class FileProjectStore implements ProjectStore {
  FileProjectStore([this._dirOverride]);

  final Directory? _dirOverride;
  Directory? _dir;

  static const _ext = 'estudio';

  Future<Directory> _root() async {
    final cached = _dir;
    if (cached != null) return cached;
    final base = _dirOverride ?? await getApplicationSupportDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}projects');
    await dir.create(recursive: true);
    return _dir = dir;
  }

  Future<File> _file(String name) async =>
      File('${(await _root()).path}${Platform.pathSeparator}$name');

  /// Writes through a temporary file so a crash never leaves half a file.
  Future<void> _writeAtomic(File f, List<int> bytes) async {
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    if (await f.exists()) await f.delete();
    await tmp.rename(f.path);
  }

  @override
  Future<List<ProjectEntry>> list() async {
    final dir = await _root();
    final out = <ProjectEntry>[];
    await for (final e in dir.list()) {
      if (e is! File || !e.path.endsWith('.json')) continue;
      final base = e.uri.pathSegments.last;
      if (base == 'autosave.json') continue;
      try {
        final j = jsonDecode(await e.readAsString()) as Map<String, Object?>;
        final id = j['id'] as String;
        final thumbFile = await _file('$id.png');
        final thumb = await thumbFile.exists()
            ? await thumbFile.readAsBytes()
            : null;
        out.add(ProjectEntry.fromJson(j, thumb));
      } catch (_) {
        // Ignore unreadable metadata.
      }
    }
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  @override
  Future<ProjectEntry> save({
    String? id,
    required String name,
    required Uint8List data,
    required Uint8List thumbnail,
    required int width,
    required int height,
  }) async {
    final pid = id ?? 'p${DateTime.now().microsecondsSinceEpoch}';
    final entry = ProjectEntry(
      id: pid,
      name: name,
      modified: DateTime.now(),
      width: width,
      height: height,
      thumbnail: thumbnail,
    );
    await _writeAtomic(await _file('$pid.$_ext'), data);
    await _writeAtomic(await _file('$pid.png'), thumbnail);
    await _writeAtomic(
      await _file('$pid.json'),
      utf8.encode(jsonEncode(entry.toJson())),
    );
    return entry;
  }

  @override
  Future<Uint8List> load(String id) async =>
      (await _file('$id.$_ext')).readAsBytes();

  @override
  Future<ProjectEntry> rename(String id, String name) async {
    final meta = await _file('$id.json');
    final j = jsonDecode(await meta.readAsString()) as Map<String, Object?>;
    j['name'] = name;
    await _writeAtomic(meta, utf8.encode(jsonEncode(j)));
    final thumb = await _file('$id.png');
    return ProjectEntry.fromJson(
      j,
      await thumb.exists() ? await thumb.readAsBytes() : null,
    );
  }

  @override
  Future<void> delete(String id) async {
    for (final n in ['$id.$_ext', '$id.png', '$id.json']) {
      final f = await _file(n);
      if (await f.exists()) await f.delete();
    }
  }

  @override
  Future<void> writeAutosave(Uint8List data, AutosaveInfo info) async {
    await _writeAtomic(await _file('autosave.$_ext'), data);
    await _writeAtomic(
      await _file('autosave.json'),
      utf8.encode(jsonEncode(info.toJson())),
    );
  }

  @override
  Future<AutosaveInfo?> readAutosaveInfo() async {
    final meta = await _file('autosave.json');
    final data = await _file('autosave.$_ext');
    if (!await meta.exists() || !await data.exists()) return null;
    try {
      return AutosaveInfo.fromJson(
        jsonDecode(await meta.readAsString()) as Map<String, Object?>,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Uint8List?> readAutosaveData() async {
    final f = await _file('autosave.$_ext');
    return await f.exists() ? f.readAsBytes() : null;
  }

  @override
  Future<void> clearAutosave() async {
    for (final n in ['autosave.$_ext', 'autosave.json']) {
      final f = await _file(n);
      if (await f.exists()) await f.delete();
    }
  }
}
