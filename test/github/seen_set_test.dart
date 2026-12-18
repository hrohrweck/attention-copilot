import 'dart:io';

import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  FileSeenSetStore makeStore() =>
      FileSeenSetStore(directoryProvider: () async => tempDir);

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('seen_set_test_');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  group('FileSeenSetStore', () {
    test('markSeen then hasSeen is true, and a duplicate markSeen keeps one',
        () async {
      final store = makeStore();

      await store.markSeen('notification:12345');
      await store.markSeen('notification:12345');

      expect(await store.hasSeen('notification:12345'), isTrue);
      expect(await store.hasSeen('notification:99999'), isFalse);
      expect(store.ids, ['notification:12345']);
    });

    test('checkAndMark is true only for the first sighting of an id', () async {
      final store = makeStore();

      expect(await store.checkAndMark('42'), isTrue);
      expect(await store.checkAndMark('42'), isFalse);
      expect(await store.checkAndMark('43'), isTrue);
      expect(store.ids, ['42', '43']);
    });

    test('seen ids and cursor survive a restart over the same backing file',
        () async {
      final first = makeStore();
      await first.markSeen('notification:1');
      await first.markSeen('notification:2');
      await first.setCursor('2026-01-01T00:00:00Z');

      final restarted = makeStore();
      await restarted.load();

      expect(await restarted.hasSeen('notification:1'), isTrue);
      expect(await restarted.hasSeen('notification:2'), isTrue);
      expect(await restarted.checkAndMark('notification:1'), isFalse);
      expect(restarted.ids, ['notification:1', 'notification:2']);
      expect(restarted.cursor, '2026-01-01T00:00:00Z');
    });

    test('the cursor round-trips an ETag-shaped value too', () async {
      final store = makeStore();
      expect(store.cursor, isNull);

      await store.setCursor('W/"686897696a7c876b7e"');

      final restarted = makeStore();
      await restarted.load();
      expect(restarted.cursor, 'W/"686897696a7c876b7e"');
    });

    test('inserting beyond the cap prunes the oldest ids, never exceeding it',
        () async {
      final store = makeStore();

      for (var i = 0; i < seenSetMaxIds + 5; i++) {
        await store.markSeen('notification:$i');
      }

      expect(store.ids.length, seenSetMaxIds);
      expect(await store.hasSeen('notification:4'), isFalse);
      expect(await store.hasSeen('notification:5'), isTrue);
      expect(await store.hasSeen('notification:${seenSetMaxIds + 4}'), isTrue);

      final restarted = makeStore();
      await restarted.load();
      expect(restarted.ids.length, seenSetMaxIds);
      expect(await restarted.hasSeen('notification:0'), isFalse);
    });

    test('a missing backing file loads as empty with no load issue', () async {
      final store = makeStore();

      await store.load();

      expect(store.loadIssue, isNull);
      expect(store.ids, isEmpty);
      expect(store.cursor, isNull);
      expect(await store.hasSeen('notification:1'), isFalse);
    });

    test('a corrupt backing file loads as empty instead of throwing', () async {
      final file = File('${tempDir.path}/${FileSeenSetStore.fileName}');
      await file.writeAsString('{ this is not valid json');

      final store = makeStore();
      await store.load();

      expect(store.ids, isEmpty);
      expect(store.cursor, isNull);
      expect(store.loadIssue, 'corrupt-seen-set');
      expect(await file.exists(), isFalse);

      await store.markSeen('notification:7');
      expect(await store.hasSeen('notification:7'), isTrue);
    });

    test('a JSON document that is not an object is treated as corrupt',
        () async {
      final file = File('${tempDir.path}/${FileSeenSetStore.fileName}');
      await file.writeAsString('[1, 2, 3]');

      final store = makeStore();
      await store.load();

      expect(store.ids, isEmpty);
      expect(store.loadIssue, 'corrupt-seen-set');
    });
  });
}
