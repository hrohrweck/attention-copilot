/// Unit tests for the Android background GitHub poll: one run resolves auth,
/// polls once, ingests through the real instant channel + seen-set, and
/// posts each new enabled event exactly once. Rate-limit outcomes persist a
/// resume gate in the seen-set cursor so the next background run (a fresh
/// isolate in production) is a no-op until the instant passes; a missing or
/// rejected token exits quietly with no query call beyond the auth probe.
library;

import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/github/android_poller.dart';
import 'package:attention_copilot/github/github_auth.dart';
import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/query_model.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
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

/// Fake auth client: counts probes and returns a canned outcome. Extends the
/// real client so the background poll depends on the exact production type;
/// `ensureToken` is fully overridden (no HTTP, no secret store runs).
class _FakeAuthClient extends GithubAuthClient {
  _FakeAuthClient()
      : super(
          secretStore: SecretStore(backend: MemorySecretBackend()),
          client: http.Client(),
        );

  int probeCount = 0;
  GithubAuthOutcome outcome = const GithubAuthOutcome.ok(login: 'octocat');

  @override
  Future<GithubAuthOutcome> ensureToken() async {
    probeCount++;
    return outcome;
  }
}

/// Fake query client: counts polls, returns canned events or throws a canned
/// [GithubQueryException] (mirrors the wiring test's fake).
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

/// In-memory [SeenSetStore]: no file IO, deterministic (mirrors the wiring
/// test's store).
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

/// Mutable-clock harness: reassigning [now] advances the injected clock.
class _Harness {
  _Harness({required this.query}) {
    enabled = GhEventKind.values.toSet();
  }

  final _FakeQueryClient query;
  final _FakeAuthClient auth = _FakeAuthClient();
  final _MemorySeenSetStore store = _MemorySeenSetStore();
  final List<GhEvent> posted = [];

  DateTime now = DateTime.utc(2026, 9, 18, 12);
  Set<GhEventKind> enabled = {};
  int factoryCount = 0;

  Future<void> run() => runGithubBackgroundPoll(
        auth: auth,
        makeQueryClient: () async {
          factoryCount++;
          return query;
        },
        store: store,
        enabledKinds: enabled,
        poster: (event) async => posted.add(event),
        clock: () => now,
      );
}

void main() {
  test('one run ingests new events and posts each exactly once; a replayed '
      'run posts nothing', () async {
    final harness = _Harness(
      query: _FakeQueryClient()
        ..events = [
          _event('review:555', GhEventKind.approval),
          _event('comment:9001', GhEventKind.comment),
        ],
    );

    await harness.run();
    expect(harness.auth.probeCount, 1);
    expect(harness.query.pollCount, 1);
    expect(harness.posted.map((e) => e.id), ['review:555', 'comment:9001']);

    harness.now = harness.now.add(githubBackgroundFrequency);
    await harness.run();
    expect(harness.query.pollCount, 2);
    expect(harness.posted, hasLength(2));
  });

  test('toggle filtering: a disabled kind is neither posted nor marked seen',
      () async {
    final comment = _event('comment:9001', GhEventKind.comment);
    final approval = _event('review:555', GhEventKind.approval);
    final harness = _Harness(
      query: _FakeQueryClient()..events = [comment, approval],
    )..enabled = {GhEventKind.approval};

    await harness.run();

    expect(harness.posted, [approval]);
    expect(await harness.store.hasSeen(comment.id), isFalse);
    expect(await harness.store.hasSeen(approval.id), isTrue);
  });

  test('rate-limit poll outcome persists resumeAt; the next run is a no-op '
      'until the instant passes', () async {
    final harness = _Harness(query: _FakeQueryClient());
    final resumeAt = harness.now.add(const Duration(minutes: 10));
    harness.query.failure = GithubQueryException(
      GithubAuthOutcome.rateLimited(
        retryDelay: const Duration(minutes: 10),
        resumeAt: resumeAt,
      ),
    );

    await harness.run();
    expect(harness.query.pollCount, 1);
    expect(harness.posted, isEmpty);

    // Before resumeAt the next background run must not even probe auth.
    harness.now = harness.now.add(const Duration(minutes: 5));
    await harness.run();
    expect(harness.auth.probeCount, 1);
    expect(harness.query.pollCount, 1);

    // At resumeAt polling resumes and the new event is posted.
    harness.now = resumeAt;
    harness.query.failure = null;
    harness.query.events = [_event('review:555', GhEventKind.approval)];
    await harness.run();
    expect(harness.query.pollCount, 2);
    expect(harness.posted.map((e) => e.id), ['review:555']);
  });

  test('rate-limit auth outcome never builds a query client and gates the '
      'next run', () async {
    final harness = _Harness(query: _FakeQueryClient());
    harness.auth.outcome = GithubAuthOutcome.rateLimited(
      retryDelay: const Duration(minutes: 10),
      resumeAt: harness.now.add(const Duration(minutes: 10)),
    );

    await harness.run();
    expect(harness.factoryCount, 0);
    expect(harness.query.pollCount, 0);

    await harness.run();
    expect(harness.auth.probeCount, 1);
    expect(harness.query.pollCount, 0);
  });

  test('missing token exits quietly: auth probe only, zero query calls',
      () async {
    final harness = _Harness(
      query: _FakeQueryClient()
        ..events = [_event('review:555', GhEventKind.approval)],
    );
    harness.auth.outcome = const GithubAuthOutcome.missingToken();

    await harness.run();

    expect(harness.auth.probeCount, 1);
    expect(harness.factoryCount, 0);
    expect(harness.query.pollCount, 0);
    expect(harness.posted, isEmpty);
  });

  test('rejected token exits quietly: auth probe only, zero query calls',
      () async {
    final harness = _Harness(
      query: _FakeQueryClient()
        ..events = [_event('review:555', GhEventKind.approval)],
    );
    harness.auth.outcome = const GithubAuthOutcome.rejected();

    await harness.run();

    expect(harness.auth.probeCount, 1);
    expect(harness.factoryCount, 0);
    expect(harness.query.pollCount, 0);
    expect(harness.posted, isEmpty);
  });
}
