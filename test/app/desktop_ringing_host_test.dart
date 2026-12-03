/// Desktop ringing host test: boots the fully composed app with a real
/// [DesktopAlertSurface] over a fake driver and asserts the desktop ringing
/// chain end to end:
///   * ring -> [ringingAlarmProvider] is set -> the main window shows
///     [RingingAlertView] instead of the agenda;
///   * acknowledgement -> engine.acknowledge -> surface.stop -> the provider
///     clears -> the agenda is visible again;
///   * the window is never closed to end the alert — its flags are restored.
library;

import 'package:attention_copilot/alert/alert_surface.dart';
import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/domain/models/event_occurrence.dart';
import 'package:attention_copilot/main.dart';
import 'package:attention_copilot/ui/agenda_screen.dart';
import 'package:attention_copilot/ui/ringing_alert_view.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tzdata;

import '../alert/alert_surface_test.dart' show FakeAlertPlatformDriver;
import 'test_fakes.dart';

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
  });

  testWidgets(
    'ring shows the ringing view; acknowledgement restores the agenda '
    'without closing the window',
    (tester) async {
      // The composed app gates the ringing host on [appIsDesktop]; widget
      // tests default to Android, so pin the platform to a desktop OS. The
      // framework requires the variable back to null before the body ends.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final driver = FakeAlertPlatformDriver();
        final harness = SmokeHarness(
          anySourceConfigured: true,
          surfaceOverride: (ref) => DesktopAlertSurface(
            driver: driver,
            occurrences: () =>
                ref.read(agendaStateProvider).value?.occurrences ??
                const <EventOccurrence>[],
            onRing: (alarm) =>
                ref.read(ringingAlarmProvider.notifier).set(alarm),
            onStop: (alarmId) =>
                ref.read(ringingAlarmProvider.notifier).clearIf(alarmId),
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: harness.overrides,
            child: const AttentionCopilotApp(),
          ),
        );
        await tester.pumpAndSettle();

        // The agenda is the home route and nothing is ringing.
        expect(find.byType(AgendaScreen), findsOneWidget);
        expect(find.byType(RingingAlertView), findsNothing);

        final container = ProviderScope.containerOf(
          tester.element(find.byType(AttentionCopilotApp)),
        );

        // Fire a real end-to-end test alert through the engine.
        await container.read(testAlertControllerProvider.notifier).fire();
        await tester.pump();

        // The main window shows the ringing view instead of the agenda.
        expect(find.byType(RingingAlertView), findsOneWidget);
        expect(find.byType(AgendaScreen), findsNothing);

        // Acknowledgement is the only way the alert ends.
        await tester.tap(find.byKey(RingingAlertView.dismissKey));
        await tester.pumpAndSettle();

        // The provider cleared, the view unmounted and the agenda is back.
        expect(find.byType(RingingAlertView), findsNothing);
        expect(find.byType(AgendaScreen), findsOneWidget);

        // The window was never closed to end the alert: the close lock was
        // freed, always-on-top and fullscreen dropped, and the window
        // re-shown and focused.
        final ops = driver.windowOps.map((op) => op.$2).toList();
        expect(ops, isNot(contains('close')));
        expect(
          ops,
          containsAllInOrder([
            'preventClose:false',
            'top:false',
            'fullscreen:false',
            'show',
            'focus',
          ]),
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
