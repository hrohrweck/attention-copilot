import 'dart:io';

import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/data/storage/settings_store.dart';
import 'package:attention_copilot/github/android_poller.dart';
import 'package:attention_copilot/github/github_auth.dart';
import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/poller.dart';
import 'package:attention_copilot/github/query_model.dart';
import 'package:attention_copilot/github/seen_set_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:workmanager/workmanager.dart';

/// Application entry point: initialises the binding and the bundled tzdata
/// database, resolves the device's IANA timezone, then boots the composed
/// app inside a [ProviderScope] whose timezone provider is pinned to the
/// resolved zone.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _registerGithubBackgroundPoll();
  final timezone = await resolveLocalTimezone();
  runApp(
    ProviderScope(
      overrides: [
        localTimezoneProvider.overrideWith((ref) => timezone),
      ],
      child: const AttentionCopilotApp(),
    ),
  );
}

/// The composed application root: starts the one-shot bootstrapper and the
/// engine heartbeat, then renders the route table (home = onboarding wizard
/// or agenda, plus Settings and Diagnostics).
class AttentionCopilotApp extends ConsumerWidget {
  const AttentionCopilotApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Watched once: these providers run the app-start side effects.
    ref.watch(bootstrapperProvider);
    ref.watch(heartbeatProvider);

    return MaterialApp(
      navigatorKey: ref.watch(navigatorKeyProvider),
      scaffoldMessengerKey: ref.watch(scaffoldMessengerKeyProvider),
      title: 'Attention Copilot',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
      ),
      // The failure listener sits above the ringing host so it stays mounted
      // while an alert rings; the desktop ringing host wraps the navigator:
      // while an alert rings, the main window shows the acknowledgement-gated
      // ringing view instead of the route content.
      builder: (context, child) => AlertFailureSnackBarListener(
        child: GithubFailureSnackBarListener(
          child: DesktopRingingHost(child: child),
        ),
      ),
      home: const HomeRouter(),
      routes: {
        SettingsRoute.path: (_) => const SettingsRoute(),
        DiagnosticsRoute.path: (_) => const DiagnosticsRoute(),
      },
    );
  }
}

/// Registers the one periodic WorkManager task that polls GitHub while the
/// app is not running. Android-only and fail-silent: workmanager calls
/// throw on unsupported platforms, so desktop and test environments must
/// never see a crash from registration. The 15-minute frequency is
/// WorkManager's enforced platform floor for periodic work (see
/// [githubBackgroundFrequency]); desktop keeps its 5-minute foreground
/// cadence. `ExistingPeriodicWorkPolicy.update` makes re-registering on
/// every app start safe: it applies the current specification without
/// cancelling the work or resetting its timer, unlike `replace`.
Future<void> _registerGithubBackgroundPoll() async {
  if (!Platform.isAndroid) return;
  try {
    final workmanager = Workmanager();
    await workmanager.initialize(callbackDispatcher);
    await workmanager.registerPeriodicTask(
      githubBackgroundUniqueName,
      githubBackgroundTaskName,
      frequency: githubBackgroundFrequency,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
    );
  } catch (error) {
    debugPrint('github background poll registration failed: $error');
  }
}

/// WorkManager background entry point, in its own isolate: constructs the
/// real dependencies and runs one background poll. Always reports success
/// so a bad token or a failed poll never disturbs the periodic schedule.
/// This is separate from the `flutter_foreground_task` ringing keep-alive,
/// which is untouched.
@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    if (task == githubBackgroundTaskName) {
      try {
        await _runRealGithubBackgroundPoll();
      } catch (error) {
        debugPrint('github background poll task failed: $error');
      }
    }
    return true;
  });
}

/// The production background poll: the same auth client, query-client
/// factory shape, file seen-set and channel as the foreground path,
/// constructed directly (no Riverpod container reaches a background
/// isolate). Enabled kinds come from the persisted settings extras,
/// mirroring `githubEnabledKindsProvider` in the composition root.
Future<void> _runRealGithubBackgroundPoll() async {
  final secrets = SecretStore();
  final client = http.Client();
  final auth = GithubAuthClient(secretStore: secrets, client: client);
  final extras = (await SettingsStore().load()).settings.extras;
  await runGithubBackgroundPoll(
    auth: auth,
    makeQueryClient: () async {
      final outcome = await auth.ensureToken();
      final token = await secrets.readGithubPat() ?? '';
      final login = outcome.login ?? auth.login ?? '';
      return GithubQueryClient(
        client: client,
        tokenProvider: () => token,
        login: login,
      );
    },
    store: FileSeenSetStore(),
    enabledKinds: {
      if (extras.githubApprovalEnabled) GhEventKind.approval,
      if (extras.githubFailedCheckEnabled) GhEventKind.failedCheck,
      if (extras.githubCommentEnabled) GhEventKind.comment,
      if (extras.githubPostMergeFailureEnabled) GhEventKind.postMergeFailure,
    },
    poster: await _makeAndroidGithubPoster(),
    clock: DateTime.now,
  );
}

/// The Android banner poster for background GitHub events, through
/// `flutter_local_notifications`. Title/body mirror the foreground sink in
/// the composition root. The notification id derives from the event's
/// stable ID so a repeat post replaces itself instead of stacking.
Future<GithubBackgroundPoster> _makeAndroidGithubPoster() async {
  final plugin = FlutterLocalNotificationsPlugin();
  final android = plugin.resolvePlatformSpecificImplementation<
      AndroidFlutterLocalNotificationsPlugin>();
  if (android == null) return (_) async {};
  await android.initialize(
    settings: const AndroidInitializationSettings('@mipmap/ic_launcher'),
  );
  return (event) async {
    await android.show(
      id: event.id.hashCode & 0x7fffffff,
      title: event.title.isEmpty
          ? '${event.repo} #${event.number}'
          : event.title,
      body: '${event.repo} #${event.number} - '
          '${githubEventKindLabel(event.kind)}',
      notificationDetails: const AndroidNotificationDetails(
        'github_events',
        'GitHub events',
        channelDescription: 'New GitHub activity on your pull requests',
        importance: Importance.defaultImportance,
        priority: Priority.defaultPriority,
      ),
    );
  };
}
