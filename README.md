# Vora

Editor de fotos nativo para Android y Windows: interfaz en Flutter y motor de imagen en Rust
(`flutter_rust_bridge`). Las imágenes se procesan en el dispositivo.

## Descargar

[Última versión](https://github.com/TheWiche/vora/releases/latest): APK para Android (ARM de 64 bits)
y ZIP para Windows 10/11 de 64 bits.

## Funciones

- Capas con opacidad y modos de fusión.
- Brillo, contraste, saturación y curva de tonos, no destructivos, con deshacer y rehacer.
- Recorte, rotación y volteo.
- Mover y escalar capas; capas de texto (Noto Sans, OFL-1.1).
- Selecciones: rectángulo, elipse, lazo y varita mágica, con difuminado.
- Pincel y borrador.
- Retoque: tampón de clonar, pincel corrector, difuminar y pixelar.
- Niveles con histograma y HSL por color.
- Borrador mágico con LaMa (Apache-2.0), ~200 MB, descarga única.
- Proyectos guardados, autoguardado y recuperación.
- Exportar a PNG, JPG y WebP (sin pérdida).
- Quitar fondo con ISNet general-use (Apache-2.0) sobre ONNX Runtime. El modelo (~170 MB) se
  descarga una sola vez.

## Compilar

Requisitos: Flutter 3.44+, Rust estable (con los targets de Android), Android SDK/NDK y Visual
Studio Build Tools con C++.

```sh
flutter run -d windows
flutter build windows --release
flutter build apk --release --split-per-abi --target-platform android-arm64
```

Tras cambiar `rust/src/api/`: `flutter_rust_bridge_codegen generate`.

## Pruebas

```sh
flutter test
cargo test --manifest-path rust/Cargo.toml
flutter test integration_test/engine_test.dart -d windows --dart-define=MODEL_DIR=<carpeta del modelo>
```
