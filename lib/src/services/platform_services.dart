import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PickedImage {
  const PickedImage({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;
}

/// Everything the UI needs from the operating system, behind an interface so
/// tests can replace it.
abstract interface class PlatformServices {
  /// Lets the user choose a PNG, JPEG or WebP file. Null when cancelled.
  Future<PickedImage?> pickImage({String? dialogTitle});

  /// Asks where to save [bytes] and writes them. Returns a user-facing
  /// description of where the file went, or null when cancelled.
  Future<String?> saveImage({
    required Uint8List bytes,
    required String fileName,
    required String mimeType,
    required String extension,
  });

  /// Private directory where downloaded models are kept.
  Future<String> modelDirectory();

  Future<bool> readFlag(String key);
  Future<void> writeFlag(String key, bool value);
}

class DevicePlatformServices implements PlatformServices {
  const DevicePlatformServices();

  static const imageExtensions = ['jpg', 'jpeg', 'png', 'webp'];

  @override
  Future<PickedImage?> pickImage({String? dialogTitle}) async {
    final file = await FilePicker.pickFile(
      dialogTitle: dialogTitle,
      type: FileType.custom,
      allowedExtensions: imageExtensions,
    );
    if (file == null) return null;
    return PickedImage(name: file.name, bytes: await file.readAsBytes());
  }

  @override
  Future<String?> saveImage({
    required Uint8List bytes,
    required String fileName,
    required String mimeType,
    required String extension,
  }) async {
    // Windows shows the native "Save as" dialog; Android shows the system
    // document picker, so the file lands where the user can see it.
    final uri = await FilePicker.saveFile(
      fileName: fileName,
      bytes: bytes,
      mimeType: mimeType,
      dialogTitle: 'Guardar imagen',
      windowsOptions: WindowsOptions(saveExtensions: [extension]),
    );
    if (uri == null) return null;
    if (uri.scheme == 'file') {
      final path = uri.toFilePath();
      final file = File(path);
      // Make sure the bytes are on disk even if the platform only returned
      // the chosen path.
      if (!await file.exists() || await file.length() != bytes.length) {
        await file.writeAsBytes(bytes, flush: true);
      }
      return path;
    }
    final last = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
    final decoded = Uri.decodeComponent(last);
    final colon = decoded.indexOf(':');
    final readable = colon >= 0 ? decoded.substring(colon + 1) : decoded;
    return readable.isEmpty ? fileName : readable;
  }

  @override
  Future<String> modelDirectory() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}models');
    await dir.create(recursive: true);
    return dir.path;
  }

  @override
  Future<bool> readFlag(String key) async =>
      await SharedPreferencesAsync().getBool(key) ?? false;

  @override
  Future<void> writeFlag(String key, bool value) =>
      SharedPreferencesAsync().setBool(key, value);
}
