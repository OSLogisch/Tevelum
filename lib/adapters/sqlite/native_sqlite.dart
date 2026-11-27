import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';

/// Resolve SQLite on the worker before it opens its first connection.
void configureNativeSqlite() {
  if (Platform.isIOS) {
    open.overrideFor(OperatingSystem.iOS, DynamicLibrary.process);
  } else if (Platform.isWindows) {
    final bundle = File(Platform.resolvedExecutable).parent.path;
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('$bundle\\sqlite3.dll'),
    );
  } else if (Platform.isLinux) {
    open.overrideFor(
      OperatingSystem.linux,
      () => DynamicLibrary.open('libsqlite3.so.0'),
    );
  }
}
