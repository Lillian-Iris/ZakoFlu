import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:path/path.dart' as p;

void main() {
  test('writes text atomically and removes the temporary file', () async {
    final temp = await Directory.systemTemp.createTemp('zakoflu-atomic-');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final file = File(p.join(temp.path, 'nested', 'state.json'));

    await writeTextFileAtomically(file, '{"version":1}');

    expect(await file.readAsString(), '{"version":1}');
    expect(File('${file.path}.tmp').existsSync(), isFalse);

    await writeTextFileAtomically(file, '{"version":2}');

    expect(await file.readAsString(), '{"version":2}');
    expect(File('${file.path}.tmp').existsSync(), isFalse);
  });
}
