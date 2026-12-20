/// The application composition root: the riverpod provider graph that wires
/// storage, calendar sources, the alert engine, presence, the tray/autostart
/// integrations and the UI routes into one bootable app.
///
/// Design rules:
///   * every plugin and IO call sits behind a provider so widget tests boot
///     the app with fakes and never touch `window_manager`, `tray_manager`,
///     `audioplayers`, `flutter_local_notifications` or a native channel;
///   * the wall clock is read in exactly one place — [clockProvider] — and
///     everything else is handed `now` or a clock function;
///   * platform variants are gated by [defaultTargetPlatform] through the
///     [appIsAndroid]/[appIsDesktop] helpers, so a test host (or a web
///     build) falls back to the neutral wiring instead of crashing.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:window_manager/window_manager.dart';

import '../alert/alert_operation_report.dart';
import '../alert/alert_platform_driver.dart';
import '../alert/alert_surface.dart';
import '../alert/android_alert_scheduler.dart';
import '../alert/android_resilience.dart';
import '../alert/deferral_coordinator.dart';
import '../data/sources/calendar_contract_source.dart';
import '../data/sources/eventkit_source.dart';
import '../data/sources/google_calendar_source.dart';
import '../data/sources/ics_source.dart';
import '../data/sources/refresh_orchestrator.dart';
import '../data/sources/registry.dart';
import '../data/sources/source.dart';
import '../data/storage/agenda_cache.dart';
import '../data/storage/secret_store.dart';
import '../data/storage/settings_store.dart';
import '../diagnostics/diagnostics_view.dart' as diagnostics;
import '../domain/alert_engine.dart';
import '../domain/alert_policy.dart';
import '../domain/models/event_occurrence.dart';
import '../github/github_auth.dart';
import '../github/github_event.dart';
import '../github/instant_channel.dart';
import '../github/poller.dart';
import '../github/query_model.dart';
import '../github/seen_set_store.dart';
import '../presence/presence_factory.dart';
import '../presence/presence_service.dart';
import '../presence/presence_state.dart';
import '../ui/agenda_screen.dart';
import '../ui/onboarding_wizard.dart';
import '../ui/ringing_alert_view.dart';
import '../ui/settings_screen.dart';
import 'audio_preview.dart';
import 'autostart_controller.dart';
import 'notifications/notification_gateway.dart';
import 'tray_controller.dart';
import 'tray_platform.dart';

// ---------------------------------------------------------------------------
// Platform gates
// ---------------------------------------------------------------------------

/// Whether the app targets Android (the `defaultTargetPlatform` value the
/// composition root uses for all platform branching).
bool get appIsAndroid => defaultTargetPlatform == TargetPlatform.android;

/// Whether the app targets macOS.
bool get appIsMacOS => defaultTargetPlatform == TargetPlatform.macOS;

/// Whether the app targets a desktop OS (macOS, Windows or Linux).
bool get appIsDesktop =>
    appIsMacOS ||
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux;

// ---------------------------------------------------------------------------
// Time
// ---------------------------------------------------------------------------

/// The injected wall clock. The ONLY place `DateTime.now` is read in the
/// application layer; every consumer reads "now" through this provider.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Resolves the device's IANA timezone. Also initialises the bundled tzdata
/// database, so this is safe to call before any `tz.getLocation` use.
Future<tz.Location> resolveLocalTimezone() async {
  tzdata.initializeTimeZones();
  final info = await FlutterTimezone.getLocalTimezone();
  return tz.getLocation(info.identifier);
}

/// The user's IANA timezone. `main()` overrides this with the zone it
/// resolved during bootstrap; tests override it with a fixed zone.
final localTimezoneProvider =
    FutureProvider<tz.Location>((ref) => resolveLocalTimezone());

// ---------------------------------------------------------------------------
// Storage seams
// ---------------------------------------------------------------------------

/// Persisted application settings (`shared_preferences`).
final settingsStoreProvider =
    Provider<SettingsStore>((ref) => SettingsStore());

/// Secret material (OAuth tokens, ICS bearer URL) over the platform
/// keychain.
final secretStoreProvider = Provider<SecretStore>((ref) => SecretStore());

/// The incremental-sync cursor cache in the application-support directory.
final agendaCacheProvider = Provider<AgendaCache>((ref) => AgendaCache());

// ---------------------------------------------------------------------------
// Settings state
// ---------------------------------------------------------------------------

/// The live [AppSettings] document, loaded from [settingsStoreProvider] and
/// saved back through [SettingsNotifier.save].
final settingsProvider =
    AsyncNotifierProvider<SettingsNotifier, AppSettings>(SettingsNotifier.new);

/// Loads and persists [AppSettings].
class SettingsNotifier extends AsyncNotifier<AppSettings> {
  @override
  Future<AppSettings> build() async {
    final store = ref.watch(settingsStoreProvider);
    final result = await store.load();
    return result.settings;
  }

  /// Persists [next] and publishes it to the UI. Extras have their own write
  /// path below, so an ordinary settings save always keeps the latest extras.
  Future<void> save(AppSettings next) async {
    final current = state.requireValue;
    final persisted = next.copyWith(extras: current.extras);
    await ref.read(settingsStoreProvider).save(persisted);
    state = AsyncData(persisted);
  }

  /// Persists extras through the same document and write path as settings.
  /// The ICS URL is excluded here as well as in [SettingsExtras.toJson], so a
  /// secret never enters either the settings state or plaintext storage.
  Future<void> saveExtras(SettingsExtras extras) async {
    final current = state.requireValue;
    final next = current.copyWith(extras: extras.copyWith(icsUrl: null));
    await ref.read(settingsStoreProvider).save(next);
    state = AsyncData(next);
  }
}

/// The persisted presentation-layer settings ([SettingsExtras]).
final settingsExtrasProvider =
    AsyncNotifierProvider<SettingsExtrasNotifier, SettingsExtras>(
        SettingsExtrasNotifier.new);

/// Loads [SettingsExtras] from the settings document and writes every change
/// back through [SettingsNotifier]. Callers can await [save] when they need
/// the durable value, while the UI still publishes the new state immediately.
class SettingsExtrasNotifier extends AsyncNotifier<SettingsExtras> {
  @override
  Future<SettingsExtras> build() async {
    final settings = await ref.read(settingsProvider.future);
    final icsUrl = await ref.read(secretStoreProvider).readIcsBearerUrl();
    return settings.extras.copyWith(icsUrl: icsUrl);
  }

  /// Publishes [next] immediately, then completes once it is persisted.
  Future<void> save(SettingsExtras next) async {
    state = AsyncData(next);
    await ref.read(settingsProvider.notifier).saveExtras(next);
  }
}

/// Stable registry id of the macOS EventKit source.
const String eventKitSourceId = 'eventkit';

/// The last native EventKit permission posture, or `null` when access is
/// granted, the native status is unknown, or EventKit is absent. Reading this
/// provider probes authorization passively; it never displays a prompt.
final eventKitPermissionPostureProvider =
    FutureProvider<SourcePermissionPosture?>((ref) async {
  final registry = await ref.watch(registryProvider.future);
  final source = registry.lookup(eventKitSourceId);
  if (source is! EventKitSource) {
    return null;
  }
  await source.checkAuthorization();
  return source.permissionPosture;
});

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

/// The macOS notification seam (deferred permission, immediate banners, the
/// System Settings opener). Null off macOS; tests override it with a fake so
/// no plugin or native channel is ever touched.
final notificationGatewayProvider = Provider<NotificationGateway?>(
  (ref) => appIsMacOS ? MacOSNotificationGateway() : null,
);

/// The live notification permission posture. Reading this provider probes
/// passively; it never shows the OS prompt. Re-probed on resume through
/// [OnboardingController.refreshNotificationPermission].
final notificationPermissionProvider =
    FutureProvider<NotificationPermission>((ref) async {
  final gateway = ref.watch(notificationGatewayProvider);
  if (gateway == null) {
    return NotificationPermission.unknown;
  }
  return gateway.checkPermission();
});

// ---------------------------------------------------------------------------
// GitHub instant events
// ---------------------------------------------------------------------------

/// Shared HTTP client for the GitHub auth probe and the query client.
final githubHttpClientProvider =
    Provider<http.Client>((ref) => http.Client());

/// GitHub identity/token client over the secret store and the shared HTTP
/// client. Its `ensureToken` cache makes repeat probes free while the
/// outcome stands.
final githubAuthClientProvider = Provider<GithubAuthClient>((ref) =>
    GithubAuthClient(
      secretStore: ref.watch(secretStoreProvider),
      client: ref.watch(githubHttpClientProvider),
      clock: ref.watch(clockProvider),
    ));

/// Builds a [GithubQueryClient] for one poll: resolves the token and the
/// login through [GithubAuthClient] first, because the query client's token
/// provider and login are immutable constructor values. A factory (rather
/// than a singleton client) is therefore the honest provider shape; tests
/// override it with a fake client.
final githubQueryClientProvider =
    Provider<Future<GithubQueryClient> Function()>((ref) {
  final auth = ref.watch(githubAuthClientProvider);
  final secrets = ref.watch(secretStoreProvider);
  final client = ref.watch(githubHttpClientProvider);
  final clock = ref.watch(clockProvider);
  return () async {
    final outcome = await auth.ensureToken();
    final token = await secrets.readGithubPat() ?? '';
    final login = outcome.login ?? auth.login ?? '';
    return GithubQueryClient(
      client: client,
      tokenProvider: () => token,
      login: login,
      clock: clock,
    );
  };
});

/// Persisted seen-set of delivered GitHub event IDs (file-backed impl).
final githubSeenSetStoreProvider =
    Provider<SeenSetStore>((ref) => FileSeenSetStore());

/// Every GitHub event the instant channel has emitted, in order. Backs the
/// stub sink on non-macOS platforms and the diagnostics seam everywhere.
final githubDeliveryRecorderProvider =
    Provider<GithubDeliveryRecorder>((ref) => GithubDeliveryRecorder());

/// The sink the instant channel emits to. It must never throw: the channel
/// marks an event seen before calling it, so a throwing sink would lose that
/// event permanently.
///
///  * macOS: posts one immediate banner per event through
///    [notificationGatewayProvider] (title = event title, body = repo, PR
///    number and event-class label), fire-and-forget with errors logged;
///  * elsewhere: the stub sink records deliveries into
///    [githubDeliveryRecorderProvider] for diagnostics, until Task 10's
///    Android poster (and later desktop posters) replace it.
final githubEventSinkProvider = Provider<void Function(GhEvent)>((ref) {
  final recorder = ref.watch(githubDeliveryRecorderProvider);
  return (event) {
    recorder.call(event);
    if (!appIsMacOS) {
      return;
    }
    final gateway = ref.read(notificationGatewayProvider);
    if (gateway == null) {
      return;
    }
    try {
      unawaited(
        gateway
            .showTestNotification(
              title: event.title.isEmpty
                  ? '${event.repo} #${event.number}'
                  : event.title,
              body: '${event.repo} #${event.number} - '
                  '${githubEventKindLabel(event.kind)}',
            )
            .then((_) {}, onError: (Object error) {
          debugPrint('github notification failed: $error');
        }),
      );
    } catch (error) {
      debugPrint('github notification failed: $error');
    }
  };
});

/// The enabled GitHub event kinds for the instant channel, derived from the
/// four per-kind toggles on [SettingsExtras]. Watches
/// [settingsExtrasProvider], so flipping a toggle rebuilds this set (and the
/// channel below) immediately; while extras are still loading the defaults
/// (all kinds off) apply.
final githubEnabledKindsProvider = Provider<Set<GhEventKind>>((ref) {
  final extras =
      ref.watch(settingsExtrasProvider).value ?? SettingsExtras.defaults;
  return {
    if (extras.githubApprovalEnabled) GhEventKind.approval,
    if (extras.githubFailedCheckEnabled) GhEventKind.failedCheck,
    if (extras.githubCommentEnabled) GhEventKind.comment,
    if (extras.githubPostMergeFailureEnabled) GhEventKind.postMergeFailure,
  };
});

/// The instant channel, rebuilt whenever the settings extras change (which
/// is what a GitHub toggle change does): enabled kinds are snapshotted at
/// construction. The seen-set store is shared across rebuilds, so a rebuilt
/// channel never re-delivers an already-seen event.
final githubInstantChannelProvider = Provider<GhInstantChannel>((ref) {
  ref.watch(settingsExtrasProvider);
  return GhInstantChannel(
    store: ref.watch(githubSeenSetStoreProvider),
    enabledKinds: ref.watch(githubEnabledKindsProvider),
    onEvent: ref.watch(githubEventSinkProvider),
  );
});

/// Jitter source for the GitHub poll gate, returning a value in [0, 1].
/// Tests override it for exact 5-minute gates.
final githubPollJitterProvider = Provider<double Function()>((ref) {
  final random = math.Random();
  return random.nextDouble;
});

/// The last GitHub poll outcome, recorded by the poller. Task 8 surfaces
/// this in the UI; until then it is the diagnostics seam for poll failures.
final githubPollStateProvider =
    NotifierProvider<GithubPollStateNotifier, GithubPollState>(
        GithubPollStateNotifier.new);

/// Holds the latest [GithubPollState].
class GithubPollStateNotifier extends Notifier<GithubPollState> {
  @override
  GithubPollState build() => const GithubPollState.idle();

  /// Publishes a freshly recorded poll state.
  void record(GithubPollState state) => this.state = state;
}

/// The GitHub poller. It depends only on stable seams (query factory, clock,
/// jitter) plus per-cycle callbacks, so toggle-driven channel rebuilds do not
/// reset its cadence gate or failure state: each cycle re-reads the current
/// channel through [githubInstantChannelProvider].
final githubPollerProvider = Provider<GithubPoller>((ref) {
  final makeQueryClient = ref.watch(githubQueryClientProvider);
  return GithubPoller(
    fetchEvents: () async => (await makeQueryClient()).pollOnce(),
    ingestEvents: (events) async {
      await ref.read(githubInstantChannelProvider).ingest(events);
    },
    clock: ref.watch(clockProvider),
    jitter: ref.watch(githubPollJitterProvider),
    onState: (state) =>
        ref.read(githubPollStateProvider.notifier).record(state),
  );
});

// ---------------------------------------------------------------------------
// Calendar sources
// ---------------------------------------------------------------------------

/// A monotonically increasing revision bumped whenever a connect /
/// disconnect / permission action changes the source set, forcing
/// [registryProvider] (and the wizard statuses) to rebuild.
final registryRevisionProvider =
    NotifierProvider<RegistryRevisionNotifier, int>(RegistryRevisionNotifier.new);

/// The source-set revision counter.
class RegistryRevisionNotifier extends Notifier<int> {
  @override
  int build() => 0;

  /// Invalidates every provider derived from the registry.
  void bump() => state = state + 1;
}

/// The calendar source registry for this platform, rebuilt whenever the
/// settings, the extras or the revision change:
///
///  * EventKit on macOS, enabled by the "macOS calendar integration" toggle;
///  * CalendarContract on Android, enabled by the "device calendars" toggle;
///  * Google Calendar everywhere but Android (Google blocks loopback OAuth
///    there; CalendarContract covers device+Google calendars), registered
///    once a client id exists and enabled only once credentials exist;
///  * ICS everywhere, enabled once a feed URL is configured.
final registryProvider = FutureProvider<CalendarSourceRegistry>((ref) async {
  ref.watch(registryRevisionProvider);
  final settings = await ref.watch(settingsProvider.future);
  final extras = await ref.watch(settingsExtrasProvider.future);
  final secrets = ref.watch(secretStoreProvider);
  final clock = ref.watch(clockProvider);

  final registry = CalendarSourceRegistry();

  if (appIsMacOS) {
    registry.register(
      EventKitSource(),
      enabled: extras.macCalendarsEnabled,
    );
  }
  if (appIsAndroid) {
    registry.register(
      CalendarContractSource(clock: clock),
      enabled: settings.deviceCalendarsEnabled,
    );
  }
  final clientId = settings.googleClientId;
  if (clientId != null && !appIsAndroid) {
    final source = GoogleCalendarSource(
      clientId: clientId,
      calendarId: 'primary',
      secretStore: secrets,
      clock: clock,
    );
    // Registered but only enabled once credentials actually exist: a
    // configured-but-unauthenticated Google source drives the connect flow
    // instead of producing failing fetches.
    registry.register(source, enabled: await secrets.readAccessToken() != null);
  }
  final icsUrl = await secrets.readIcsBearerUrl();
  if (icsUrl != null && icsUrl.isNotEmpty) {
    registry.register(
      IcsSource(url: icsUrl, secretStore: secrets, clock: clock),
      enabled: true,
    );
  }
  return registry;
});

/// The refresh orchestrator over the live registry, seeded with the
/// incremental cursors from the agenda cache so a restart continues where
/// the last fetch stopped.
final refreshOrchestratorProvider =
    FutureProvider<RefreshOrchestrator>((ref) async {
  final registry = await ref.watch(registryProvider.future);
  final cache = ref.watch(agendaCacheProvider);
  final clock = ref.watch(clockProvider);

  final cached = await cache.load();
  final initialCursors = <String, SourceCursor>{};
  for (final entry in cached.data.cursors.entries) {
    final cursor = entry.value;
    if (entry.key.startsWith('ics:')) {
      // ICS persists only the HTTP validators; the content hash is rebuilt
      // in memory on the next fetch.
      initialCursors[entry.key] =
          SourceCursor(IcsSourceCursor.fromAgendaCursor(cursor));
    } else if (cursor.syncToken != null) {
      // Google: the sync token IS the cursor payload.
      initialCursors[entry.key] = SourceCursor(cursor.syncToken);
    }
  }

  return RefreshOrchestrator(
    registry: registry,
    clock: clock,
    initialCursors: initialCursors,
  );
});

// ---------------------------------------------------------------------------
// Agenda state
// ---------------------------------------------------------------------------

/// The agenda the UI renders: the orchestrator's last-known-good occurrences
/// plus the per-source statuses and the last refresh instant.
class AgendaViewState {
  const AgendaViewState({
    required this.occurrences,
    required this.statuses,
    required this.lastRefreshedAt,
  });

  final List<EventOccurrence> occurrences;
  final Map<String, SourceStatus> statuses;
  final DateTime? lastRefreshedAt;
}

/// The live agenda. Building it runs the initial refresh; [AgendaNotifier.refreshNow]
/// is the manual / pull-to-refresh path. After every refresh the cursors are
/// persisted to the agenda cache and the alert engine is re-planned.
final agendaStateProvider =
    AsyncNotifierProvider<AgendaNotifier, AgendaViewState>(AgendaNotifier.new);

/// Owns the refresh lifecycle and the engine re-plan.
class AgendaNotifier extends AsyncNotifier<AgendaViewState> {
  @override
  Future<AgendaViewState> build() async {
    final orchestrator = await ref.watch(refreshOrchestratorProvider.future);
    final result = await orchestrator.refresh(force: true);
    await _afterRefresh(orchestrator, result);
    return _view(result);
  }

  /// Runs a forced refresh and publishes the result. Returns when the fetch,
  /// the cursor persistence and the engine re-plan have all finished.
  Future<void> refreshNow() async {
    final orchestrator = await ref.read(refreshOrchestratorProvider.future);
    final result = await orchestrator.refresh(force: true);
    await _afterRefresh(orchestrator, result);
    state = AsyncData(_view(result));
  }

  Future<void> _afterRefresh(
    RefreshOrchestrator orchestrator,
    RefreshResult result,
  ) async {
    await _persistCursors(orchestrator, result);
    await _planEngine(result.occurrences);
    // The GitHub poll rides this refresh cycle (and the heartbeat tick
    // below); the poller's own 5-minute gate keeps it to one poll per
    // cycle, and it never throws into the agenda path.
    try {
      unawaited(ref.read(githubPollerProvider).maybePoll());
    } catch (error) {
      debugPrint('github poll trigger failed: $error');
    }
  }

  Future<void> _persistCursors(
    RefreshOrchestrator orchestrator,
    RefreshResult result,
  ) async {
    final cursors = <String, AgendaSourceCursor>{};
    for (final entry in orchestrator.cursors.entries) {
      switch (entry.value.value) {
        case final IcsSourceCursor ics:
          cursors[entry.key] = ics.toAgendaCursor();
        case final String syncToken:
          cursors[entry.key] = AgendaSourceCursor(syncToken: syncToken);
        case null:
          break;
        default:
          // An unrecognised cursor payload is never persisted: writing it
          // could corrupt a future load.
          break;
      }
    }
    await ref.read(agendaCacheProvider).save(AgendaCacheData(
      schemaVersion: AgendaCacheData.currentSchemaVersion,
      fetchedAt: result.startedAt?.toUtc(),
      cursors: cursors,
    ));
  }

  Future<void> _planEngine(List<EventOccurrence> occurrences) async {
    final engine = await ref.read(alertEngineProvider.future);
    final policy = ref.read(alertPolicyProvider);
    final now = ref.read(clockProvider)();
    engine.plan(
      [for (final occurrence in occurrences) _AlertOccurrenceAdapter(occurrence)],
      policy,
      now,
    );
  }

  AgendaViewState _view(RefreshResult result) => AgendaViewState(
        occurrences: result.occurrences,
        statuses: result.statuses,
        lastRefreshedAt: result.startedAt,
      );
}

// ---------------------------------------------------------------------------
// Alert policy
// ---------------------------------------------------------------------------

/// The heads-up profile used for long lead times (>= 5 minutes).
const AlertProfile _headsUpProfile = AlertProfile(
  audioId: 'chime',
  volume: 0.6,
  accent: 'amber',
  fullscreen: false,
  loopAudio: false,
);

/// The urgent profile used for short lead times (< 5 minutes).
const AlertProfile _urgentProfile = AlertProfile(
  audioId: 'alarm',
  volume: 1.0,
  accent: 'red',
  fullscreen: true,
  loopAudio: true,
);

/// Maps one persisted lead-time minute onto a lead-time entry: long lead
/// times get the gentle chime profile, short ones the loud urgent profile.
AlertLeadTime _leadTimeForMinutes(int minutes) => minutes >= 5
    ? AlertLeadTime(Duration(minutes: minutes), _headsUpProfile)
    : AlertLeadTime(Duration(minutes: minutes), _urgentProfile);

/// The alert policy derived from the persisted settings: lead times from
/// [AppSettings.alertLeadMinutes], escalation cadence from
/// [SettingsExtras.repeatIntervalSeconds] / [SettingsExtras.maxAlertDurationMinutes]
/// and the snooze switch from [AppSettings.snoozeEnabled].
final alertPolicyProvider = Provider<AlertPolicy>((ref) {
  final settings = ref.watch(settingsProvider).value ?? AppSettings.defaults();
  final extras =
      ref.watch(settingsExtrasProvider).value ?? SettingsExtras.defaults;
  final repeatEvery = Duration(seconds: extras.repeatIntervalSeconds);
  final holdAfter = Duration(minutes: extras.maxAlertDurationMinutes);
  return AlertPolicy(
    leadTimes: [
      for (final minutes in settings.alertLeadMinutes) _leadTimeForMinutes(minutes),
    ],
    escalation: [
      EscalationStep(
        after: Duration.zero,
        action: EscalationAction.repeatAudioCycle,
        repeatEvery: repeatEvery,
      ),
      const EscalationStep(
        after: Duration(seconds: 30),
        action: EscalationAction.raiseVolume,
      ),
      const EscalationStep(
        after: Duration(seconds: 60),
        action: EscalationAction.reRaiseWindow,
      ),
      const EscalationStep(
        after: Duration(seconds: 90),
        action: EscalationAction.changeAccent,
      ),
      EscalationStep(
        after: holdAfter,
        action: EscalationAction.holdWindowAndRemind,
        repeatEvery: repeatEvery,
      ),
    ],
    snooze: SnoozeConfig(enabled: settings.snoozeEnabled),
  );
});

// ---------------------------------------------------------------------------
// Alert engine
// ---------------------------------------------------------------------------

/// Persistence for the engine's pending set. On Android this doubles as the
/// reschedule-after-boot source ([AndroidResilience]).
final alertPersistencePortProvider =
    Provider<AlertPersistencePort>((ref) => _FileEnginePersistence());

/// JSON-file persistence for the pending trigger set in the
/// application-support directory (atomic temp-file + rename writes, a
/// corrupt document is discarded rather than thrown).
class _FileEnginePersistence implements AlertPersistencePort {
  static const String _fileName = 'pending_triggers.json';

  Future<File> _file() async => File(
      '${(await getApplicationSupportDirectory()).path}/$_fileName');

  @override
  Future<void> savePending(List<PendingTriggerRecord> records) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode([for (final record in records) record.toJson()]),
      flush: true,
    );
    try {
      await tmp.rename(file.path);
    } on FileSystemException {
      // Windows cannot rename over an existing file.
      if (await file.exists()) {
        await file.delete();
      }
      await tmp.rename(file.path);
    }
  }

  @override
  Future<List<PendingTriggerRecord>> loadPending() async {
    final file = await _file();
    try {
      if (!await file.exists()) {
        return const [];
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) {
        return const [];
      }
      return [
        for (final item in decoded)
          if (item is Map)
            PendingTriggerRecord.fromJson(item.cast<String, Object?>()),
      ];
    } on FormatException {
      return const [];
    } on FileSystemException {
      return const [];
    }
  }
}

/// Desktop scheduler port: the desktop app keeps its own heartbeat (no OS
/// alarm exists yet), so this records the engine's armed/cancelled instants
/// in memory. The engine remains the authority; nothing here touches the OS.
final desktopSchedulerPortProvider =
    Provider<AlertSchedulerPort>((ref) => _InProcessSchedulerPort());

/// In-memory [AlertSchedulerPort] for desktop.
class _InProcessSchedulerPort implements AlertSchedulerPort {
  /// The currently armed instants by alarm id, for diagnostics.
  final Map<String, DateTime> armed = {};

  @override
  void schedule(DateTime instantUtc, String alarmId) =>
      armed[alarmId] = instantUtc;

  @override
  void cancel(String alarmId) => armed.remove(alarmId);
}

/// The Android alarm scheduler (`flutter_local_notifications` exact alarms +
/// the `flutter_foreground_task` ringing keep-alive). Android-only; tests
/// override the port provider so this is never constructed.
final androidAlertSchedulerProvider =
    Provider<AndroidAlertScheduler>((ref) => AndroidAlertScheduler(
          notifications: FlutterNotificationGateway(),
          service: FlutterRingingServiceGateway(),
        ));

/// The engine's scheduler port for the current platform.
final alertSchedulerPortProvider = Provider<AlertSchedulerPort>((ref) {
  if (appIsAndroid) {
    return ref.watch(androidAlertSchedulerProvider);
  }
  return ref.watch(desktopSchedulerPortProvider);
});

/// The alert currently ringing, shown by the platform's ringing surface (the
/// desktop main window or the Android `AlertActivity`). Set by the engine
/// surface when the engine fires, cleared when it stops.
final ringingAlarmProvider =
    NotifierProvider<RingingAlarmNotifier, RingingAlarm?>(RingingAlarmNotifier.new);

/// Holds the currently ringing alert.
class RingingAlarmNotifier extends Notifier<RingingAlarm?> {
  @override
  RingingAlarm? build() => null;

  /// Records the alert that just started ringing.
  void set(RingingAlarm alarm) => state = alarm;

  /// Clears the ringing alert when it was the one that stopped.
  void clearIf(String alarmId) {
    if (state?.alarmId == alarmId) {
      state = null;
    }
  }
}

/// The app-wide alert failure reporter: the alert surface reports
/// asynchronous window/audio failures here, and the root
/// [AlertFailureSnackBarListener] surfaces them as SnackBars. A singleton so
/// the surface and the listener share one instance.
final alertFailureReporterProvider = Provider<LoggingAlertFailureReporter>(
  (ref) => LoggingAlertFailureReporter(),
);

/// The engine's user-facing surface for the current platform:
///
///  * desktop: the always-on-top, acknowledgement-gated [DesktopAlertSurface]
///    over `window_manager` + `audioplayers`, recording the ringing alert for
///    the main-window ringing host;
///  * Android: the notification-driven surface that starts the ringing
///    keep-alive service and records the ringing alert for `AlertActivity`.
final alertSurfaceProvider = Provider<AlertSurfacePort>((ref) {
  if (appIsAndroid) {
    final scheduler = ref.watch(androidAlertSchedulerProvider);
    return _AndroidEngineSurface(
      scheduler: scheduler,
      occurrences: () => ref.read(agendaStateProvider).value?.occurrences ??
          const <EventOccurrence>[],
      onRing: (alarm) => ref.read(ringingAlarmProvider.notifier).set(alarm),
      onStop: (alarmId) =>
          ref.read(ringingAlarmProvider.notifier).clearIf(alarmId),
    );
  }
  return DesktopAlertSurface(
    driver: WindowManagerAudioDriver(),
    occurrences: () => ref.read(agendaStateProvider).value?.occurrences ??
        const <EventOccurrence>[],
    onRing: (alarm) => ref.read(ringingAlarmProvider.notifier).set(alarm),
    onStop: (alarmId) =>
        ref.read(ringingAlarmProvider.notifier).clearIf(alarmId),
    failureReporter: ref.watch(alertFailureReporterProvider),
  );
});

/// Android engine surface: `ring` starts the foreground keep-alive service
/// (the alarm notification itself rings natively and lands on
/// `AlertActivity`), `stop` — reached only via engine acknowledgement —
/// cancels the notification and stops the service.
class _AndroidEngineSurface implements AlertSurfacePort {
  _AndroidEngineSurface({
    required this.scheduler,
    required this.occurrences,
    required this.onRing,
    required this.onStop,
  });

  final AndroidAlertScheduler scheduler;
  final List<EventOccurrence> Function() occurrences;
  final void Function(RingingAlarm alarm) onRing;
  final void Function(String alarmId) onStop;

  @override
  void ring(
    AlertTrigger trigger, {
    required List<AcknowledgementAction> actions,
  }) {
    EventOccurrence? occurrence;
    for (final candidate in occurrences()) {
      if (candidate.id == trigger.occurrenceId) {
        occurrence = candidate;
        break;
      }
    }
    final title = occurrence?.title ?? 'Meeting alert';
    onRing(RingingAlarm(
      alarmId: trigger.alarmId,
      occurrenceId: trigger.occurrenceId,
      startUtc: occurrence?.startUtc ?? trigger.instant,
      title: title,
      accent: trigger.lead.profile.accent,
      joinInfo: occurrence?.joinInfo,
    ));
    unawaited(scheduler.startRinging(
      alarmId: trigger.alarmId,
      title: title,
      body: 'Your meeting needs you. Acknowledge to stop the alarm.',
    ));
  }

  @override
  void escalate(String alarmId, EscalationStep step) {
    // The alarm notification is a native, ongoing full-screen alert; audio
    // and screen-wake are native. The engine's escalation cadence only needs
    // the process to stay alive, which the ringing service guarantees.
  }

  @override
  void stop(String alarmId) {
    onStop(alarmId);
    unawaited(scheduler.acknowledge(alarmId));
  }
}

/// The Android resilience layer: restores the engine, re-plans the OS alarm
/// cache after a boot and evaluates the capability ladder. Null on every
/// other platform. `AlertEngine.restore` on Android runs through this so the
/// engine is a single shared instance.
final androidResilienceProvider =
    FutureProvider<AndroidResilience?>((ref) async {
  if (!appIsAndroid) {
    return null;
  }
  return AndroidResilience.restore(
    scheduler: ref.watch(androidAlertSchedulerProvider),
    surface: ref.watch(alertSurfaceProvider),
    persistence: ref.watch(alertPersistencePortProvider),
    presence: EnginePresence.active,
    probe: FlutterNotificationCapabilityProbe(),
    bootFlag: SharedPreferencesBootRescheduleFlag(),
  );
});

/// The single [AlertEngine] of the app, restored from the persisted pending
/// set (absolute UTC instants survive a restart) and wired so the surface's
/// acknowledgements stop alerts through the engine — the only path that ends
/// a ringing alert.
final alertEngineProvider = FutureProvider<AlertEngine>((ref) async {
  final resilience = await ref.watch(androidResilienceProvider.future);
  if (resilience != null) {
    return resilience.engine;
  }

  final scheduler = ref.watch(alertSchedulerPortProvider);
  final surface = ref.watch(alertSurfaceProvider);
  final persistence = ref.watch(alertPersistencePortProvider);
  final engine = await AlertEngine.restore(
    scheduler: scheduler,
    surface: surface,
    persistence: persistence,
    presence: EnginePresence.active,
  );
  if (surface is AlertSurface) {
    surface.setOnAcknowledgement(engine.acknowledge);
  }
  return engine;
});

/// The latest Android capability report (exact alarms, full-screen intent,
/// notifications), filled by the bootstrapper on Android.
final androidCapabilityReportProvider =
    NotifierProvider<AndroidCapabilityReportNotifier, AndroidResilienceReport?>(
        AndroidCapabilityReportNotifier.new);

/// Holds the latest [AndroidResilienceReport].
class AndroidCapabilityReportNotifier extends Notifier<AndroidResilienceReport?> {
  @override
  AndroidResilienceReport? build() => null;

  /// Publishes a freshly evaluated report.
  void update(AndroidResilienceReport report) => state = report;
}

// ---------------------------------------------------------------------------
// Presence + deferral
// ---------------------------------------------------------------------------

/// The presence service over the platform's real mechanism (created through
/// `presence_factory.dart`, which reports `supported=false` where no
/// mechanism exists). Tests override this with a [FakePresenceService].
final presenceServiceProvider =
    Provider<PresenceService>((ref) => StreamPresenceService(
          platform: createPresencePlatform(),
        ));

/// Wires the presence stream into the engine: locked/away defers due alerts,
/// returning fires them; an unlock also runs the wake processing.
final deferralCoordinatorProvider =
    FutureProvider<DeferralCoordinator>((ref) async {
  final engine = await ref.watch(alertEngineProvider.future);
  return DeferralCoordinator(
    presence: ref.watch(presenceServiceProvider),
    engine: engine,
    now: ref.watch(clockProvider),
  );
});

/// The latest derived [PresenceState] for the diagnostics surface.
final latestPresenceProvider =
    NotifierProvider<LatestPresenceNotifier, PresenceState>(LatestPresenceNotifier.new);

/// Mirrors the presence stream into provider state.
class LatestPresenceNotifier extends Notifier<PresenceState> {
  @override
  PresenceState build() {
    final service = ref.watch(presenceServiceProvider);
    final subscription = service.states().listen((state) => this.state = state);
    ref.onDispose(subscription.cancel);
    // Neutral placeholder until the mechanism reports: nothing is asserted
    // about the user before a real sample arrives.
    return const PresenceState(
      locked: false,
      idleFor: Duration.zero,
      active: true,
    );
  }
}

// ---------------------------------------------------------------------------
// Heartbeat
// ---------------------------------------------------------------------------

/// Kill-switch for the engine heartbeat (tests set this to false so no
/// periodic timers outlive a widget test).
final heartbeatEnabledProvider = Provider<bool>((ref) => true);

/// Drives the engine heartbeat: a periodic timer at the engine's
/// [AlertEngine.recommendedHeartbeat] cadence, re-armed whenever the engine
/// (or its pending set) changes. Only runs while [heartbeatEnabledProvider]
/// is true.
final heartbeatProvider =
    NotifierProvider<HeartbeatNotifier, void>(HeartbeatNotifier.new);

/// Owns the engine heartbeat timer.
class HeartbeatNotifier extends Notifier<void> {
  Timer? _timer;

  @override
  void build() {
    final enabled = ref.watch(heartbeatEnabledProvider);
    if (!enabled) {
      return;
    }
    final engineSub = ref.listen(alertEngineProvider, (previous, next) {
      _sync(next.value);
    });
    ref.onDispose(() {
      engineSub.close();
      _timer?.cancel();
    });
    _sync(ref.read(alertEngineProvider).value);
  }

  void _sync(AlertEngine? engine) {
    _timer?.cancel();
    _timer = null;
    final period = engine?.recommendedHeartbeat;
    if (engine == null || period == null) {
      return;
    }
    final clock = ref.read(clockProvider);
    _timer = Timer.periodic(period, (_) {
      ref.read(alertEngineProvider).value?.onTick(clock());
      // Piggyback on the heartbeat tick (1s while ringing, 30s while
      // pending); the poller's 5-minute gate absorbs the fast ticks.
      try {
        unawaited(ref.read(githubPollerProvider).maybePoll());
      } catch (error) {
        debugPrint('github poll trigger failed: $error');
      }
    });
  }
}

// ---------------------------------------------------------------------------
// Desktop tray + autostart
// ---------------------------------------------------------------------------

/// The `GlobalKey<NavigatorState>` the tray "Settings" action (and any
/// non-widget navigation) pushes routes through.
final navigatorKeyProvider =
    Provider<GlobalKey<NavigatorState>>((ref) => GlobalKey<NavigatorState>());

/// The root `GlobalKey<ScaffoldMessengerState>`, so non-widget callers (the
/// tray, the failure listener) can show SnackBars without a [BuildContext].
final scaffoldMessengerKeyProvider = Provider<GlobalKey<ScaffoldMessengerState>>(
  (ref) => GlobalKey<ScaffoldMessengerState>(),
);

/// The real tray backend on desktop, null everywhere else.
final trayPlatformProvider =
    Provider<TrayPlatform?>((ref) => appIsDesktop ? TrayManagerTrayPlatform() : null);

/// The tray controller on desktop (resident-mode policy + menu routing),
/// null everywhere else. Closing the main window hides it; Quit is the only
/// exit.
final trayControllerProvider = Provider<TrayController?>((ref) {
  final platform = ref.watch(trayPlatformProvider);
  if (platform == null) {
    return null;
  }
  return TrayController(
    actions: TrayActions(
      onOpenToday: () async {
        await windowManager.show();
        await windowManager.focus();
      },
      onTestAlert: () => ref.read(testAlertRunnerProvider)(),
      onOpenSettings: () async {
        final navigator = ref.read(navigatorKeyProvider).currentState;
        if (navigator != null) {
          unawaited(navigator.pushNamed(SettingsRoute.path));
        }
      },
      onHideMainWindow: () => windowManager.hide(),
      onQuit: () async {
        await windowManager.destroy();
        // The explicit quit is the only process-exit path.
        exit(0);
      },
    ),
  );
});

/// The autostart controller on desktop, null everywhere else. Constructed
/// lazily (and only read by desktop bootstrapping / settings), so tests
/// never instantiate the `launch_at_startup` plugin.
final autostartControllerProvider = Provider<AutostartController?>((ref) {
  if (!appIsDesktop) {
    return null;
  }
  return AutostartController(platform: LaunchAtStartupAutostartPlatform());
});

// ---------------------------------------------------------------------------
// Bootstrapping
// ---------------------------------------------------------------------------

/// Runs the one-shot app-start side effects: presence + deferral start,
/// platform scheduler/resilience initialisation, tray/autostart application.
/// Watched once by the app root; tests override it with a no-op.
final bootstrapperProvider =
    NotifierProvider<AppBootstrapper, void>(AppBootstrapper.new);

/// Owns the app-start side effects.
class AppBootstrapper extends Notifier<void> {
  bool _trayInitialized = false;

  @override
  void build() {
    unawaited(_run());
  }

  Future<void> _run() async {
    try {
      await _startDeferral();
      if (appIsAndroid) {
        await _bootstrapAndroid();
      } else if (appIsDesktop) {
        await _bootstrapDesktop();
      }
    } catch (error, stackTrace) {
      // A failed bootstrap must never prevent the UI from rendering; the
      // diagnostics surface exposes the resulting degraded state.
      debugPrint('app bootstrap failed: $error\n$stackTrace');
    }
  }

  Future<void> _startDeferral() async {
    final coordinator = await ref.read(deferralCoordinatorProvider.future);
    final extrasSub = ref.listen(settingsExtrasProvider, (previous, next) {
      final extras = next.value;
      if (extras == null) {
        return;
      }
      coordinator.quietWhenAwayThreshold =
          Duration(minutes: extras.quietWhenAwayMinutes);
      coordinator.alertEvenWhileLockedOrAway = extras.alertWhileLockedOrAway;
      unawaited(_applySystemIntegration(extras));
    });
    ref.onDispose(extrasSub.close);
    final extras = await ref.read(settingsExtrasProvider.future);
    coordinator.quietWhenAwayThreshold =
        Duration(minutes: extras.quietWhenAwayMinutes);
    coordinator.alertEvenWhileLockedOrAway = extras.alertWhileLockedOrAway;
    await coordinator.start();
  }

  Future<void> _bootstrapAndroid() async {
    final scheduler = ref.read(androidAlertSchedulerProvider);
    await scheduler.initialize();
    final resilience = await ref.read(androidResilienceProvider.future);
    if (resilience == null) {
      return;
    }
    final now = ref.read(clockProvider)();
    // A boot discards the OS alarm cache: re-arm the persisted triggers.
    await resilience.rescheduleAfterBootIfNeeded(now);
    final report = await resilience.evaluateCapabilities();
    ref.read(androidCapabilityReportProvider.notifier).update(report);
  }

  Future<void> _bootstrapDesktop() async {
    await windowManager.ensureInitialized();
    final listener = _AppWindowListener(() {
      unawaited(ref.read(trayControllerProvider)?.handleMainWindowClose());
    });
    windowManager.addListener(listener);
    ref.onDispose(() => windowManager.removeListener(listener));
    await windowManager.waitUntilReadyToShow();
    await windowManager.show();

    final extras = await ref.read(settingsExtrasProvider.future);
    await _applySystemIntegration(extras);
  }

  /// Applies the tray/autostart extras to the OS. A tray that was disposed
  /// (disabled) cannot be re-initialised in this process — re-enabling takes
  /// effect on the next start; autostart is applied on every change.
  Future<void> _applySystemIntegration(SettingsExtras extras) async {
    final autostart = ref.read(autostartControllerProvider);
    if (autostart != null) {
      await autostart.setEnabled(extras.autostartEnabled);
    }
    final tray = ref.read(trayControllerProvider);
    final platform = ref.read(trayPlatformProvider);
    if (tray == null || platform == null) {
      return;
    }
    if (extras.trayEnabled && !_trayInitialized) {
      await tray.initialize(platform);
      _trayInitialized = true;
    } else if (!extras.trayEnabled &&
        _trayInitialized &&
        tray.state.status == TrayAvailabilityStatus.available) {
      await tray.dispose();
    }
  }
}

/// Forwards the main-window close attempt to the tray's resident policy.
class _AppWindowListener with WindowListener {
  _AppWindowListener(this._onClose);

  final void Function() _onClose;

  @override
  void onWindowClose() => _onClose();
}

// ---------------------------------------------------------------------------
// External actions
// ---------------------------------------------------------------------------

/// Opens a join URL in the system browser on desktop. On Android there is no
/// `url_launcher` dependency yet — the URL is logged until the native
/// open-browser channel lands.
Future<void> _openUrl(String url) async {
  final List<String> command;
  if (appIsMacOS) {
    command = ['open', url];
  } else if (defaultTargetPlatform == TargetPlatform.linux) {
    command = ['xdg-open', url];
  } else if (defaultTargetPlatform == TargetPlatform.windows) {
    command = ['cmd', '/c', 'start', '', url];
  } else {
    debugPrint('join URLs cannot be opened on this platform yet: $url');
    return;
  }
  await Process.start(command.first, command.sublist(1),
      mode: ProcessStartMode.detached);
}

/// The `onJoinMeeting` action for the agenda.
final openUrlProvider =
    Provider<void Function(String url)>((ref) => _openUrl);

/// Executes the end-to-end test alert (usable from widgets and from
/// non-widget callers like the tray, since [WidgetRef] and [Ref] are not
/// interchangeable in riverpod 3).
final testAlertControllerProvider =
    NotifierProvider<TestAlertController, void>(TestAlertController.new);

/// The result of one [TestAlertController.fire] attempt: the alert either
/// rang or the caller gets the exact reason it did not — never silence.
sealed class TestAlertOutcome {
  const TestAlertOutcome();
}

/// The surface accepted the ring; the test alert is now ringing.
final class TestAlertFired extends TestAlertOutcome {
  const TestAlertFired();
}

/// The test alert could not start; [reason] is shown to the user.
final class TestAlertFailure extends TestAlertOutcome {
  const TestAlertFailure(this.reason);

  /// Why the alert could not start (e.g. another alert is already ringing,
  /// or the surface rejected the ring).
  final String reason;
}

/// Rings the test alert INSTANTLY through the real alert surface: no delay,
/// no engine planning, no presence deferral, and nothing an agenda re-plan
/// can retire. The engine never sees the trigger, so its pending set,
/// persistence and heartbeat stay untouched; acknowledgement stops it at the
/// surface (see [acknowledgeRingingAlarmProvider]).
class TestAlertController extends Notifier<void> {
  /// The reserved alarm/occurrence id of the test alert. It can never
  /// collide with a real alarm id (`<occurrenceId>#lead<seconds>`), which is
  /// how the acknowledgement routing recognises it.
  static const String testAlertAlarmId = 'test-alert';

  @override
  void build() {}

  /// Fires the test alert. Returns [TestAlertFired] once the surface
  /// accepted the ring synchronously, or [TestAlertFailure] with the reason
  /// it could not ring.
  Future<TestAlertOutcome> fire() async {
    if (ref.read(ringingAlarmProvider) != null) {
      return const TestAlertFailure('an alert is already ringing');
    }
    final trigger = AlertTrigger(
      alarmId: testAlertAlarmId,
      occurrenceId: testAlertAlarmId,
      instant: ref.read(clockProvider)(),
      lead: const AlertLeadTime(Duration.zero, _urgentProfile),
    );
    try {
      ref.read(alertSurfaceProvider).ring(trigger, actions: const []);
    } catch (error) {
      return TestAlertFailure('$error');
    }
    return const TestAlertFired();
  }
}

/// The ONE test-alert entry point every surface (Settings button, tray menu,
/// onboarding wizard) shares: fires the alert and reports the outcome on the
/// root [ScaffoldMessenger], so every attempt either rings or tells the user
/// exactly why not. Works without a [BuildContext] (the tray path) because
/// the messenger is reached through [scaffoldMessengerKeyProvider].
Future<void> runTestAlertWithFeedback(Ref ref) async {
  final outcome = await ref.read(testAlertControllerProvider.notifier).fire();
  final messenger = ref.read(scaffoldMessengerKeyProvider).currentState;
  switch (outcome) {
    case TestAlertFired():
      await _confirmTestAlertFired(ref, messenger);
    case TestAlertFailure(:final reason):
      messenger?.showSnackBar(
        SnackBar(content: Text('Could not start Test Alert: $reason')),
      );
  }
}

/// Confirms the fired test alert on the root messenger and, on macOS, posts
/// one immediate Notification Center banner alongside it when the permission
/// is granted. The banner is strictly additional: a denied permission warns
/// with an "Open Settings" action but never suppresses the full-screen
/// alert, which has already rung by the time this runs.
Future<void> _confirmTestAlertFired(
  Ref ref,
  ScaffoldMessengerState? messenger,
) async {
  const confirmation = 'Test alert is ringing - acknowledge to stop';
  final gateway = ref.read(notificationGatewayProvider);
  if (gateway == null) {
    messenger?.showSnackBar(const SnackBar(content: Text(confirmation)));
    return;
  }
  switch (await gateway.checkPermission()) {
    case NotificationPermission.granted:
      try {
        await gateway.showTestNotification(
          title: 'Attention Copilot',
          body: confirmation,
        );
      } catch (error) {
        debugPrint('test notification failed: $error');
      }
      messenger?.showSnackBar(const SnackBar(content: Text(confirmation)));
    case NotificationPermission.denied:
      messenger?.showSnackBar(
        SnackBar(
          content: const Text(
            '$confirmation. Notifications are denied - enable them in '
            'System Settings to also get a banner.',
          ),
          action: SnackBarAction(
            label: 'Open Settings',
            onPressed: () => unawaited(gateway.openSettings()),
          ),
        ),
      );
    case NotificationPermission.notDetermined ||
          NotificationPermission.unknown:
      // Never prompt here: the deferred permission request lives in
      // Settings. The full-screen alert is the alarm; the banner is extra.
      messenger?.showSnackBar(const SnackBar(content: Text(confirmation)));
  }
}

/// The shared test-alert entry point as a provider, so call sites holding a
/// [WidgetRef] (Settings, the wizard) reach the exact same code path as the
/// tray.
final testAlertRunnerProvider = Provider<Future<void> Function()>(
  (ref) => () => runTestAlertWithFeedback(ref),
);

/// The shared GitHub-preview entry point as a provider, mirroring
/// [testAlertRunnerProvider] so the Settings button reaches the exact same
/// code path as any non-widget caller.
final githubPreviewRunnerProvider = Provider<Future<void> Function()>(
  (ref) => () => runGithubPreviewWithFeedback(ref),
);

/// Runs the GitHub Preview: one live poll through the real query client and
/// instant channel, then - when the approval toggle is on - ONE synthetic
/// approval event straight through the sink, reported on the root messenger
/// (mirroring [runTestAlertWithFeedback]).
///
/// The synthetic event deliberately bypasses
/// [GhInstantChannel.ingest]: ingest would mark its id seen in the seen-set,
/// and a preview must never consume a real delivery slot. Calling the sink
/// directly emits the banner without touching the seen-set, while the
/// toggle check above keeps the preview honest about filtering. A failed
/// live poll reports its outcome message instead (a missing token asks the
/// user to save one first) and sends no synthetic event.
Future<void> runGithubPreviewWithFeedback(Ref ref) async {
  final messenger = ref.read(scaffoldMessengerKeyProvider).currentState;
  void show(String message) =>
      messenger?.showSnackBar(SnackBar(content: Text(message)));

  final List<GhEvent> live;
  try {
    live = await (await ref.read(githubQueryClientProvider)()).pollOnce();
  } on GithubQueryException catch (error) {
    show(error.outcome.status == GithubAuthStatus.missingToken
        ? 'Save a token first'
        : error.outcome.userMessage);
    return;
  }
  await ref.read(githubInstantChannelProvider).ingest(live);

  if (!ref.read(githubEnabledKindsProvider).contains(GhEventKind.approval)) {
    show('Enable the Approval alerts toggle first');
    return;
  }

  final now = ref.read(clockProvider)();
  final synthetic = GhEvent(
    id: 'preview:${now.millisecondsSinceEpoch}',
    kind: GhEventKind.approval,
    repo: 'owner/repo',
    number: 0,
    title: 'Preview: pull request approved',
    url: 'https://github.com/owner/repo/pull/0',
    triggeredAt: now.toUtc(),
  );
  ref.read(githubEventSinkProvider)(synthetic);
  show('Preview sent');
}

/// Routes acknowledgement of the currently ringing alert to the only path
/// that can end it: the test alert never entered the engine, so it stops at
/// the surface directly; every real alert goes through the engine, the only
/// path that ends a meeting alert.
final acknowledgeRingingAlarmProvider = Provider<void Function(String alarmId)>(
  (ref) => (alarmId) {
    if (alarmId == TestAlertController.testAlertAlarmId) {
      ref.read(alertSurfaceProvider).stop(alarmId);
      return;
    }
    ref.read(alertEngineProvider).value?.acknowledge(alarmId);
  },
);

/// Adapter from the data-model occurrence to the engine's minimal view.
class _AlertOccurrenceAdapter implements AlertOccurrence {
  const _AlertOccurrenceAdapter(this.occurrence);

  final EventOccurrence occurrence;

  @override
  String get id => occurrence.id;

  @override
  DateTime get startUtc => occurrence.startUtc;

  @override
  DateTime get endUtc => occurrence.endUtc;

  @override
  List<AlertLeadTime>? get leadTimesOverride => null;

  @override
  bool get hasJoinAction => occurrence.joinInfo != null;
}

// ---------------------------------------------------------------------------
// Onboarding actions
// ---------------------------------------------------------------------------

/// Connect / permission / finish actions shared by the wizard and the
/// settings screen.
final onboardingControllerProvider =
    NotifierProvider<OnboardingController, void>(OnboardingController.new);

/// Executes the wizard and settings connect flows.
class OnboardingController extends Notifier<void> with WidgetsBindingObserver {
  @override
  void build() {
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() => WidgetsBinding.instance.removeObserver(this));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && appIsMacOS) {
      unawaited(refreshEventKitPermission());
      unawaited(refreshNotificationPermission());
    }
  }

  /// Enables EventKit only after macOS confirms full calendar access. Every
  /// other result, including an unchanged `notDetermined` on macOS < 14,
  /// leaves the source disabled and refreshes the reactive posture.
  Future<bool> enableMacCalendars() async {
    var granted = false;
    try {
      final registry = await ref.read(registryProvider.future);
      final source = registry.lookup(eventKitSourceId);
      if (source is EventKitSource) {
        granted = await source.checkAuthorization() ==
                EventKitAuthorization.granted ||
            await source.requestFullAccess();
      }
    } catch (error) {
      debugPrint('macOS calendar permission request failed: $error');
    }

    final extras = await ref.read(settingsExtrasProvider.future);
    await ref
        .read(settingsExtrasProvider.notifier)
        .save(extras.copyWith(macCalendarsEnabled: granted));
    ref.read(registryRevisionProvider.notifier).bump();
    return granted;
  }

  /// Re-probes EventKit after returning from System Settings. A changed
  /// posture rebuilds the registry; a fresh grant also enables the source.
  Future<void> refreshEventKitPermission() async {
    try {
      final registry = await ref.read(registryProvider.future);
      final source = registry.lookup(eventKitSourceId);
      if (source is! EventKitSource) {
        return;
      }
      final previousPosture = ref.read(eventKitPermissionPostureProvider).value ??
          source.permissionPosture;
      final authorization = await source.checkAuthorization();
      final nextPosture = source.permissionPosture;
      final granted = authorization == EventKitAuthorization.granted;
      final enabled =
          (await ref.read(settingsExtrasProvider.future)).macCalendarsEnabled;
      if (previousPosture == nextPosture && granted == enabled) {
        return;
      }
      if (granted != enabled) {
        final extras = await ref.read(settingsExtrasProvider.future);
        await ref
            .read(settingsExtrasProvider.notifier)
            .save(extras.copyWith(macCalendarsEnabled: granted));
      }
      ref.read(registryRevisionProvider.notifier).bump();
    } catch (error) {
      debugPrint('macOS calendar permission refresh failed: $error');
    }
  }

  /// Re-probes the notification permission after returning from System
  /// Settings. Passive: the probe never shows the OS prompt.
  Future<void> refreshNotificationPermission() async {
    if (!appIsMacOS) {
      return;
    }
    ref.invalidate(notificationPermissionProvider);
    await ref.read(notificationPermissionProvider.future);
  }

  /// Stores the Google client id and runs the interactive OAuth flow
  /// (desktop only — on Android, Google calendars arrive via
  /// CalendarContract).
  Future<void> connectGoogle(String clientId) async {
    final settings = ref.read(settingsProvider).value;
    if (settings == null) {
      return;
    }
    await ref
        .read(settingsProvider.notifier)
        .save(settings.copyWith(googleClientId: clientId));
    if (!appIsAndroid) {
      try {
        final registry = await ref.read(registryProvider.future);
        final source = registry.lookup('google:primary');
        if (source is GoogleCalendarSource) {
          await source.authenticate();
        }
      } catch (error) {
        debugPrint('google connect failed: $error');
      }
    }
    ref.read(registryRevisionProvider.notifier).bump();
  }

  /// Persists an ICS feed URL (as a secret: it may embed a bearer parameter)
  /// and re-registers the source.
  Future<void> addIcsUrl(String url) async {
    await ref.read(secretStoreProvider).saveIcsBearerUrl(url);
    final extras = await ref.read(settingsExtrasProvider.future);
    await ref
        .read(settingsExtrasProvider.notifier)
        .save(extras.copyWith(icsUrl: url));
    ref.read(registryRevisionProvider.notifier).bump();
  }

  /// Requests calendar permission for [sourceId] in context (never at app
  /// start).
  Future<void> requestPermission(String sourceId) async {
    try {
      if (sourceId == eventKitSourceId) {
        await enableMacCalendars();
        return;
      }
      final registry = await ref.read(registryProvider.future);
      final source = registry.lookup(sourceId);
      if (source is CalendarContractSource) {
        await source.requestPermission();
      }
    } catch (error) {
      debugPrint('permission request failed: $error');
    }
    ref.read(registryRevisionProvider.notifier).bump();
  }

  /// Directs the user to the system privacy settings for a denied source.
  Future<void> openSystemSettings(String sourceId) async {
    try {
      final registry = await ref.read(registryProvider.future);
      final source = registry.lookup(sourceId);
      if (source is EventKitSource) {
        await source.openSystemSettings();
      }
      // Android CalendarContract: the system app-settings deep link needs a
      // native channel (pending native todo); nothing to do here yet.
    } catch (error) {
      debugPrint('open system settings failed: $error');
    }
  }

  /// Completes onboarding: force a registry re-evaluation so the home route
  /// flips from the wizard to the agenda.
  Future<void> finish() async {
    ref.read(registryRevisionProvider.notifier).bump();
  }
}

// ---------------------------------------------------------------------------
// Wizard statuses
// ---------------------------------------------------------------------------

/// The wizard's per-source setup statuses, computed from the live registry
/// (permission probes included, so a denied grant shows "Open Settings").
final wizardSourcesProvider =
    FutureProvider<List<WizardCalendarSource>>((ref) async {
  final registry = await ref.watch(registryProvider.future);
  final secrets = ref.watch(secretStoreProvider);

  final sources = <WizardCalendarSource>[];
  for (final source in registry.all) {
    final WizardSourceStatus status;
    if (source is EventKitSource) {
      status = await _eventKitStatus(source);
    } else if (source is CalendarContractSource) {
      status = await source.hasPermission()
          ? const WizardSourceStatus.connected()
          : const WizardSourceStatus.needsPermission();
    } else if (source is GoogleCalendarSource) {
      status = await secrets.readAccessToken() != null
          ? const WizardSourceStatus.connected()
          : const WizardSourceStatus.notConfigured();
    } else {
      // ICS: configured by construction (the registry only holds one once a
      // feed URL exists).
      status = const WizardSourceStatus.connected();
    }
    sources.add(WizardCalendarSource(
      id: source.id,
      displayName: source.displayName,
      status: status,
    ));
  }
  return sources;
});

Future<WizardSourceStatus> _eventKitStatus(EventKitSource source) async {
  try {
    final authorization = await source.checkAuthorization();
    return switch (authorization) {
      EventKitAuthorization.granted => const WizardSourceStatus.connected(),
      EventKitAuthorization.notDetermined =>
        const WizardSourceStatus.needsPermission(),
      EventKitAuthorization.denied ||
      EventKitAuthorization.restricted ||
      EventKitAuthorization.writeOnly =>
        const WizardSourceStatus.permissionDenied(),
      _ => const WizardSourceStatus.error('EventKit unavailable'),
    };
  } on SourcePermissionDeniedException catch (error) {
    return WizardSourceStatus.error(error.toString());
  }
}

// ---------------------------------------------------------------------------
// Diagnostics state
// ---------------------------------------------------------------------------

/// Capability statuses for the diagnostics surface (Android capability
/// ladder; empty on desktop where no OS alarm capability exists yet).
final diagnosticsCapabilitiesProvider =
    Provider<Map<String, diagnostics.Capability>>((ref) {
  final report = ref.watch(androidCapabilityReportProvider);
  if (report == null) {
    return const {};
  }
  return {
    for (final status in report.capabilities)
      status.capability.name: diagnostics.Capability(
        status.granted == true
            ? diagnostics.CapabilityStatus.ok
            : diagnostics.CapabilityStatus.degraded,
        status.granted == true ? null : status.explanation,
      ),
  };
});

diagnostics.SourceDiagnostics _sourceDiagnostics(SourceStatus status) =>
    switch (status.kind) {
      SourceStatusKind.error => diagnostics.SourceDiagnostics(
          diagnostics.SourceStatus.unavailable,
          status.reason,
        ),
      SourceStatusKind.permissionDenied => diagnostics.SourceDiagnostics(
          diagnostics.SourceStatus.degraded,
          status.reason ?? 'permission denied',
        ),
      SourceStatusKind.refreshing || SourceStatusKind.idle =>
        const diagnostics.SourceDiagnostics(diagnostics.SourceStatus.ok),
    };

// ---------------------------------------------------------------------------
// UI: routes + home
// ---------------------------------------------------------------------------

/// The floating Settings entry point overlaying the home screens (the
/// agenda and wizard screens own their app bars; the composition root owns
/// the global navigation affordances).
class HomeHost extends StatelessWidget {
  const HomeHost({
    super.key,
    required this.child,
    this.showSettingsButton = true,
  });

  /// The screen to host (agenda or onboarding wizard).
  final Widget child;

  /// Whether to show the floating Settings button. Hidden while the
  /// onboarding wizard is shown so it never covers the wizard navigation.
  final bool showSettingsButton;

  /// Test/accessibility key of the Settings button.
  static const Key settingsButtonKey = ValueKey('app-settings-button');

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: child,
      floatingActionButton: showSettingsButton
          ? FloatingActionButton(
              key: settingsButtonKey,
              tooltip: 'Settings',
              onPressed: () =>
                  Navigator.of(context).pushNamed(SettingsRoute.path),
              child: const Icon(Icons.settings_outlined),
            )
          : null,
    );
  }
}

/// The home route: the onboarding wizard while no calendar source is
/// configured, otherwise the today-first agenda.
class HomeRouter extends ConsumerWidget {
  const HomeRouter({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final registry = ref.watch(registryProvider);
    final agenda = ref.watch(agendaStateProvider);
    final settings = ref.watch(settingsProvider);
    final timezone = ref.watch(localTimezoneProvider);
    final extras = ref.watch(settingsExtrasProvider);

    final registryReady = registry.value;
    final settingsReady = settings.value;
    final timezoneReady = timezone.value;
    if (registryReady == null || settingsReady == null || timezoneReady == null) {
      return const Scaffold(
        body: Center(
          child: CircularProgressIndicator(key: ValueKey('app-loading')),
        ),
      );
    }

    if (registryReady.enabledSources.isEmpty &&
        !(extras.value ?? SettingsExtras.defaults).wizardDismissed) {
      final wizardSources = ref.watch(wizardSourcesProvider);
      return HomeHost(
        showSettingsButton: false,
        child: wizardSources.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(child: Text('Failed to load sources: $error')),
          data: (sources) => _buildWizard(ref, sources),
        ),
      );
    }

    return HomeHost(
      child: agenda.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => AgendaScreen(
          occurrences: const [],
          statuses: const {},
          sourceDisplayNames: _displayNames(registryReady),
          anySourcesEnabled: true,
          lastRefreshedAt: null,
          onRefresh: () => ref.read(agendaStateProvider.notifier).refreshNow(),
          clock: ref.read(clockProvider),
          timezone: timezoneReady,
          onJoinMeeting: ref.read(openUrlProvider),
          onGrantCalendarAccess: (sourceId) => unawaited(
            ref
                .read(onboardingControllerProvider.notifier)
                .requestPermission(sourceId),
          ),
          onOpenCalendarSettings: (sourceId) => unawaited(
            ref
                .read(onboardingControllerProvider.notifier)
                .openSystemSettings(sourceId),
          ),
        ),
        data: (state) => AgendaScreen(
          occurrences: state.occurrences,
          statuses: state.statuses,
          sourceDisplayNames: _displayNames(registryReady),
          anySourcesEnabled: registryReady.enabledSources.isNotEmpty,
          lastRefreshedAt: state.lastRefreshedAt,
          onRefresh: () => ref.read(agendaStateProvider.notifier).refreshNow(),
          clock: ref.read(clockProvider),
          timezone: timezoneReady,
          onJoinMeeting: ref.read(openUrlProvider),
          onGrantCalendarAccess: (sourceId) => unawaited(
            ref
                .read(onboardingControllerProvider.notifier)
                .requestPermission(sourceId),
          ),
          onOpenCalendarSettings: (sourceId) => unawaited(
            ref
                .read(onboardingControllerProvider.notifier)
                .openSystemSettings(sourceId),
          ),
        ),
      ),
    );
  }

  Widget _buildWizard(WidgetRef ref, List<WizardCalendarSource> sources) {
    return OnboardingWizard(
      sources: sources,
      onTestAlert: () => ref.read(testAlertRunnerProvider)(),
      onFinish: () => ref.read(onboardingControllerProvider.notifier).finish(),
      onSkip: () {
        final current =
            ref.read(settingsExtrasProvider).value ?? SettingsExtras.defaults;
        unawaited(
          ref.read(settingsExtrasProvider.notifier).save(
            current.copyWith(wizardDismissed: true),
          ),
        );
      },
      onConnectGoogle: (clientId) => unawaited(
        ref.read(onboardingControllerProvider.notifier).connectGoogle(clientId),
      ),
      onAddIcsUrl: (url) => unawaited(
        ref.read(onboardingControllerProvider.notifier).addIcsUrl(url),
      ),
      onRequestPermission: (sourceId) => unawaited(
        ref.read(onboardingControllerProvider.notifier).requestPermission(sourceId),
      ),
      onOpenSettings: (sourceId) => unawaited(
        ref.read(onboardingControllerProvider.notifier).openSystemSettings(sourceId),
      ),
    );
  }

  static Map<String, String> _displayNames(CalendarSourceRegistry registry) => {
        for (final source in registry.all) source.id: source.displayName,
      };
}

/// The settings route: renders [SettingsScreen] over the live providers and
/// applies every change back into the stores and the OS integrations.
class SettingsRoute extends ConsumerWidget {
  const SettingsRoute({super.key});

  /// Route path (also used by the tray "Settings" action).
  static const String path = '/settings';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final extras = ref.watch(settingsExtrasProvider);
    final githubPollState = ref.watch(githubPollStateProvider);
    final onboarding = ref.read(onboardingControllerProvider.notifier);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: settings.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Failed to load settings: $error')),
        data: (value) => extras.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) =>
              Center(child: Text('Failed to load settings: $error')),
          data: (currentExtras) => SettingsScreen(
            settings: value,
            onSettingsChanged: (next) => unawaited(
              ref.read(settingsProvider.notifier).save(next),
            ),
            extras: currentExtras,
            onExtrasChanged: (next) {
              if (next.macCalendarsEnabled &&
                  !currentExtras.macCalendarsEnabled) {
                unawaited(_enableMacCalendars(context, ref, onboarding));
                return;
              }
              unawaited(
                ref.read(settingsExtrasProvider.notifier).save(next),
              );
              unawaited(_applyExtras(ref, next));
            },
            onTestAlert: () => unawaited(ref.read(testAlertRunnerProvider)()),
            onPreviewAudio: (sourceId) =>
                unawaited(_previewAudio(context, sourceId)),
            onGoogleConnect: (clientId) =>
                unawaited(onboarding.connectGoogle(clientId)),
            onGoogleDisconnect: () => unawaited(_disconnectGoogle(ref)),
            onIcsConnect: (url) => unawaited(onboarding.addIcsUrl(url)),
            onIcsDisconnect: () => unawaited(_disconnectIcs(ref)),
            onOpenDiagnostics: () => unawaited(
              Navigator.of(context).pushNamed(DiagnosticsRoute.path),
            ),
            notificationPermission:
                ref.watch(notificationPermissionProvider).value,
            onRequestNotifications: () =>
                unawaited(_requestNotifications(context, ref)),
            onOpenNotificationSettings: () =>
                unawaited(_openNotificationSettings(ref)),
            onSaveGithubPat: (pat) =>
                unawaited(_saveGithubPat(context, ref, pat)),
            githubPollState: githubPollState,
            onPreviewGithub: () =>
                unawaited(ref.read(githubPreviewRunnerProvider)()),
          ),
        ),
      ),
    );
  }

  Future<void> _previewAudio(BuildContext context, String sourceId) async {
    final outcome = await previewAudio(
      sourceId: sourceId,
      playSystemSound: () => SystemSound.play(SystemSoundType.alert),
    );
    if (!context.mounted) return;

    switch (outcome) {
      case AudioPreviewSuccess():
        break;
      case AudioPreviewFailure(:final reason):
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Audio preview failed: $reason')),
        );
        break;
    }
  }

  /// Enables the macOS calendar source request-first. Every non-grant leaves
  /// the switch off and shows a SnackBar; a denial adds an "Open Settings"
  /// action that opens the Calendars privacy pane.
  Future<void> _enableMacCalendars(
    BuildContext context,
    WidgetRef ref,
    OnboardingController onboarding,
  ) async {
    final granted = await onboarding.enableMacCalendars();
    if (granted || !context.mounted) {
      return;
    }

    SourcePermissionPosture? posture;
    try {
      posture = await ref.read(eventKitPermissionPostureProvider.future);
    } catch (error) {
      debugPrint('macOS calendar posture refresh failed: $error');
    }
    if (!context.mounted) {
      return;
    }

    final message = switch (posture) {
      SourcePermissionPosture.denied =>
          'Calendar access is denied. Allow it in System Settings.',
      SourcePermissionPosture.restricted =>
          'Calendar access is restricted by macOS.',
      SourcePermissionPosture.writeOnly => 'Calendar read access is required.',
      SourcePermissionPosture.notDetermined =>
          'Calendar access was not granted.',
      SourcePermissionPosture.unsupported =>
          'The macOS full-access prompt is unavailable on this system.',
      null => 'Calendar access could not be enabled.',
    };
    final canOpenSettings = switch (posture) {
      SourcePermissionPosture.denied ||
      SourcePermissionPosture.restricted ||
      SourcePermissionPosture.writeOnly =>
        true,
      SourcePermissionPosture.notDetermined ||
      SourcePermissionPosture.unsupported ||
      null =>
        false,
    };
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        action: canOpenSettings
            ? SnackBarAction(
                label: 'Open Settings',
                onPressed: () => unawaited(
                  onboarding.openSystemSettings(eventKitSourceId),
                ),
              )
            : null,
      ),
    );
  }

  /// The deferred in-context notification permission request (never at app
  /// launch). Mirrors the calendar denial flow: every non-grant leaves a
  /// SnackBar, a denial adds an "Open Settings" action.
  Future<void> _requestNotifications(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final gateway = ref.read(notificationGatewayProvider);
    if (gateway == null) {
      return;
    }
    final outcome = await gateway.requestPermission();
    await ref
        .read(onboardingControllerProvider.notifier)
        .refreshNotificationPermission();
    if (!context.mounted) {
      return;
    }
    switch (outcome) {
      case NotificationPermissionGranted():
        break;
      case NotificationPermissionDenied():
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content:
                const Text('Notifications are denied. Allow them in System Settings.'),
            action: SnackBarAction(
              label: 'Open Settings',
              onPressed: () => unawaited(gateway.openSettings()),
            ),
          ),
        );
      case NotificationPermissionRequestFailed(:final reason):
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not request notification permission: $reason'),
          ),
        );
    }
  }

  Future<void> _openNotificationSettings(WidgetRef ref) async {
    await ref.read(notificationGatewayProvider)?.openSettings();
  }

  /// Applies the tray/autostart extras to the OS after a settings change.
  Future<void> _applyExtras(WidgetRef ref, SettingsExtras extras) async {
    final autostart = ref.read(autostartControllerProvider);
    if (autostart != null) {
      await autostart.setEnabled(extras.autostartEnabled);
    }
    final tray = ref.read(trayControllerProvider);
    final platform = ref.read(trayPlatformProvider);
    if (tray == null || platform == null) {
      return;
    }
    if (extras.trayEnabled &&
        tray.state.status == TrayAvailabilityStatus.initializing) {
      await tray.initialize(platform);
    } else if (!extras.trayEnabled &&
        tray.state.status == TrayAvailabilityStatus.available) {
      await tray.dispose();
    }
  }

  Future<void> _disconnectGoogle(WidgetRef ref) async {
    await ref.read(secretStoreProvider).clearAuth();
    ref.read(registryRevisionProvider.notifier).bump();
  }

  Future<void> _disconnectIcs(WidgetRef ref) async {
    await ref.read(secretStoreProvider).saveIcsBearerUrl(null);
    ref.read(registryRevisionProvider.notifier).bump();
  }

  /// Saves a newly entered GitHub token to the secret store and resets the
  /// poller, so a poller blocked by the old token (rejected, rate-limited
  /// or missing) resumes polling with the new credential on the next cycle.
  /// The auth client's cache notices the token change on its own, so no
  /// further invalidation is needed here.
  Future<void> _saveGithubPat(
    BuildContext context,
    WidgetRef ref,
    String pat,
  ) async {
    try {
      await ref.read(secretStoreProvider).saveGithubPat(pat);
    } catch (error) {
      debugPrint('saving the GitHub token failed: $error');
      if (!context.mounted) return;
      final message = error is PlatformException
          ? 'Could not save the token. macOS refused keychain access - '
                'please update the app build and try again.'
          : 'Could not save the token. Please try again.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      return;
    }
    ref.read(githubPollerProvider).reset();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('GitHub token saved.')),
    );
  }
}

/// The diagnostics route: a live snapshot of the engine's departure records,
/// per-source statuses, presence, capabilities and the next trigger.
class DiagnosticsRoute extends ConsumerWidget {
  const DiagnosticsRoute({super.key});

  /// Route path.
  static const String path = '/diagnostics';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final engine = ref.watch(alertEngineProvider).value;
    final agenda = ref.watch(agendaStateProvider).value;
    final registry = ref.watch(registryProvider).value;
    final pending = engine?.pendingTriggers ?? const <AlertTrigger>[];

    final sources = <String, diagnostics.SourceDiagnostics>{
      for (final entry in agenda?.statuses.entries ??
          const <MapEntry<String, SourceStatus>>[])
        registry?.lookup(entry.key)?.displayName ?? entry.key:
            _sourceDiagnostics(entry.value),
    };

    return Scaffold(
      appBar: AppBar(title: const Text('Diagnostics')),
      body: diagnostics.DiagnosticsView(
        records: engine?.records ?? const <AlertEngineRecord>[],
        sources: sources,
        presence: ref.watch(latestPresenceProvider),
        capabilities: ref.watch(diagnosticsCapabilitiesProvider),
        nextTrigger: pending.isEmpty ? null : pending.first.instant,
        onCopyReport: (report) =>
            unawaited(Clipboard.setData(ClipboardData(text: report))),
        now: ref.watch(clockProvider)(),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Alert failure listener
// ---------------------------------------------------------------------------

/// Surfaces asynchronous alert failures (window/audio) as SnackBars on the
/// root messenger, so a failure after the ring never stays silent. Mounted
/// once at the app root; shows each reported failure exactly once.
class AlertFailureSnackBarListener extends ConsumerStatefulWidget {
  const AlertFailureSnackBarListener({super.key, required this.child});

  /// The app content.
  final Widget child;

  @override
  ConsumerState<AlertFailureSnackBarListener> createState() =>
      _AlertFailureSnackBarListenerState();
}

class _AlertFailureSnackBarListenerState
    extends ConsumerState<AlertFailureSnackBarListener> {
  LoggingAlertFailureReporter? _reporter;
  int _shownCount = 0;

  @override
  void initState() {
    super.initState();
    _reporter = ref.read(alertFailureReporterProvider);
    _reporter!.addListener(_showNewFailures);
  }

  @override
  void dispose() {
    _reporter?.removeListener(_showNewFailures);
    super.dispose();
  }

  void _showNewFailures() {
    final failures = _reporter!.failures;
    if (failures.length <= _shownCount) {
      return;
    }
    final newFailures = failures.sublist(_shownCount);
    _shownCount = failures.length;
    final messenger = ref.read(scaffoldMessengerKeyProvider).currentState;
    if (messenger == null) {
      return;
    }
    for (final failure in newFailures) {
      messenger.showSnackBar(
        SnackBar(
          content:
              Text('Alert failed: ${failure.message ?? failure.reason.name}'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Surfaces NEW GitHub poll failures as SnackBars on the root messenger, so
/// a rejected token or a missing scope is visible even when Settings is not
/// open (the persistent per-source line lives in Settings). Mirrors
/// [AlertFailureSnackBarListener]: mounted once at the app root.
///
/// Transitions only: the status is compared with the previous poll state,
/// so a repeated failure in the same state never re-notifies, and `ok`,
/// `idle`, `missingToken` and `rateLimited` never show a SnackBar here -
/// the rate-limit pause is visible in Settings. Rejected and
/// scope-insufficient failures carry an "Open Settings" action to the fix.
class GithubFailureSnackBarListener extends ConsumerWidget {
  const GithubFailureSnackBarListener({super.key, required this.child});

  /// The app content.
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen<GithubPollState>(githubPollStateProvider, (previous, next) {
      if (previous?.status == next.status) {
        return;
      }
      final message = switch (next.status) {
        GithubPollStatus.rejected ||
        GithubPollStatus.scopeInsufficient ||
        GithubPollStatus.failed =>
          next.outcome?.userMessage ??
              'GitHub could not be reached. Try again later.',
        _ => null,
      };
      if (message == null) {
        return;
      }
      final opensSettings = next.status == GithubPollStatus.rejected ||
          next.status == GithubPollStatus.scopeInsufficient;
      ref.read(scaffoldMessengerKeyProvider).currentState?.showSnackBar(
            SnackBar(
              content: Text(message),
              action: opensSettings
                  ? SnackBarAction(
                      label: 'Open Settings',
                      onPressed: () {
                        final navigator =
                            ref.read(navigatorKeyProvider).currentState;
                        if (navigator != null) {
                          unawaited(
                              navigator.pushNamed(SettingsRoute.path));
                        }
                      },
                    )
                  : null,
            ),
          );
    });
    return child;
  }
}

// ---------------------------------------------------------------------------
// Desktop ringing host (main window)
// ---------------------------------------------------------------------------

/// The desktop ringing host: while an alert rings, the single managed window
/// shows the acknowledgement-gated [RingingAlertView] instead of the
/// navigator content.
///
/// The window flags (always-on-top, fullscreen, close lock) are applied and
/// restored by [DesktopAlertSurface]; this widget only decides what the
/// window renders. Acknowledgement goes to the engine — the only path that
/// ends an alert — whose `stop` clears [ringingAlarmProvider], unmounting
/// the view and revealing the agenda again.
class DesktopRingingHost extends ConsumerWidget {
  const DesktopRingingHost({super.key, required this.child});

  /// The normal navigator content, shown while nothing is ringing.
  final Widget? child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final alarm = ref.watch(ringingAlarmProvider);
    if (!appIsDesktop || alarm == null) {
      return child ?? const SizedBox.shrink();
    }
    // The Scaffold keeps a root-messenger scaffold registered while the
    // ringing view replaces the navigator content, so the test-alert
    // confirmation and asynchronous failure SnackBars still have somewhere
    // to show. It is transparent: the view paints its own surface.
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: RingingAlertView(
        title: alarm.title,
        startUtc: alarm.startUtc,
        nowUtc: ref.watch(clockProvider)(),
        joinInfo: alarm.joinInfo,
        accent: alarm.accent,
        onAcknowledgement: (action) {
          ref.read(acknowledgeRingingAlarmProvider)(alarm.alarmId);
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Android ringing surface (AlertActivity)
// ---------------------------------------------------------------------------

/// Boots the full-screen ringing content for the Android `AlertActivity`.
///
/// The activity runs its own isolate, so this builds a fresh provider
/// container. The currently ringing alert comes from [ringingAlarmProvider]
/// when this isolate fired it, or — after a process restart — from the
/// persisted pending set (a `fired` record without a later `acknowledged`).
/// Reading the intent payload from `AlertActivity.alertPayload` needs the
/// native channel of the alert-activity todo; the persisted fallback covers
/// the restart case today.
class RingingAlertActivityRoot extends ConsumerWidget {
  const RingingAlertActivityRoot({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final alarm = ref.watch(ringingAlarmProvider) ?? _restoredRinging(ref);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: alarm == null
          ? const Scaffold(body: Center(child: Text('No active alert')))
          : RingingAlertView(
              title: alarm.title,
              startUtc: alarm.startUtc,
              nowUtc: ref.watch(clockProvider)(),
              joinInfo: alarm.joinInfo,
              accent: alarm.accent,
              onAcknowledgement: (action) {
                ref.read(acknowledgeRingingAlarmProvider)(alarm.alarmId);
              },
            ),
    );
  }

  /// Derives the alert still ringing after a restart from the persisted
  /// records: the last `fired` departure without a later `acknowledged`.
  RingingAlarm? _restoredRinging(WidgetRef ref) {
    final engine = ref.watch(alertEngineProvider).value;
    if (engine == null) {
      return null;
    }
    final acknowledged = <String>{};
    AlertEngineRecord? fired;
    for (final record in engine.records) {
      switch (record.reason) {
        case AlertRecordReason.fired:
          fired = record;
        case AlertRecordReason.acknowledged:
          acknowledged.add(record.alarmId);
        case AlertRecordReason.deferredLocked ||
              AlertRecordReason.deferredAway ||
              AlertRecordReason.meetingEnded ||
              AlertRecordReason.occurrenceRemoved:
          break;
      }
    }
    if (fired == null || acknowledged.contains(fired.alarmId)) {
      return null;
    }
    AlertTrigger? trigger;
    for (final pending in engine.pendingTriggers) {
      if (pending.alarmId == fired.alarmId) {
        trigger = pending;
        break;
      }
    }
    if (trigger == null) {
      return null;
    }
    final occurrence = ref
        .watch(agendaStateProvider)
        .value
        ?.occurrences
        .where((o) => o.id == trigger!.occurrenceId)
        .firstOrNull;
    return RingingAlarm(
      alarmId: trigger.alarmId,
      occurrenceId: trigger.occurrenceId,
      startUtc: trigger.instant,
      title: occurrence?.title ?? 'Meeting alert',
      accent: trigger.lead.profile.accent,
      joinInfo: occurrence?.joinInfo,
    );
  }
}

/// Boots the `AlertActivity` ringing surface as its own app root.
Future<void> runRingingAlertActivity() async {
  WidgetsFlutterBinding.ensureInitialized();
  tzdata.initializeTimeZones();
  runApp(const ProviderScope(child: RingingAlertActivityRoot()));
}
