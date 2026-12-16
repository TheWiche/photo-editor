import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../engine/engine.dart';

/// Turns an engine preview into a GPU image.
typedef PreviewDecoder = Future<ui.Image> Function(PreviewImage preview);

/// Default decoder: the engine returns straight alpha, Flutter expects
/// premultiplied pixels.
Future<ui.Image> decodePreview(PreviewImage preview) {
  final pixels = premultiply(preview.rgba);
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    preview.width,
    preview.height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

/// Returns premultiplied RGBA. Fully opaque input is returned unchanged.
Uint8List premultiply(Uint8List rgba) {
  var opaque = true;
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] != 255) {
      opaque = false;
      break;
    }
  }
  if (opaque) return rgba;
  final out = Uint8List.fromList(rgba);
  for (var i = 0; i + 3 < out.length; i += 4) {
    final a = out[i + 3];
    if (a == 255) continue;
    out[i] = (out[i] * a + 127) ~/ 255;
    out[i + 1] = (out[i + 1] * a + 127) ~/ 255;
    out[i + 2] = (out[i + 2] * a + 127) ~/ 255;
  }
  return out;
}
