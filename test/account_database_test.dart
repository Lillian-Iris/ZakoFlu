import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/account.dart';
import 'package:kikoeru_flutter/src/services/account_database.dart';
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
    root = await Directory.systemTemp.createTemp('zakoflu_account_test_');
    originalProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(root.path);
  });

  tearDown(() async {
    await AccountDatabase.instance.close();
    PathProviderPlatform.instance = originalProvider;
    await root.delete(recursive: true);
  });

  test('creates, activates and switches accounts', () async {
    final db = AccountDatabase.instance;
    final first = await db.createAccount(
      const Account(
        username: 'first',
        password: 'one',
        host: 'https://one.example',
        isActive: true,
      ),
    );
    expect(first.id, isNotNull);

    final second = await db.createAccount(
      Account(
        username: 'second',
        password: 'two',
        host: 'https://two.example',
        isActive: false,
        createdAt: DateTime(2026, 1, 1),
        lastUsedAt: DateTime(2026, 1, 2),
      ),
    );
    expect(await db.getAllAccounts(), hasLength(2));
    expect((await db.getActiveAccount())!.username, 'first');

    await db.setActiveAccount(second.id!);
    expect((await db.getActiveAccount())!.username, 'second');
    expect((await db.getAccount(first.id!))!.isActive, isFalse);
  });

  test('updates and deletes accounts and reports a missing id', () async {
    final db = AccountDatabase.instance;
    final account = await db.createAccount(
      const Account(
        username: 'update-me',
        password: 'password',
        host: 'https://example',
        isActive: true,
      ),
    );

    final updated = account.copyWith(
      username: 'updated',
      serverCookie: 'cookie=value',
      isActive: true,
    );
    expect(await db.updateAccount(updated), 1);
    expect((await db.getAccount(account.id!))!.username, 'updated');
    expect((await db.getAccount(account.id!))!.serverCookie, 'cookie=value');

    await expectLater(db.setActiveAccount(999999), throwsStateError);
    expect(await db.deleteAccount(account.id!), 1);
    expect(await db.getAccount(account.id!), isNull);
  });
}
