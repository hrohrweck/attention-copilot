/// Failure-visibility tests (Task 8): every poller/auth state maps to an
/// exact, persistent Settings status line, blocked states never hot-retry,
/// new failures surface exactly one root SnackBar per transition (repeats
/// and `ok` stay silent), and the Settings Preview button runs one live
/// poll plus one synthetic event through the sink WITHOUT marking the
/// synthetic event seen.
library;

import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/data/storage/settings_store.dart';
import 'package:attention_copilot/github/github_auth.dart';
import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/poller.dart';
import 'package:attention_copilot/github/query_model.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:attention_copilot/ui/settings_screen.dart';
import 'package:flutter/material.dart';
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
  _Harness({required this.queryClient, this.approvalEnabled = true}) {
    container = ProviderContainer(
      overrides: [
        clockProvider.overrideWithValue(() => now),
        settingsStoreProvider.overrideWithValue(
          MemorySettingsStore(
            AppSettings.defaults().copyWith(
              extras: SettingsExtras(githubApprovalEnabled: approvalEnabled),
            ),
          ),
        ),
        secretStoreProvider.overrideWithValue(
          SecretStore(backend: MemorySecretBackend()),
        ),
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
  final bool approvalEnabled;
  final FakeNotificationGateway gateway = FakeNotificationGateway();
  final _MemorySeenSetStore store = _MemorySeenSetStore();

  DateTime now = DateTime.utc(2026, 9, 18, 12);

  late final ProviderContainer container;

  void record(GithubPollState state) =>
      container.read(githubPollStateProvider.notifier).record(state);

  void dispose() => container.dispose();
}

void _useTallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 3400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpSettingsRoute(WidgetTester tester, _Harness harness) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: harness.container,
      child: MaterialApp(
        // The real app attaches the root messenger key (main.dart); the
        // preview handler reports through it without a BuildContext.
        scaffoldMessengerKey:
            harness.container.read(scaffoldMessengerKeyProvider),
        home: const SettingsRoute(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('status copy mapping', () {
    test('idle, ok and failed states map to their exact lines', () {
      expect(
        SettingsScreen.githubStatusText(const GithubPollState.idle()),
        'GitHub: not checked yet',
      );
      expect(
        SettingsScreen.githubStatusText(
          GithubPollState(status: GithubPollStatus.ok),
        ),
        'Connected to GitHub',
      );
      expect(
        SettingsScreen.githubStatusText(
          const GithubPollState(
            status: GithubPollStatus.failed,
            outcome: GithubAuthOutcome.failed(),
          ),
        ),
        'GitHub could not be reached - try again later',
      );
    });

    test('rejected, missing-token and scope states name the fix', () {
      expect(
        SettingsScreen.githubStatusText(
          const GithubPollState(
            status: GithubPollStatus.rejected,
            outcome: GithubAuthOutcome.rejected(),
          ),
        ),
        'Token rejected - enter a new token',
      );
      expect(
        SettingsScreen.githubStatusText(
          const GithubPollState(
            status: GithubPollStatus.missingToken,
            outcome: GithubAuthOutcome.missingToken(),
          ),
        ),
        'No token saved - enter a token',
      );
      expect(
        SettingsScreen.githubStatusText(
          GithubPollState(
            status: GithubPollStatus.scopeInsufficient,
            outcome: GithubAuthOutcome.scopeInsufficient(['contents:read']),
          ),
        ),
        'Missing scope contents:read - grant that access on a new token',
      );
      expect(
        SettingsScreen.githubStatusText(
          GithubPollState(
            status: GithubPollStatus.scopeInsufficient,
            outcome: GithubAuthOutcome.scopeInsufficient(const []),
          ),
        ),
        'Missing scope - create a token with read access',
      );
    });

    test('rate-limited state shows the resume time as HH:MM', () {
      final resumeAt = DateTime.utc(2026, 9, 18, 12, 10);
      expect(
        SettingsScreen.githubStatusText(
          GithubPollState(
            status: GithubPollStatus.rateLimited,
            outcome: GithubAuthOutcome.rateLimited(
              retryDelay: const Duration(minutes: 10),
              resumeAt: resumeAt,
            ),
            resumeAt: resumeAt,
          ),
        ),
        'Rate limited until 12:10',
      );
    });
  });

  group('poller-driven visibility', () {
    test('rejected outcome is recorded, shown, and never hot-retried',
        () async {
      final query = _FakeQueryClient()
        ..failure =
            const GithubQueryException(GithubAuthOutcome.rejected());
      final harness = _Harness(queryClient: query);
      addTearDown(harness.dispose);

      final poller = harness.container.read(githubPollerProvider);
      await poller.maybePoll();

      final state = harness.container.read(githubPollStateProvider);
      expect(state.status, GithubPollStatus.rejected);
      expect(
        SettingsScreen.githubStatusText(state),
        'Token rejected - enter a new token',
      );

      harness.now = harness.now.add(const Duration(hours: 1));
      await poller.maybePoll();
      expect(query.pollCount, 1);
    });

    test('scope outcome is recorded, shown, and blocks polling', () async {
      final query = _FakeQueryClient()
        ..failure = GithubQueryException(
          GithubAuthOutcome.scopeInsufficient(['contents:read']),
        );
      final harness = _Harness(queryClient: query);
      addTearDown(harness.dispose);

      final poller = harness.container.read(githubPollerProvider);
      await poller.maybePoll();

      final state = harness.container.read(githubPollStateProvider);
      expect(state.status, GithubPollStatus.scopeInsufficient);
      expect(
        SettingsScreen.githubStatusText(state),
        'Missing scope contents:read - grant that access on a new token',
      );

      harness.now = harness.now.add(const Duration(hours: 1));
      await poller.maybePoll();
      expect(query.pollCount, 1);
    });

    test('failed outcome is shown and retries only after the cadence gate',
        () async {
      final query = _FakeQueryClient()
        ..failure =
            const GithubQueryException(GithubAuthOutcome.failed());
      final harness = _Harness(queryClient: query);
      addTearDown(harness.dispose);

      final poller = harness.container.read(githubPollerProvider);
      await poller.maybePoll();

      final state = harness.container.read(githubPollStateProvider);
      expect(state.status, GithubPollStatus.failed);
      expect(
        SettingsScreen.githubStatusText(state),
        'GitHub could not be reached - try again later',
      );

      // Inside the 5-minute gate: no hot retry.
      await poller.maybePoll();
      expect(query.pollCount, 1);

      // Past the gate: a failed (not blocked) poll may retry.
      harness.now = harness.now.add(const Duration(minutes: 5));
      await poller.maybePoll();
      expect(query.pollCount, 2);
    });
  });

  testWidgets('Settings GitHub status updates when the provider changes',
      (tester) async {
    _useTallViewport(tester);
    final harness = _Harness(queryClient: _FakeQueryClient());
    addTearDown(harness.dispose);

    await _pumpSettingsRoute(tester, harness);

    expect(find.byKey(const Key('settings.githubStatus')), findsOneWidget);
    expect(find.text('GitHub: not checked yet'), findsOneWidget);

    harness.record(const GithubPollState(
      status: GithubPollStatus.rejected,
      outcome: GithubAuthOutcome.rejected(),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Token rejected - enter a new token'), findsOneWidget);
    expect(find.text('GitHub: not checked yet'), findsNothing);

    harness.record(const GithubPollState(status: GithubPollStatus.ok));
    await tester.pumpAndSettle();
    expect(find.text('Connected to GitHub'), findsOneWidget);
  });

  testWidgets('Preview runs one live poll, sends one synthetic event '
      'without marking it seen, and confirms with a SnackBar',
      (tester) async {
    _useTallViewport(tester);
    final live = _event('review:555', GhEventKind.approval);
    final query = _FakeQueryClient()..events = [live];
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    await _pumpSettingsRoute(tester, harness);
    expect(query.pollCount, 0);

    await tester.tap(find.byKey(const Key('settings.githubPreview')));
    await tester.pumpAndSettle();

    expect(query.pollCount, 1);
    final deliveries =
        harness.container.read(githubDeliveryRecorderProvider).deliveries;
    expect(deliveries, hasLength(2));
    expect(deliveries.first.id, live.id);

    final synthetic = deliveries.last;
    expect(synthetic.kind, GhEventKind.approval);
    expect(synthetic.id, startsWith('preview:'));
    expect(synthetic.title, contains('Preview'));
    expect(await harness.store.hasSeen(synthetic.id), isFalse);
    expect(await harness.store.hasSeen(live.id), isTrue);

    expect(find.text('Preview sent'), findsOneWidget);
  });

  testWidgets('Preview with the approval toggle off reports that instead '
      'of sending', (tester) async {
    _useTallViewport(tester);
    final query = _FakeQueryClient();
    final harness =
        _Harness(queryClient: query, approvalEnabled: false);
    addTearDown(harness.dispose);

    await _pumpSettingsRoute(tester, harness);
    await tester.tap(find.byKey(const Key('settings.githubPreview')));
    await tester.pumpAndSettle();

    expect(query.pollCount, 1);
    expect(
      harness.container.read(githubDeliveryRecorderProvider).deliveries,
      isEmpty,
    );
    expect(
      find.text('Enable the Approval alerts toggle first'),
      findsOneWidget,
    );
    expect(find.text('Preview sent'), findsNothing);
  });

  testWidgets('Preview without a token asks the user to save one first',
      (tester) async {
    _useTallViewport(tester);
    final query = _FakeQueryClient()
      ..failure =
          const GithubQueryException(GithubAuthOutcome.missingToken());
    final harness = _Harness(queryClient: query);
    addTearDown(harness.dispose);

    await _pumpSettingsRoute(tester, harness);
    await tester.tap(find.byKey(const Key('settings.githubPreview')));
    await tester.pumpAndSettle();

    expect(
      harness.container.read(githubDeliveryRecorderProvider).deliveries,
      isEmpty,
    );
    expect(find.text('Save a token first'), findsOneWidget);
  });

  group('failure SnackBars', () {
    Future<_Harness> pumpListener(WidgetTester tester) async {
      final harness = _Harness(queryClient: _FakeQueryClient());
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: harness.container,
          child: MaterialApp(
            scaffoldMessengerKey:
                harness.container.read(scaffoldMessengerKeyProvider),
            navigatorKey: harness.container.read(navigatorKeyProvider),
            builder: (_, child) =>
                GithubFailureSnackBarListener(child: child!),
            routes: {
              SettingsRoute.path: (_) =>
                  const Scaffold(body: Text('settings-opened')),
            },
            home: const Scaffold(body: Text('home')),
          ),
        ),
      );
      await tester.pump();
      return harness;
    }

    testWidgets('rejected shows the outcome message once per transition '
        'with an Open Settings action; repeats and ok stay silent',
        (tester) async {
      final harness = await pumpListener(tester);

      harness.record(const GithubPollState(status: GithubPollStatus.ok));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);

      harness.record(const GithubPollState(
        status: GithubPollStatus.rejected,
        outcome: GithubAuthOutcome.rejected(),
      ));
      await tester.pumpAndSettle();
      expect(
        find.text(
            'GitHub rejected this token. Enter a new token and try again.'),
        findsOneWidget,
      );
      expect(find.text('Open Settings'), findsOneWidget);

      // Same status again: no second SnackBar is queued behind the first.
      harness.container
          .read(scaffoldMessengerKeyProvider)
          .currentState!
          .hideCurrentSnackBar();
      await tester.pumpAndSettle();
      harness.record(const GithubPollState(
        status: GithubPollStatus.rejected,
        outcome: GithubAuthOutcome.rejected(),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);

      // A new failure state is a new transition: shown, with the action.
      harness.record(GithubPollState(
        status: GithubPollStatus.scopeInsufficient,
        outcome: GithubAuthOutcome.scopeInsufficient(['contents:read']),
      ));
      await tester.pumpAndSettle();
      expect(
        find.text('This token is missing required permission(s): '
            'contents:read. Create a token with that access and try again.'),
        findsOneWidget,
      );

      await tester.tap(find.text('Open Settings'));
      await tester.pumpAndSettle();
      expect(find.text('settings-opened'), findsOneWidget);
    });

    testWidgets('failed shows its message without an action, and '
        'rate-limited stays silent at the root', (tester) async {
      final harness = await pumpListener(tester);
      final resumeAt = DateTime.utc(2026, 9, 18, 12, 10);

      harness.record(GithubPollState(
        status: GithubPollStatus.rateLimited,
        outcome: GithubAuthOutcome.rateLimited(
          retryDelay: const Duration(minutes: 10),
          resumeAt: resumeAt,
        ),
        resumeAt: resumeAt,
      ));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);

      harness.record(const GithubPollState(
        status: GithubPollStatus.failed,
        outcome: GithubAuthOutcome.failed(),
      ));
      await tester.pumpAndSettle();
      expect(
        find.text('GitHub could not be reached. Try again later.'),
        findsOneWidget,
      );
      expect(find.text('Open Settings'), findsNothing);
    });
  });
}
