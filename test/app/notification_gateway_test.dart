/// Notification gateway tests: the macOS notification permission flow behind
/// the [NotificationGateway] seam. The flutter_local_notifications plugin is
/// faked in memory and the native settings bridge is mocked through the real
/// method channel, so every test asserts Dart-side decisions only.
library;

import 'package:attention_copilot/app/notifications/notification_gateway.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

/// In-memory stand-in for the macOS flutter_local_notifications
/// implementation: records calls and reports a scripted permission result.
class FakeMacOSNotificationsPlugin
    implements MacOSFlutterLocalNotificationsPlugin {
  /// The result `requestPermissions` returns (the OS prompt's outcome).
  bool requestResult = true;

  /// When true, `requestPermissions` throws instead of answering.
  bool throwOnRequest = false;

  /// The options `checkPermissions` reports (the plugin's coarse probe).
  NotificationsEnabledOptions? enabledOptions;

  DarwinInitializationSettings? initializationSettings;
  int initializeCalls = 0;
  int requestCalls = 0;

  /// Every immediate banner the plugin was asked to show, in order.
  final List<
      ({
        int id,
        String? title,
        String? body,
        DarwinNotificationDetails? details,
      })> shown = [];

  @override
  Future<bool?> initialize({
    required DarwinInitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
  }) async {
    initializeCalls++;
    initializationSettings = settings;
    return true;
  }

  @override
  Future<bool?> requestPermissions({
    bool sound = false,
    bool alert = false,
    bool badge = false,
    bool provisional = false,
    bool critical = false,
    bool providesAppNotificationSettings = false,
  }) async {
    requestCalls++;
    if (throwOnRequest) {
      throw PlatformException(code: 'request-failed', message: 'prompt boom');
    }
    return requestResult;
  }

  @override
  Future<NotificationsEnabledOptions?> checkPermissions() async =>
      enabledOptions;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    DarwinNotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shown.add((id: id, title: title, body: body, details: notificationDetails));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(MacOSNotificationGateway.settingsChannelName);

  late FakeMacOSNotificationsPlugin plugin;
  late String nativeStatus;
  late List<String> nativeCalls;
  late MacOSNotificationGateway gateway;

  void mockNativeChannel() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call.method);
      switch (call.method) {
        case 'authorizationStatus':
          return nativeStatus;
        case 'openNotificationSettings':
          return null;
        default:
          throw UnsupportedError(
            'Unexpected notification-settings call: ${call.method}',
          );
      }
    });
  }

  setUp(() {
    plugin = FakeMacOSNotificationsPlugin();
    nativeStatus = 'notDetermined';
    nativeCalls = <String>[];
    gateway = MacOSNotificationGateway(plugin: plugin);
    mockNativeChannel();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('checkPermission', () {
    test('maps the native authorization status', () async {
      final expectations = {
        'notDetermined': NotificationPermission.notDetermined,
        'authorized': NotificationPermission.granted,
        'provisional': NotificationPermission.granted,
        'denied': NotificationPermission.denied,
        'something-new': NotificationPermission.unknown,
      };
      for (final entry in expectations.entries) {
        nativeStatus = entry.key;
        expect(
          await gateway.checkPermission(),
          entry.value,
          reason: 'native status ${entry.key}',
        );
      }
    });

    test('falls back to the plugin probe when the native bridge is missing',
        () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      plugin.enabledOptions = const NotificationsEnabledOptions(
        isEnabled: true,
        isSoundEnabled: true,
        isAlertEnabled: true,
        isBadgeEnabled: true,
        isProvisionalEnabled: false,
        isCriticalEnabled: false,
        isProvidesAppNotificationSettingsEnabled: false,
      );

      expect(await gateway.checkPermission(), NotificationPermission.granted);
    });

    test(
      'the plugin fallback reports a non-grant as unknown, never as denied '
      '(the plugin cannot distinguish notDetermined from denied)',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        plugin.enabledOptions = const NotificationsEnabledOptions(
          isEnabled: false,
          isSoundEnabled: false,
          isAlertEnabled: false,
          isBadgeEnabled: false,
          isProvisionalEnabled: false,
          isCriticalEnabled: false,
          isProvidesAppNotificationSettingsEnabled: false,
        );

        expect(
          await gateway.checkPermission(),
          NotificationPermission.unknown,
        );
      },
    );
  });

  group('requestPermission', () {
    test('prompts only when notDetermined and maps the grant', () async {
      nativeStatus = 'notDetermined';
      plugin.requestResult = true;

      final outcome = await gateway.requestPermission();

      expect(outcome, isA<NotificationPermissionGranted>());
      expect(plugin.requestCalls, 1);
      expect(nativeCalls, ['authorizationStatus']);
      expect(
        plugin.initializationSettings?.requestAlertPermission,
        isFalse,
        reason: 'initialization must never trigger the OS prompt itself',
      );
      expect(plugin.initializationSettings?.requestBadgePermission, isFalse);
      expect(plugin.initializationSettings?.requestSoundPermission, isFalse);
    });

    test('a declined prompt maps to denied', () async {
      nativeStatus = 'notDetermined';
      plugin.requestResult = false;

      final outcome = await gateway.requestPermission();

      expect(outcome, isA<NotificationPermissionDenied>());
      expect(plugin.requestCalls, 1);
    });

    test('never prompts when already granted', () async {
      nativeStatus = 'authorized';

      final outcome = await gateway.requestPermission();

      expect(outcome, isA<NotificationPermissionGranted>());
      expect(plugin.requestCalls, 0);
    });

    test('never prompts when denied', () async {
      nativeStatus = 'denied';

      final outcome = await gateway.requestPermission();

      expect(outcome, isA<NotificationPermissionDenied>());
      expect(plugin.requestCalls, 0);
    });

    test('an unknown posture is a typed failure without prompting', () async {
      nativeStatus = 'something-new';

      final outcome = await gateway.requestPermission();

      expect(outcome, isA<NotificationPermissionRequestFailed>());
      expect(plugin.requestCalls, 0);
    });

    test('a plugin failure is a typed result, never an exception', () async {
      nativeStatus = 'notDetermined';
      plugin.throwOnRequest = true;

      final outcome = await gateway.requestPermission();

      expect(outcome, isA<NotificationPermissionRequestFailed>());
      expect(
        (outcome as NotificationPermissionRequestFailed).reason,
        contains('prompt boom'),
      );
    });
  });

  group('showTestNotification', () {
    test('initializes once with deferred permissions and shows immediately',
        () async {
      await gateway.showTestNotification(title: 'First', body: 'one');
      await gateway.showTestNotification(title: 'Second', body: 'two');

      expect(plugin.initializeCalls, 1);
      expect(plugin.initializationSettings?.requestAlertPermission, isFalse);
      expect(plugin.shown, hasLength(2));
      expect(plugin.shown.first.title, 'First');
      expect(plugin.shown.last.title, 'Second');
      final details = plugin.shown.first.details;
      expect(details?.presentAlert, isTrue);
      expect(details?.presentSound, isTrue);
      expect(details?.presentBanner, isTrue);
      expect(details?.presentList, isTrue);
    });
  });

  group('openSettings', () {
    test('invokes the native channel method exactly once', () async {
      await gateway.openSettings();

      expect(nativeCalls, ['openNotificationSettings']);
    });

    test('is a no-op when the native bridge is missing', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);

      await gateway.openSettings();
    });
  });
}
