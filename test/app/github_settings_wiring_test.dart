/// Composition wiring for the GitHub settings section: the four extras
/// toggles derive [githubEnabledKindsProvider] (and gate delivery), and
/// saving a PAT through [SettingsRoute] stores it in the secret store and
/// resets the blocked poller so polling resumes with the new credential.
library;

import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/data/storage/settings_extras.dart';
import 'package:attention_copilot/data/storage/settings_store.dart';
import 'package:attention_copilot/github/github_auth.dart';
import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/query_model.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'test_fakes.dart';

GhEvent _event(String id, GhEventKind kind) => GhEvent(
      id: id,
      kind: kind,
      repo: 'owner/repo',
      number: 42,
      title: 'Add the thing',
      url: 'https://github.com/owner/repo/pull/42',
      triggeredAt: DateTime.utc(2026, 9, 18, 12),
    );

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

class _Harness {
  _Harness({required this.queryClient}) {
    container = ProviderContainer(
      overrides: [
        clockProvider.overrideWithValue(() => now),
        settingsStoreProvider.overrideWithValue(settingsStore),
        secretStoreProvider.overrideWithValue(secrets),
        notificationGatewayProvider.overrideWithValue(gateway),
        githubSeenSetStoreProvider.overrideWithValue(store),
        githubQueryClientProvider.overrideWithValue(() async => queryClient),
        githubPollJitterProvider.overrideWithValue(() => 0.0),
        heartbeatEnabledProvider.overrideWithValue(false),
        bootstrapperProvider.overrideWith(NoopBootstrapper.new),
      ],
    );
  }

  final _FakeQueryClient queryClient;
  final MemorySettingsStore settingsStore = MemorySettingsStore(
    AppSettings.defaults().copyWith(
      extras: const SettingsExtras(
        githubApprovalEnabled: true,
        githubFailedCheckEnabled: true,
        githubCommentEnabled: true,
        githubPostMergeFailureEnabled: true,
      ),
    ),
  );
  final SecretStore secrets = SecretStore(backend: MemorySecretBackend());
  final FakeNotificationGateway gateway = FakeNotificationGateway();
  final _MemorySeenSetStore store = _MemorySeenSetStore();

  DateTime now = DateTime.utc(2026, 9, 18, 12);

  late final ProviderContainer container;

  void dispose() => container.dispose();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('flipping a toggle in extras rebuilds githubEnabledKindsProvider and '
      'gates delivery', () async {
    final comment = _event('comment:9001', GhEventKind.comment);
    final approval = _event('review:555', GhEventKind.approval);
    final query = _FakeQueryClient()..events = [comment, approval];
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    await harness.container.read(settingsExtrasProvider.future);
    expect(
      harness.container.read(githubEnabledKindsProvider),
      GhEventKind.values.toSet(),
    );

    final current =
        await harness.container.read(settingsExtrasProvider.future);
    await harness.container
        .read(settingsExtrasProvider.notifier)
        .save(current.copyWith(githubCommentEnabled: false));

    expect(
      harness.container.read(githubEnabledKindsProvider),
      containsAll([
        GhEventKind.approval,
        GhEventKind.failedCheck,
        GhEventKind.postMergeFailure,
      ]),
    );
    expect(
      harness.container.read(githubEnabledKindsProvider),
      isNot(contains(GhEventKind.comment)),
    );

    final poller = harness.container.read(githubPollerProvider);
    await poller.maybePoll();

    expect(query.pollCount, 1);
    expect(harness.container.read(githubDeliveryRecorderProvider).deliveries,
        [approval]);
    expect(await harness.store.hasSeen(comment.id), isFalse);
    expect(await harness.store.hasSeen(approval.id), isTrue);
  });

  testWidgets('saving a new PAT stores it and resets the blocked poller',
      (tester) async {
    tester.view.physicalSize = const Size(900, 3400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final query = _FakeQueryClient()
      ..failure = const GithubQueryException(GithubAuthOutcome.rejected());
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    final poller = harness.container.read(githubPollerProvider);
    await poller.maybePoll();
    expect(query.pollCount, 1);
    // Blocked by the rejected token: even long after the cadence gate the
    // poller must not retry until reset.
    harness.now = harness.now.add(const Duration(hours: 1));
    await poller.maybePoll();
    expect(query.pollCount, 1);

    query.failure = null;
    query.events = [_event('review:555', GhEventKind.approval)];

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: harness.container,
        child: const MaterialApp(home: SettingsRoute()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
        find.byKey(const Key('settings.githubPatField')), 'ghp_new-token');
    await tester.tap(find.byKey(const Key('settings.githubPatSave')));
    await tester.pumpAndSettle();

    expect(await harness.secrets.readGithubPat(), 'ghp_new-token');
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('GitHub token saved.'), findsOneWidget);

    await poller.maybePoll();
    expect(query.pollCount, 2);
    expect(
      harness.container.read(githubDeliveryRecorderProvider).deliveries,
      hasLength(1),
    );
  });
}
