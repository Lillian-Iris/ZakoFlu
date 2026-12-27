import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zakoflu-metadata-');
    Hive.init(p.join(root.path, 'hive'));
    SharedPreferences.setMockInitialValues({
      'custom_download_path': p.join(root.path, 'downloads'),
    });
    await StorageService.init();
  });

  tearDown(() async {
    await Hive.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'migrates an absolute cover path through the atomic metadata writer',
    () async {
      final workDir = Directory(p.join(root.path, 'downloads', '123456'))
        ..createSync(recursive: true);
      final metadataFile = File(p.join(workDir.path, 'work_metadata.json'));
      await metadataFile.writeAsString(
        jsonEncode({
          'id': 123456,
          'title': 'test work',
          'localCoverPath': '/absolute/cover.jpg',
        }),
      );

      final metadata = await DownloadService.instance.getWorkMetadata(123456);

      expect(metadata, isNotNull);
      expect(metadata!['localCoverPath'], 'cover.jpg');
      final stored =
          jsonDecode(await metadataFile.readAsString()) as Map<String, dynamic>;
      expect(stored['localCoverPath'], 'cover.jpg');
      expect(File('${metadataFile.path}.tmp').existsSync(), isFalse);
    },
  );
}
