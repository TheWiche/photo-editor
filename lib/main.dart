import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/engine/rust_engine.dart';
import 'src/rust/frb_generated.dart';
import 'src/services/platform_services.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  runApp(
    const EstudioApp(
      engine: RustPhotoEngine(),
      services: DevicePlatformServices(),
    ),
  );
}
