import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';

/// Short, human readable description of an error for the UI.
String describeError(Object error) {
  String text;
  if (error is AnyhowException) {
    text = error.message;
  } else if (error is PanicException) {
    text = 'error interno del motor (${error.message})';
  } else if (error is FileSystemException) {
    text = error.osError?.message ?? error.message;
  } else if (error is SocketException) {
    text = 'sin conexión a internet o servidor no disponible';
  } else {
    text = error.toString();
  }
  text = text.trim();
  for (final prefix in ['Exception: ', 'Error: ']) {
    if (text.startsWith(prefix)) text = text.substring(prefix.length);
  }
  // Keep only the first line: backtraces are not for users.
  final nl = text.indexOf('\n');
  if (nl > 0) text = text.substring(0, nl);
  if (text.length > 240) text = '${text.substring(0, 240)}…';
  return text.isEmpty ? 'error desconocido' : text;
}
