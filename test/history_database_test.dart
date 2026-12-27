import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/history_record.dart';
import 'package:kikoeru_flutter/src/models/work.dart';
import 'package:kikoeru_flutter/src/services/history_database.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => p.join(root, 'docs');

  @override
  Future<String?> getApplicationSupportPath() async => p.join(root, 'support');

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform originalProvider;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('zakoflu_history_test_');
    originalProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(root.path);
  });

  tearDown(() async {
    await HistoryDatabase.instance.close();
    PathProviderPlatform.instance = originalProvider;
    await root.delete(recursive: true);
  });

  test('inserts, updates and orders history records', () async {
    final db = HistoryDatabase.instance;
    final older = HistoryRecord(
      work: const Work(id: 1, title: 'older'),
      lastPlayedTime: DateTime(2026, 1, 1),
      lastPositionMs: 10,
    );
    final newer = HistoryRecord(
      work: const Work(id: 2, title: 'newer'),
      lastPlayedTime: DateTime(2026, 1, 2),
      lastPositionMs: 20,
    );

    await db.addOrUpdate(older);
    await db.addOrUpdate(newer);
    expect(await db.getHistoryCount(), 2);
    expect((await db.getAllHistory()).map((record) => record.work.id), [2, 1]);

    await db.addOrUpdate(older.copyWith(lastPositionMs: 99));
    expect(await db.getHistoryCount(), 2);
    final updated = await db.getHistoryByWorkId(1);
    expect(updated!.lastPositionMs, 99);
    expect(updated.work.title, 'older');
    expect((await db.getAllHistory(limit: 1)).single.work.id, 2);
  });

  test('deletes one record and clears all records', () async {
    final db = HistoryDatabase.instance;
    await db.addOrUpdate(
      HistoryRecord(
        work: const Work(id: 1, title: 'one'),
        lastPlayedTime: DateTime(2026, 1, 1),
      ),
    );
    await db.addOrUpdate(
      HistoryRecord(
        work: const Work(id: 2, title: 'two'),
        lastPlayedTime: DateTime(2026, 1, 2),
      ),
    );

    await db.delete(1);
    expect(await db.getHistoryByWorkId(1), isNull);
    expect(await db.getHistoryCount(), 1);

    await db.clear();
    expect(await db.getHistoryCount(), 0);
    expect(await db.getAllHistory(), isEmpty);
  });
}
