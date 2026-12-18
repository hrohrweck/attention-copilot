import 'dart:io';

import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/instant_channel.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// An unrelated presence fake: the channel never receives it, so it cannot
/// defer, retire, or otherwise react to it.
class _FakePresence {
  _FakePresence(this.state);

  String state;
}

GhEvent _event(String id, GhEventKind kind) => GhEvent(
      id: id,
      kind: kind,
      repo: 'owner/repo',
      number: 42,
      title: 'A pull request',
      url: 'https://github.com/owner/repo/pull/42',
      triggeredAt: DateTime.utc(2026, 1, 1, 12),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  FileSeenSetStore makeStore() =>
      FileSeenSetStore(directoryProvider: () async => tempDir);

  GhInstantChannel makeChannel(
    SeenSetStore store,
    List<GhEvent> sink, {
    Set<GhEventKind>? enabledKinds,
  }) =>
      GhInstantChannel(
        store: store,
        enabledKinds: enabledKinds ?? GhEventKind.values.toSet(),
        onEvent: sink.add,
      );

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('instant_channel_test_');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  group('GhInstantChannel', () {
    test('first delivery emits once; a duplicate delivery is suppressed',
        () async {
      final sink = <GhEvent>[];
      final channel = makeChannel(makeStore(), sink);
      final event = _event('notification:1', GhEventKind.comment);

      expect(await channel.ingest([event]), [event]);
      expect(sink, [event]);

      expect(await channel.ingest([event]), isEmpty);
      expect(sink, [event]);
    });

    test('an id already in the seen-set never reaches the sink', () async {
      final store = makeStore();
      await store.markSeen('notification:1');

      final sink = <GhEvent>[];
      final channel = makeChannel(store, sink);

      expect(
        await channel.ingest([_event('notification:1', GhEventKind.approval)]),
        isEmpty,
      );
      expect(sink, isEmpty);
    });

    test('the same id twice in one batch emits exactly once', () async {
      final sink = <GhEvent>[];
      final channel = makeChannel(makeStore(), sink);
      final first = _event('notification:1', GhEventKind.failedCheck);
      final again = _event('notification:1', GhEventKind.failedCheck);

      expect(await channel.ingest([first, again]), [first]);
      expect(sink, [first]);
    });

    test('a disabled kind is suppressed while other kinds still emit',
        () async {
      final sink = <GhEvent>[];
      final channel = makeChannel(
        makeStore(),
        sink,
        enabledKinds: {GhEventKind.approval, GhEventKind.comment},
      );
      final approval = _event('notification:1', GhEventKind.approval);
      final failed = _event('notification:2', GhEventKind.failedCheck);
      final comment = _event('notification:3', GhEventKind.comment);

      expect(await channel.ingest([approval, failed, comment]), [
        approval,
        comment,
      ]);
      expect(sink, [approval, comment]);
    });

    test('a disabled kind is not marked seen, so re-enabling still delivers',
        () async {
      final store = makeStore();
      final sink = <GhEvent>[];
      final disabled = makeChannel(
        store,
        sink,
        enabledKinds: {GhEventKind.approval},
      );
      final comment = _event('notification:1', GhEventKind.comment);

      expect(await disabled.ingest([comment]), isEmpty);
      expect(sink, isEmpty);
      expect(await store.hasSeen('notification:1'), isFalse);

      final enabled = makeChannel(store, sink);
      expect(await enabled.ingest([comment]), [comment]);
      expect(sink, [comment]);
    });

    test('a new channel over the same backing store suppresses the replay',
        () async {
      final event = _event('notification:1', GhEventKind.postMergeFailure);

      final firstSink = <GhEvent>[];
      final firstChannel = makeChannel(makeStore(), firstSink);
      expect(await firstChannel.ingest([event]), [event]);
      expect(firstSink, [event]);

      final restartedSink = <GhEvent>[];
      final restartedChannel = makeChannel(makeStore(), restartedSink);
      expect(await restartedChannel.ingest([event]), isEmpty);
      expect(restartedSink, isEmpty);
    });

    test('emits while an unrelated presence fake reports locked/away, and '
        'leaves a present agenda list untouched', () async {
      // The channel's constructor takes only the seen-set store, the enabled
      // kinds, and the sink - presence and agenda are not inputs, so by
      // construction it cannot see or change them. This fake and list exist
      // in the test only, to prove emission is presence-agnostic.
      final presence = _FakePresence('locked');
      final agenda = <String>['meeting-1', 'meeting-2'];
      final agendaBefore = List<String>.of(agenda);

      final sink = <GhEvent>[];
      final channel = makeChannel(makeStore(), sink);
      final event = _event('notification:1', GhEventKind.comment);

      presence.state = 'away';
      final emitted = await channel.ingest([event]);

      expect(emitted, [event]);
      expect(sink, [event]);
      expect(agenda, agendaBefore);
      expect(presence.state, 'away');
    });

    test('an empty batch emits nothing', () async {
      final sink = <GhEvent>[];
      final channel = makeChannel(makeStore(), sink);

      expect(await channel.ingest(const []), isEmpty);
      expect(sink, isEmpty);
    });
  });
}
