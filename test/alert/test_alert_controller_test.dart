/// TestAlertController tests: the test alert rings INSTANTLY through the
/// real alert surface — no delay, no engine planning, no presence deferral,
/// and nothing an agenda re-plan can retire — and every attempt returns a
/// typed outcome so the caller can tell the user exactly what happened.
library;

import 'package:attention_copilot/alert/alert_operation_report.dart';
import 'package:attention_copilot/alert/alert_surface.dart';
import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/domain/alert_engine.dart';
import 'package:attention_copilot/domain/alert_policy.dart';
import 'package:attention_copilot/domain/models/event_occurrence.dart';
import 'package:attention_copilot/presence/presence_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tzdata;

import '../app/test_fakes.dart';
import 'alert_surface_test.dart' show FakeAlertPlatformDriver;

/// A surface double whose [ring] throws synchronously, simulating a driver
/// that rejects the ring outright.
class _ThrowingSurface implements AlertSurfacePort {
  @override
  void ring(
    AlertTrigger trigger, {
    required List<AcknowledgementAction> actions,
  }) {
    throw StateError('driver exploded');
  }

  @override
  void escalate(String alarmId, EscalationStep step) {}

  @override
  void stop(String alarmId) {}
}

/// Builds a container wired like the desktop branch of the composition
/// root: a real [DesktopAlertSurface] over [driver], its onRing/onStop
/// callbacks driving [ringingAlarmProvider].
ProviderContainer buildContainer({
  required AlertSurfacePort Function(Ref ref) surface,
  PresenceService? presence,
  AlertEngine? engine,
}) {
  final container = ProviderContainer(
    overrides: [
      clockProvider.overrideWithValue(() => fixedNow),
      alertSurfaceProvider.overrideWith(surface),
      if (presence != null) presenceServiceProvider.overrideWithValue(presence),
      if (engine != null) alertEngineProvider.overrideWith((ref) async => engine),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

/// The desktop surface wiring, shared by the tests that need the
/// ringing-state chain.
AlertSurfacePort desktopSurface(Ref ref, FakeAlertPlatformDriver driver) =>
    DesktopAlertSurface(
      driver: driver,
      onRing: (alarm) => ref.read(ringingAlarmProvider.notifier).set(alarm),
      onStop: (alarmId) =>
          ref.read(ringingAlarmProvider.notifier).clearIf(alarmId),
    );

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
  });

  test(
    'fire rings the surface exactly once with the synthetic zero-lead urgent '
    'trigger and never touches the engine',
    () async {
      final scheduler = RecordingSchedulerPort();
      final persistence = MemoryEnginePersistence();
      final surface = FakeAlertSurface();
      final engine = await AlertEngine.restore(
        scheduler: scheduler,
        surface: surface,
        persistence: persistence,
        presence: EnginePresence.active,
      );
      final container = buildContainer(
        surface: (ref) => surface,
        engine: engine,
      );

      final outcome =
          await container.read(testAlertControllerProvider.notifier).fire();

      expect(outcome, isA<TestAlertFired>());
      expect(surface.rung, hasLength(1));
      final trigger = surface.rung.single;
      expect(trigger.alarmId, TestAlertController.testAlertAlarmId);
      expect(trigger.occurrenceId, TestAlertController.testAlertAlarmId);
      expect(trigger.lead.before, Duration.zero);
      expect(trigger.lead.profile.accent, 'red',
          reason: 'the test alert uses the urgent profile');

      // The engine was never planned or ticked: no pending trigger, no armed
      // scheduler entry, no persisted record.
      expect(engine.pendingTriggers, isEmpty);
      expect(scheduler.scheduled, isEmpty);
      expect(persistence.records, isEmpty);
    },
  );

  test('fire rings even while the presence reports locked and away',
      () async {
    final surface = FakeAlertSurface();
    final presence = FakePresenceService();
    presence.emitSample(locked: true, idleFor: const Duration(minutes: 10));
    final container = buildContainer(
      surface: (ref) => surface,
      presence: presence,
    );

    final outcome =
        await container.read(testAlertControllerProvider.notifier).fire();

    expect(outcome, isA<TestAlertFired>());
    expect(surface.rung, hasLength(1),
        reason: 'the test alert bypasses presence deferral entirely');
  });

  test('a surface that throws synchronously yields a failure with the reason',
      () async {
    final container = buildContainer(surface: (ref) => _ThrowingSurface());

    final outcome =
        await container.read(testAlertControllerProvider.notifier).fire();

    expect(outcome, isA<TestAlertFailure>());
    expect((outcome as TestAlertFailure).reason, contains('driver exploded'));
  });

  test(
    'a second fire without acknowledgement reports already-ringing and rings '
    'only once',
    () async {
      final driver = FakeAlertPlatformDriver();
      final container = buildContainer(
        surface: (ref) => desktopSurface(ref, driver),
      );
      final controller = container.read(testAlertControllerProvider.notifier);

      final first = await controller.fire();
      expect(first, isA<TestAlertFired>());
      expect(container.read(ringingAlarmProvider), isNotNull);

      final second = await controller.fire();
      expect(second, isA<TestAlertFailure>());
      expect((second as TestAlertFailure).reason, contains('already ringing'));
      expect(driver.played, hasLength(1),
          reason: 'the surface rang exactly once');
    },
  );

  test('the ringing test alert survives an agenda re-plan', () async {
    final driver = FakeAlertPlatformDriver();
    final harness = SmokeHarness(
      anySourceConfigured: true,
      surfaceOverride: (ref) => DesktopAlertSurface(
        driver: driver,
        occurrences: () =>
            ref.read(agendaStateProvider).value?.occurrences ??
            const <EventOccurrence>[],
        onRing: (alarm) => ref.read(ringingAlarmProvider.notifier).set(alarm),
        onStop: (alarmId) =>
            ref.read(ringingAlarmProvider.notifier).clearIf(alarmId),
      ),
    );
    final container = ProviderContainer(overrides: harness.overrides);
    addTearDown(container.dispose);
    await container.read(agendaStateProvider.future);

    final outcome =
        await container.read(testAlertControllerProvider.notifier).fire();
    expect(outcome, isA<TestAlertFired>());
    expect(container.read(ringingAlarmProvider), isNotNull);

    // A full agenda refresh re-plans the engine; the test alert is not the
    // engine's, so nothing retires it.
    await container.read(agendaStateProvider.notifier).refreshNow();

    expect(container.read(ringingAlarmProvider), isNotNull,
        reason: 'an agenda re-plan must never retire the ringing test alert');
    expect(driver.played, hasLength(1));
  });

  test('LoggingAlertFailureReporter notifies listeners on report', () {
    final reporter = LoggingAlertFailureReporter();
    var notifications = 0;
    reporter.addListener(() => notifications++);

    reporter.report(
      const AlertOperationFailure(
        reason: AlarmFailureReason.audioUnavailable,
        alarmId: 'a1',
        message: 'audio start failed',
      ),
    );

    expect(notifications, 1);
    expect(reporter.failures, hasLength(1));
  });
}
