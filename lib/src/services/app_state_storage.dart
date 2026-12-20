import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Test-only base directory override for self-managed app state files.
@visibleForTesting
Future<Directory> Function()? debugAppStateDirectoryProvider;

/// Directory for local state that should not live in SharedPreferences.
Future<Directory> getZakoFluStateDirectory() async {
  final provider = debugAppStateDirectoryProvider;
  final base = provider != null
      ? await provider()
      : await getApplicationSupportDirectory();
  final dir = Directory(p.join(base.path, 'zakoflu_state'));
  if (!await dir.exists()) {
    await dir.create(recursive: true);
  }
  return dir;
}

/// Writes [contents] to [file] through a temporary file in the same directory.
Future<void> writeTextFileAtomically(File file, String contents) async {
  final parent = file.parent;
  if (!await parent.exists()) {
    await parent.create(recursive: true);
  }
  final temp = File('${file.path}.tmp');
  await temp.writeAsString(contents, flush: true);
  try {
    await temp.rename(file.path);
  } on FileSystemException {
    // Some filesystems cannot rename over an existing file; fall back to a
    // direct write while still removing the temporary file.
    await file.writeAsString(contents, flush: true);
    if (await temp.exists()) {
      await temp.delete();
    }
  }
}

Future<void> deleteFileIfExists(File file) async {
  if (await file.exists()) {
    await file.delete();
  }
}
