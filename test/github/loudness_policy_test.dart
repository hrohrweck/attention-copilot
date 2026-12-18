import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/instant_channel.dart';
import 'package:attention_copilot/github/loudness_policy.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:flutter_test/flutter_test.dart';

GhEvent _event(String id, GhEventKind kind) => GhEvent(
      id: id,
      kind: kind,
      repo: 'owner/repo',
      number: 42,
      title: 'Add the thing',
      url: 'https://github.com/owner/repo/pull/42',
      triggeredAt: DateTime.utc(2026, 1, 1, 12),
    );

/// In-memory [SeenSetStore]: no file IO, deterministic.
class _MemorySeenSetStore implements SeenSetStore {
  final List<String> _ids = [];
  String? _cursor;

  @override
  String? get loadIssue => null;

  @override
  List<String> get ids => List.unmodifiable(_ids);

  @override
  String? get cursor => _cursor;

  @override
  Future<void> load() async {}

  @override
  Future<bool> checkAndMark(String id) async {
    if (_ids.contains(id)) return false;
    _ids.add(id);
    return true;
  }

  @override
  Future<bool> hasSeen(String id) async => _ids.contains(id);

  @override
  Future<void> markSeen(String id) async {
    if (!_ids.contains(id)) _ids.add(id);
  }

  @override
  Future<void> setCursor(String? value) async => _cursor = value;
}

/// The banner-poster seam the channel emits to. It records the loudness
/// grade alongside each delivery so tests can assert the grade at the exact
/// point of posting. By construction this sink is a plain
/// `void Function(GhEvent)` callback: it has no `ring()` method and no
/// access to an `AlertSurfacePort`, so a GitHub event delivered here can
/// never reach the acknowledgement-gated fullscreen surface.
class _RecordingBannerSink {
  final List<(GhEvent, GhLoudness)> deliveries = [];

  void postBanner(GhEvent event) =>
      deliveries.add((event, loudnessFor(event.kind)));
}

void main() {
  group('loudnessFor', () {
    test('every GhEventKind is banner-grade', () {
      for (final kind in GhEventKind.values) {
        expect(loudnessFor(kind), GhLoudness.banner, reason: '$kind');
      }
    });

    test('no kind maps to fullscreen', () {
      for (final kind in GhEventKind.values) {
        expect(loudnessFor(kind), isNot(GhLoudness.fullscreen),
            reason: '$kind');
      }
    });

    test('comment events can never escalate to fullscreen', () {
      expect(loudnessFor(GhEventKind.comment), GhLoudness.banner);
      expect(loudnessFor(GhEventKind.comment),
          isNot(GhLoudness.fullscreen));
    });
  });

  group('deliverGhEvent', () {
    test('posts every kind to the banner poster exactly once, banner-grade',
        () {
      final sink = _RecordingBannerSink();
      final events = [
        for (final kind in GhEventKind.values)
          _event('notification:${kind.name}', kind),
      ];

      for (final event in events) {
        deliverGhEvent(event, postBanner: sink.postBanner);
      }

      expect(sink.deliveries.map((d) => d.$1), events);
      expect(
        sink.deliveries.map((d) => d.$2),
        everyElement(GhLoudness.banner),
      );
    });
  });

  group('GhInstantChannel emission through the loudness policy', () {
    GhInstantChannel makeChannel(_RecordingBannerSink sink) =>
        GhInstantChannel(
          store: _MemorySeenSetStore(),
          enabledKinds: GhEventKind.values.toSet(),
          onEvent: sink.postBanner,
        );

    test('every kind emits a banner-grade delivery to the recording sink',
        () async {
      final sink = _RecordingBannerSink();
      final channel = makeChannel(sink);
      final events = [
        for (final kind in GhEventKind.values)
          _event('notification:${kind.name}', kind),
      ];

      final emitted = await channel.ingest(events);

      expect(emitted, events);
      expect(sink.deliveries.map((d) => d.$1), events);
      expect(
        sink.deliveries.map((d) => d.$2),
        everyElement(GhLoudness.banner),
      );
    });

    test('the channel sink is the banner poster seam, not the alert surface',
        () async {
      final sink = _RecordingBannerSink();
      // The sink slot is typed as the plain poster callback the channel
      // constructor accepts; there is no surface `ring()` to call through
      // it. A comment event therefore can only ever post a banner.
      final void Function(GhEvent) poster = sink.postBanner;
      final channel = GhInstantChannel(
        store: _MemorySeenSetStore(),
        enabledKinds: GhEventKind.values.toSet(),
        onEvent: poster,
      );
      final comment = _event('comment:9001', GhEventKind.comment);

      expect(await channel.ingest([comment]), [comment]);
      expect(sink.deliveries, [(comment, GhLoudness.banner)]);
    });
  });
}
