/// Composition-root smoke test: boots the fully composed app with every
/// plugin/IO seam overridden by fakes and asserts the routing contract —
/// onboarding when no source is configured, the agenda when one is — and
/// that Settings and Diagnostics are reachable.
library;

import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/app/notifications/notification_gateway.dart';
import 'package:attention_copilot/diagnostics/diagnostics_view.dart';
import 'package:attention_copilot/main.dart';
import 'package:attention_copilot/ui/agenda_screen.dart';
import 'package:attention_copilot/ui/onboarding_wizard.dart';
import 'package:attention_copilot/ui/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tzdata;

import 'test_fakes.dart';

Future<void> pumpComposedApp(
  WidgetTester tester,
  SmokeHarness harness,
) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: harness.overrides,
      child: const AttentionCopilotApp(),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
  });

  test('settings extras load, save and reload through the provider graph',
      () async {
    final harness = SmokeHarness(anySourceConfigured: false);
    await harness.settingsStore.save(harness.settingsStore.current.copyWith(
      extras: const SettingsExtras(
        repeatIntervalSeconds: 60,
        volumeRampEnabled: false,
        maxAlertDurationMinutes: 10,
        quietWhenAwayMinutes: 2,
        alertWhileLockedOrAway: true,
        audioSourceId: 'chime',
        residentEnabled: true,
        autostartEnabled: true,
      ),
    ));
    var container = ProviderContainer(overrides: harness.overrides);
    addTearDown(() => container.dispose());

    final restored = await container.read(settingsExtrasProvider.future);
    expect(restored.repeatIntervalSeconds, 60);
    expect(restored.volumeRampEnabled, isFalse);
    expect(restored.maxAlertDurationMinutes, 10);
    expect(restored.quietWhenAwayMinutes, 2);
    expect(restored.alertWhileLockedOrAway, isTrue);
    expect(restored.audioSourceId, 'chime');
    expect(restored.residentEnabled, isTrue);
    expect(restored.autostartEnabled, isTrue);

    await container
        .read(settingsExtrasProvider.notifier)
        .save(restored.copyWith(audioSourceId: 'alarm', trayEnabled: false));
    expect(harness.settingsStore.current.extras.audioSourceId, 'alarm');
    expect(harness.settingsStore.current.extras.trayEnabled, isFalse);

    container.dispose();
    container = ProviderContainer(overrides: harness.overrides);
    final restarted = await container.read(settingsExtrasProvider.future);
    expect(restarted.audioSourceId, 'alarm');
    expect(restarted.trayEnabled, isFalse);
    expect(restarted.repeatIntervalSeconds, 60);
  });

  testWidgets(
    'boots to the agenda when a source is configured, plans the engine and '
    'navigates Settings -> Diagnostics',
    (tester) async {
      final harness = SmokeHarness(anySourceConfigured: true);
      await pumpComposedApp(tester, harness);

      // The home route is the agenda, rendering the fake source's meeting.
      expect(find.byType(AgendaScreen), findsOneWidget);
      expect(find.text('Smoke test meeting'), findsOneWidget);

      // The engine was restored and re-planned with the meeting's trigger.
      expect(harness.scheduler.scheduled, isNotEmpty);

      // Settings is reachable from the home route.
      await tester.tap(find.byKey(HomeHost.settingsButtonKey));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);

      // Diagnostics is reachable from Settings (the settings list builds
      // lazily, so scroll the tile into view first).
      final diagnosticsTile = find.byKey(const Key('settings.diagnostics'));
      await tester.scrollUntilVisible(
        diagnosticsTile,
        400,
        scrollable: find
            .descendant(
              of: find.byType(SettingsScreen),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(diagnosticsTile);
      await tester.pumpAndSettle();
      expect(find.byType(DiagnosticsView), findsOneWidget);
      expect(
        find.textContaining('Attention Copilot diagnostics'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'boots to the onboarding wizard when no source is configured, hides '
    'Settings until setup is skipped',
    (tester) async {
      final harness = SmokeHarness(anySourceConfigured: false);
      await pumpComposedApp(tester, harness);

      // The home route is the onboarding wizard.
      expect(find.byType(OnboardingWizard), findsOneWidget);
      expect(find.text('Choose your calendar sources'), findsOneWidget);

      // Nothing was scheduled for the engine (no occurrences, no triggers).
      expect(harness.scheduler.scheduled, isEmpty);

      // The floating Settings button is hidden during setup so it cannot
      // cover the wizard navigation.
      expect(find.byKey(HomeHost.settingsButtonKey), findsNothing);

      // Skipping on the finish step dismisses the wizard onto the agenda.
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byKey(const Key('wizard-next')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const Key('wizard-skip')));
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingWizard), findsNothing);

      // Settings is reachable from the agenda home.
      await tester.tap(find.byKey(HomeHost.settingsButtonKey));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
    },
  );

  test('a lifecycle resume re-probes the notification permission', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final harness = SmokeHarness(anySourceConfigured: false);
    final container = ProviderContainer(overrides: harness.overrides);
    addTearDown(container.dispose);
    final gateway = harness.notificationGateway;

    gateway.posture = NotificationPermission.notDetermined;
    expect(
      await container.read(notificationPermissionProvider.future),
      NotificationPermission.notDetermined,
    );
    final checksBefore = gateway.checkCalls;

    gateway.posture = NotificationPermission.granted;
    final controller = container.read(onboardingControllerProvider.notifier);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);

    expect(
      await container.read(notificationPermissionProvider.future),
      NotificationPermission.granted,
      reason: 'resume must re-check the permission state provider',
    );
    expect(gateway.checkCalls, greaterThan(checksBefore));
  });

  testWidgets(
    'Test Alert posts one immediate notification when permission is granted',
    (tester) async {
      final harness = SmokeHarness(anySourceConfigured: true);
      harness.notificationGateway.posture = NotificationPermission.granted;
      await pumpComposedApp(tester, harness);

      await tester.tap(find.byKey(HomeHost.settingsButtonKey));
      await tester.pumpAndSettle();
      final testAlertButton = find.byKey(const Key('settings.testAlert'));
      await tester.scrollUntilVisible(
        testAlertButton,
        400,
        scrollable: find
            .descendant(
              of: find.byType(SettingsScreen),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(testAlertButton);
      await tester.pumpAndSettle();

      expect(harness.surface.rung, hasLength(1),
          reason: 'the full-screen test alert rings');
      expect(harness.notificationGateway.shown, hasLength(1),
          reason: 'exactly one immediate notification is posted');
      expect(
        harness.notificationGateway.shown.single.title,
        'Attention Copilot',
      );
      expect(
        find.text('Test alert is ringing - acknowledge to stop'),
        findsOneWidget,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Test Alert with denied notifications warns with a Settings action and '
    'still rings the full-screen alert',
    (tester) async {
      final harness = SmokeHarness(anySourceConfigured: true);
      harness.notificationGateway.posture = NotificationPermission.denied;
      await pumpComposedApp(tester, harness);

      await tester.tap(find.byKey(HomeHost.settingsButtonKey));
      await tester.pumpAndSettle();
      final testAlertButton = find.byKey(const Key('settings.testAlert'));
      await tester.scrollUntilVisible(
        testAlertButton,
        400,
        scrollable: find
            .descendant(
              of: find.byType(SettingsScreen),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(testAlertButton);
      await tester.pumpAndSettle();

      expect(harness.surface.rung, hasLength(1),
          reason: 'a denial must never suppress the full-screen test alert');
      expect(harness.notificationGateway.shown, isEmpty);
      expect(find.byType(SnackBar), findsOneWidget);
      final openSettingsAction = find.descendant(
        of: find.byType(SnackBar),
        matching: find.text('Open Settings'),
      );
      expect(openSettingsAction, findsOneWidget);

      await tester.tap(openSettingsAction);
      await tester.pumpAndSettle();
      expect(harness.notificationGateway.openSettingsCalls, 1);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
