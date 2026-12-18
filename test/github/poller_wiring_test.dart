/// Composition wiring test for the GitHub poller: container-level harness
/// (mirroring `test/app/test_fakes.dart` smoke patterns) proving one refresh
/// cycle polls once and posts banners for new enabled events, replays are
/// deduped by the seen-set, a toggled-off kind is neither posted nor marked
/// seen, rate-limit and rejected outcomes gate further polling, and the
/// agenda output is untouched by the poller.
library;

import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/app/notifications/notification_gateway.dart';
import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/github/github_auth.dart';
import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/poller.dart';
import 'package:attention_copilot/github/query_model.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../app/test_fakes.dart';

GhEvent _event(String id, GhEventKind kind) => GhEvent(
      id: id,
      kind: kind,
      repo: 'owner/repo',
      number: 42,
      title: 'Add the thing',
      url: 'https://github.com/owner/repo/pull/42',
      triggeredAt: DateTime.utc(2026, 9, 18, 12),
    );

/// Fake query client: counts polls, returns canned events or throws a canned
/// [GithubQueryException]. Extends the real client so the poller depends on
/// the exact production type; `pollOnce` is fully overridden (no HTTP runs).
class _FakeQueryClient extends GithubQueryClient {
  _FakeQueryClient()
      : super(
          client: http.Client(),
          tokenProvider: () => 'test-token',
          login: 'octocat',
        );

  int pollCount = 0;
  List<GhEvent> events = const [];
  GithubQueryException? failure;

  @override
  Future<List<GhEvent>> pollOnce({DateTime? since}) async {
    pollCount++;
    final error = failure;
    if (error != null) throw error;
    return events;
  }
}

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

/// Mutable-clock harness: the clock closure reads [now] on every call, so
/// reassigning it advances every consumer deterministically.
class _Harness {
  _Harness({required this.queryClient}) {
    container = ProviderContainer(
      overrides: [
        clockProvider.overrideWithValue(() => now),
        settingsStoreProvider.overrideWithValue(MemorySettingsStore()),
        secretStoreProvider.overrideWithValue(
          SecretStore(backend: MemorySecretBackend()),
        ),
        notificationGatewayProvider.overrideWithValue(gateway),
        githubSeenSetStoreProvider.overrideWithValue(store),
        githubQueryClientProvider.overrideWithValue(() async => queryClient),
        githubPollJitterProvider.overrideWithValue(() => 0.0),
        githubEnabledKindsProvider.overrideWith(
          (ref) => Set<GhEventKind>.unmodifiable(enabled),
        ),
      ],
    );
  }

  final _FakeQueryClient queryClient;
  final FakeNotificationGateway gateway = FakeNotificationGateway();
  final _MemorySeenSetStore store = _MemorySeenSetStore();

  DateTime now = DateTime.utc(2026, 9, 18, 12);
  Set<GhEventKind> enabled = GhEventKind.values.toSet();

  late final ProviderContainer container;

  Future<GithubPoller> poller() async {
    await container.read(settingsExtrasProvider.future);
    return container.read(githubPollerProvider);
  }

  void dispose() => container.dispose();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('one refresh cycle polls once and posts one macOS banner per new '
      'event', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final query = _FakeQueryClient()
      ..events = [
        _event('review:555', GhEventKind.approval),
        _event('comment:9001', GhEventKind.comment),
      ];
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);
    harness.gateway.posture = NotificationPermission.granted;

    final poller = await harness.poller();
    await poller.maybePoll();

    expect(query.pollCount, 1);
    expect(harness.gateway.shown, hasLength(2));
    expect(harness.gateway.shown[0].title, 'Add the thing');
    expect(harness.gateway.shown[0].body, contains('owner/repo'));
    expect(harness.gateway.shown[0].body, contains('#42'));

    // A second cycle inside the 5-minute gate must not poll again.
    await poller.maybePoll();
    expect(query.pollCount, 1);
    expect(harness.gateway.shown, hasLength(2));
  });

  test('replayed events in a second poll post nothing', () async {
    final query = _FakeQueryClient()
      ..events = [_event('review:555', GhEventKind.approval)];
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    final poller = await harness.poller();
    await poller.maybePoll();
    final recorder = harness.container.read(githubDeliveryRecorderProvider);
    expect(recorder.deliveries, hasLength(1));

    harness.now = harness.now.add(const Duration(minutes: 5));
    await poller.maybePoll();

    expect(query.pollCount, 2);
    expect(recorder.deliveries, hasLength(1));
  });

  test('off-macOS stub sink records deliveries and the gateway is untouched',
      () async {
    final query = _FakeQueryClient()
      ..events = [_event('check-run:777', GhEventKind.failedCheck)];
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    final poller = await harness.poller();
    await poller.maybePoll();

    expect(
      harness.container.read(githubDeliveryRecorderProvider).deliveries,
      hasLength(1),
    );
    expect(harness.gateway.shown, isEmpty);
  });

  test('toggled-off kind posts nothing and is not marked seen; re-enabling '
      'later delivers it', () async {
    final comment = _event('comment:9001', GhEventKind.comment);
    final query = _FakeQueryClient()..events = [comment];
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);
    harness.enabled = {GhEventKind.approval};

    final poller = await harness.poller();
    await poller.maybePoll();

    final recorder = harness.container.read(githubDeliveryRecorderProvider);
    expect(query.pollCount, 1);
    expect(recorder.deliveries, isEmpty);
    expect(await harness.store.hasSeen(comment.id), isFalse);

    harness.enabled = GhEventKind.values.toSet();
    harness.container.invalidate(githubEnabledKindsProvider);
    harness.now = harness.now.add(const Duration(minutes: 5));
    await poller.maybePoll();

    expect(query.pollCount, 2);
    expect(recorder.deliveries, [comment]);
    expect(await harness.store.hasSeen(comment.id), isTrue);
  });

  test('rate-limit outcome pauses polling until the resume instant', () async {
    final query = _FakeQueryClient();
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);
    final resumeAt = harness.now.add(const Duration(minutes: 10));
    query.failure = GithubQueryException(
      GithubAuthOutcome.rateLimited(
        retryDelay: const Duration(minutes: 10),
        resumeAt: resumeAt,
      ),
    );

    final poller = await harness.poller();
    await poller.maybePoll();

    expect(query.pollCount, 1);
    final limited = harness.container.read(githubPollStateProvider);
    expect(limited.status, GithubPollStatus.rateLimited);
    expect(limited.resumeAt, resumeAt);

    // Past the 5-minute gate but before resumeAt: still no request.
    harness.now = harness.now.add(const Duration(minutes: 5));
    await poller.maybePoll();
    expect(query.pollCount, 1);

    // At resumeAt polling resumes and the new event is delivered.
    harness.now = resumeAt;
    query.failure = null;
    query.events = [_event('review:555', GhEventKind.approval)];
    await poller.maybePoll();

    expect(query.pollCount, 2);
    expect(
      harness.container.read(githubDeliveryRecorderProvider).deliveries,
      hasLength(1),
    );
    expect(
      harness.container.read(githubPollStateProvider).status,
      GithubPollStatus.ok,
    );
  });

  test('rejected token stops polling and records the failure state',
      () async {
    final query = _FakeQueryClient()
      ..failure =
          const GithubQueryException(GithubAuthOutcome.rejected());
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    final poller = await harness.poller();
    await poller.maybePoll();

    expect(query.pollCount, 1);
    final state = harness.container.read(githubPollStateProvider);
    expect(state.status, GithubPollStatus.rejected);
    expect(state.outcome?.status, GithubAuthStatus.rejected);
    expect(
      harness.container.read(githubDeliveryRecorderProvider).deliveries,
      isEmpty,
    );

    // Even long after the cadence gate, a rejected token is never retried.
    harness.now = harness.now.add(const Duration(hours: 1));
    await poller.maybePoll();
    expect(query.pollCount, 1);
  });

  test('agenda output is identical with GitHub events and with none',
      () async {
    Future<List<String>> agendaIds(_FakeQueryClient query) async {
      final harness = SmokeHarness(anySourceConfigured: true);
      final container = ProviderContainer(
        overrides: [
          ...harness.overrides,
          githubSeenSetStoreProvider.overrideWithValue(_MemorySeenSetStore()),
          githubQueryClientProvider.overrideWithValue(() async => query),
          githubPollJitterProvider.overrideWithValue(() => 0.0),
        ],
      );
      addTearDown(container.dispose);
      final agenda = await container.read(agendaStateProvider.future);
      // The agenda refresh cycle triggers the poll; joining it here makes
      // the poll count assertion below deterministic.
      await container.read(githubPollerProvider).maybePoll();
      return [
        for (final occurrence in agenda.occurrences)
          '${occurrence.id}|${occurrence.title}',
      ];
    }

    final withEvents = _FakeQueryClient()
      ..events = [_event('review:555', GhEventKind.approval)];
    final withoutEvents = _FakeQueryClient();

    expect(await agendaIds(withEvents), await agendaIds(withoutEvents));
    expect(withEvents.pollCount, 1);
  });
}
