import 'package:attention_copilot/app/composition_root.dart';
import 'package:attention_copilot/data/sources/eventkit_source.dart';
import 'package:attention_copilot/data/sources/source.dart';
import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/data/storage/settings_extras.dart';
import 'package:attention_copilot/data/storage/settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel(kEventKitMethodChannel);

  late ProviderContainer container;
  late MemorySettingsStore settingsStore;
  late String authorizationStatus;
  late String requestResult;
  late List<String> nativeCalls;

  ProviderContainer createContainer() => ProviderContainer(
        overrides: [
          settingsStoreProvider.overrideWithValue(settingsStore),
          secretStoreProvider.overrideWithValue(
            SecretStore(backend: MemorySecretBackend()),
          ),
        ],
      );

  void restart() {
    container.dispose();
    container = createContainer();
  }

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    authorizationStatus = 'notDetermined';
    requestResult = 'notDetermined';
    nativeCalls = <String>[];

    settingsStore = MemorySettingsStore();
    container = createContainer();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, (call) async {
          nativeCalls.add(call.method);
          switch (call.method) {
            case 'authorizationStatus':
              return authorizationStatus;
            case 'requestFullAccess':
              authorizationStatus = requestResult;
              return requestResult;
            case 'openSystemSettings':
              return null;
            default:
              throw UnsupportedError(
                'Unexpected EventKit call: ${call.method}',
              );
          }
        });
  });

  tearDown(() {
    container.dispose();
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, null);
  });

  test(
    'enabling requests full access and enables the registry on grant',
    () async {
      requestResult = 'fullAccess';
      final controller = container.read(onboardingControllerProvider.notifier);

      expect(await controller.enableMacCalendars(), isTrue);

      expect(nativeCalls, ['authorizationStatus', 'requestFullAccess']);
      expect(
        (await container.read(settingsExtrasProvider.future))
          .macCalendarsEnabled,
        isTrue,
      );
      expect(container.read(registryRevisionProvider), 1);
      final registry = await container.read(registryProvider.future);
      expect(registry.isEnabled('eventkit'), isTrue);
    },
  );

  test('a granted calendar source stays enabled and authorized after restart',
      () async {
    requestResult = 'fullAccess';
    final controller = container.read(onboardingControllerProvider.notifier);
    expect(await controller.enableMacCalendars(), isTrue);

    restart();

    expect(
      (await container.read(settingsExtrasProvider.future))
          .macCalendarsEnabled,
      isTrue,
    );
    final registry = await container.read(registryProvider.future);
    expect(registry.isEnabled('eventkit'), isTrue);
    expect(
      await container.read(eventKitPermissionPostureProvider.future),
      isNull,
    );
  });

  test('denial reverts the toggle and exposes the denied posture', () async {
    requestResult = 'denied';
    final controller = container.read(onboardingControllerProvider.notifier);

    expect(await controller.enableMacCalendars(), isFalse);

    expect(
      (await container.read(settingsExtrasProvider.future))
          .macCalendarsEnabled,
      isFalse,
    );
    expect(container.read(registryRevisionProvider), 1);
    expect(
      await container.read(eventKitPermissionPostureProvider.future),
      SourcePermissionPosture.denied,
    );
  });

  test('a denied attempt persists disabled over a previous enabled value',
      () async {
    settingsStore = MemorySettingsStore(AppSettings.defaults().copyWith(
      extras: const SettingsExtras(macCalendarsEnabled: true),
    ));
    restart();
    requestResult = 'denied';
    final controller = container.read(onboardingControllerProvider.notifier);

    expect(await controller.enableMacCalendars(), isFalse);
    restart();

    expect(
      (await container.read(settingsExtrasProvider.future))
          .macCalendarsEnabled,
      isFalse,
    );
    final registry = await container.read(registryProvider.future);
    expect(registry.isEnabled('eventkit'), isFalse);
  });

  test('an unchanged notDetermined result remains a non-grant', () async {
    requestResult = 'notDetermined';
    final controller = container.read(onboardingControllerProvider.notifier);

    expect(await controller.enableMacCalendars(), isFalse);

    expect(
      (await container.read(settingsExtrasProvider.future))
          .macCalendarsEnabled,
      isFalse,
    );
    expect(container.read(registryRevisionProvider), 1);
    expect(
      await container.read(eventKitPermissionPostureProvider.future),
      SourcePermissionPosture.notDetermined,
    );
  });

  test('the posture is null when EventKit is absent', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;

    expect(
      await container.read(eventKitPermissionPostureProvider.future),
      isNull,
    );
    expect(nativeCalls, isEmpty);
  });

  test(
    'resume re-probes and enables a source granted in System Settings',
    () async {
      authorizationStatus = 'denied';
      expect(
        await container.read(eventKitPermissionPostureProvider.future),
        SourcePermissionPosture.denied,
      );
      final controller = container.read(onboardingControllerProvider.notifier);

      authorizationStatus = 'fullAccess';
      await controller.refreshEventKitPermission();

      expect(
        (await container.read(settingsExtrasProvider.future))
          .macCalendarsEnabled,
        isTrue,
      );
      final registry = await container.read(registryProvider.future);
      expect(registry.isEnabled('eventkit'), isTrue);
      expect(
        await container.read(eventKitPermissionPostureProvider.future),
        isNull,
      );
    },
  );

  testWidgets('a Settings denial reverts and opens Calendar privacy settings', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 3400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    requestResult = 'denied';

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: SettingsRoute()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('settings.macCalendars')));
    await tester.pumpAndSettle();

    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(SnackBarAction), findsOneWidget);
    expect(find.text('Open Settings'), findsOneWidget);
    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const Key('settings.macCalendars')),
          )
          .value,
      isFalse,
    );

    await tester.tap(find.text('Open Settings'));
    await tester.pumpAndSettle();
    expect(
      nativeCalls.where((call) => call == 'openSystemSettings'),
      hasLength(1),
    );
    debugDefaultTargetPlatformOverride = null;
  });
}
