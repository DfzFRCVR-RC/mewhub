import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/paths.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mewhub_sqlite_test');
    AppPaths.support = tmp;
    AppPaths.cache = tmp;
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test('database uses no UPSERT syntax incompatible with Android 10 SQLite 3.22', () {
    final source = File('lib/data/database.dart').readAsStringSync();
    expect(source, isNot(contains('ON CONFLICT(')));
    expect(source, isNot(contains('excluded.input_tokens')));
  });

  test('recordAppLaunch and recordUsage increment correctly on repeated calls', () async {
    final db = await AppDatabase.open('${tmp.path}/android10.db');
    addTearDown(db.close);
    await db.recordAppLaunch();
    await db.recordAppLaunch();
    await db.recordAppLaunch();
    expect(await db.appLaunchCount(), 3);

    await db.recordUsage('m1', 'Model One', 10, 20, 5);
    await db.recordUsage('m1', 'Model One', 3, 7, 1, source: 'chat');
    await db.recordUsage('m1', 'Model One', 2, 4, 0, source: 'work');
    final rows = await db.rawUsage();
    expect(rows, hasLength(2));
    final chat = rows.firstWhere((r) => r['source'] == 'chat');
    expect(chat['requests'], 2);
    expect(chat['input_tokens'], 13);
    expect(chat['output_tokens'], 27);
    expect(chat['cached_tokens'], 6);
    final work = rows.firstWhere((r) => r['source'] == 'work');
    expect(work['requests'], 1);
    expect(work['input_tokens'], 2);
  });

  test('fresh settings have three SVG-avatar personas and user name Miao', () {
    final s = AppSettings.initial();
    expect(s.display.userName, 'Miao');
    expect(s.providers, hasLength(1));
    expect(s.providers.single.name, 'Miaowu');
    expect(s.assistants.map((a) => a.name), ['猫娘', '女仆', '三月七']);
    for (final a in s.assistants) {
      expect(a.avatar, startsWith('assets/icons/'));
      expect(a.avatar, endsWith('.svg'));
      expect(File(a.avatar).existsSync(), isTrue);
      expect(a.systemPrompt.length, greaterThan(500));
    }
  });
}
