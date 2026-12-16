import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/app.dart';
import 'src/engine/rust_engine.dart';
import 'src/rust/frb_generated.dart';
import 'src/services/platform_services.dart';
import 'src/services/project_store.dart';

/// Licences of bundled components that pub does not know about.
Stream<LicenseEntry> _bundledLicenses() async* {
  yield LicenseEntryWithLineBreaks([
    'Noto Sans',
  ], await rootBundle.loadString('rust/assets/fonts/OFL.txt'));
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(_bundledLicenses);
  await RustLib.init();
  runApp(
    EstudioApp(
      engine: const RustPhotoEngine(),
      services: const DevicePlatformServices(),
      store: FileProjectStore(),
    ),
  );
}
