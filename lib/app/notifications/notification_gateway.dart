/// The macOS notification seam: permission posture, the deferred in-context
/// permission request, immediate banners and the System Settings opener —
/// everything the app needs from `flutter_local_notifications` and the
/// `attention_copilot/notifications` native bridge, behind one mockable
/// interface so tests never touch a plugin or a channel.
///
/// Why the native bridge exists: the 22.3.1 macOS plugin's `checkPermissions`
/// maps only `.authorized` to `isEnabled`
/// (`FlutterLocalNotificationsPlugin.swift` in the package), so Dart cannot
/// distinguish "never asked" (`notDetermined`) from "denied" — the Settings
/// row needs exactly that distinction. The bridge reports the raw
/// `UNAuthorizationStatus` and opens the app's notification settings pane.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// The app's notification permission posture on macOS.
enum NotificationPermission {
  /// The OS prompt has never been shown (or its answer never recorded).
  notDetermined,

  /// Banners may be posted (authorized or provisional).
  granted,

  /// The user declined; only System Settings can re-enable.
  denied,

  /// The posture could not be determined (missing bridge, plugin failure).
  unknown,
}

/// The typed result of a [NotificationGateway.requestPermission] call — a
/// request never throws and never leaves the caller guessing.
sealed class NotificationRequestOutcome {
  const NotificationRequestOutcome();
}

/// The permission is (now) granted.
final class NotificationPermissionGranted extends NotificationRequestOutcome {
  const NotificationPermissionGranted();
}

/// The permission is denied; route the user to System Settings.
final class NotificationPermissionDenied extends NotificationRequestOutcome {
  const NotificationPermissionDenied();
}

/// The request itself failed (plugin error, unknown posture); [reason] is
/// shown to the user.
final class NotificationPermissionRequestFailed
    extends NotificationRequestOutcome {
  const NotificationPermissionRequestFailed(this.reason);

  /// Why the request could not complete.
  final String reason;
}

/// The notification operations the app depends on.
abstract class NotificationGateway {
  /// Probes the current posture passively; never shows the OS prompt.
  Future<NotificationPermission> checkPermission();

  /// Requests the permission in context. The OS prompt is shown only when
  /// the posture is [NotificationPermission.notDetermined]; an already
  /// granted/denied posture is reported without prompting.
  Future<NotificationRequestOutcome> requestPermission();

  /// Posts one immediate banner (no scheduling, no repeats).
  Future<void> showTestNotification({
    required String title,
    required String body,
  });

  /// Opens the app's notification pane in System Settings.
  Future<void> openSettings();
}

/// The production [NotificationGateway] for macOS: immediate notifications
/// through `flutter_local_notifications` 22.3.1, posture + settings opener
/// through the `attention_copilot/notifications` native bridge.
class MacOSNotificationGateway implements NotificationGateway {
  MacOSNotificationGateway({
    this._plugin,
    MethodChannel? settingsChannel,
  }) : _settingsChannel =
            settingsChannel ?? const MethodChannel(settingsChannelName);

  /// The native bridge channel (`NotificationSettingsPlugin.swift`).
  static const String settingsChannelName = 'attention_copilot/notifications';

  /// The fixed id of the immediate test banner.
  static const int _testNotificationId = 1;

  MacOSFlutterLocalNotificationsPlugin? _plugin;
  final MethodChannel _settingsChannel;
  bool _initialized = false;

  MacOSFlutterLocalNotificationsPlugin? get _resolvedPlugin => _plugin ??=
      FlutterLocalNotificationsPlugin()
          .resolvePlatformSpecificImplementation<
              MacOSFlutterLocalNotificationsPlugin>();

  @override
  Future<NotificationPermission> checkPermission() async {
    try {
      final status =
          await _settingsChannel.invokeMethod<String>('authorizationStatus');
      return switch (status) {
        'notDetermined' => NotificationPermission.notDetermined,
        'authorized' || 'provisional' => NotificationPermission.granted,
        'denied' => NotificationPermission.denied,
        _ => NotificationPermission.unknown,
      };
    } on MissingPluginException {
      return _checkPermissionViaPlugin();
    } on PlatformException catch (error) {
      debugPrint('notification permission probe failed: $error');
      return NotificationPermission.unknown;
    }
  }

  /// Fallback for builds without the native bridge: the plugin's
  /// `checkPermissions` maps only `.authorized` to `isEnabled`, so a
  /// non-grant can only be reported as [NotificationPermission.unknown] —
  /// never as denied.
  Future<NotificationPermission> _checkPermissionViaPlugin() async {
    final plugin = _resolvedPlugin;
    if (plugin == null) {
      return NotificationPermission.unknown;
    }
    try {
      final options = await plugin.checkPermissions();
      if (options == null) {
        return NotificationPermission.unknown;
      }
      return options.isEnabled || options.isProvisionalEnabled
          ? NotificationPermission.granted
          : NotificationPermission.unknown;
    } on PlatformException catch (error) {
      debugPrint('notification permission probe failed: $error');
      return NotificationPermission.unknown;
    }
  }

  @override
  Future<NotificationRequestOutcome> requestPermission() async {
    final current = await checkPermission();
    switch (current) {
      case NotificationPermission.granted:
        return const NotificationPermissionGranted();
      case NotificationPermission.denied:
        return const NotificationPermissionDenied();
      case NotificationPermission.unknown:
        return const NotificationPermissionRequestFailed(
          'the permission state could not be determined',
        );
      case NotificationPermission.notDetermined:
        break;
    }
    final plugin = _resolvedPlugin;
    if (plugin == null) {
      return const NotificationPermissionRequestFailed(
        'the notification plugin is unavailable',
      );
    }
    try {
      await _ensureInitialized(plugin);
      final granted = await plugin.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted == true
          ? const NotificationPermissionGranted()
          : const NotificationPermissionDenied();
    } on PlatformException catch (error) {
      return NotificationPermissionRequestFailed('$error');
    }
  }

  @override
  Future<void> showTestNotification({
    required String title,
    required String body,
  }) async {
    final plugin = _resolvedPlugin;
    if (plugin == null) {
      throw StateError('the notification plugin is unavailable');
    }
    await _ensureInitialized(plugin);
    await plugin.show(
      id: _testNotificationId,
      title: title,
      body: body,
      notificationDetails: const DarwinNotificationDetails(
        presentAlert: true,
        presentSound: true,
        presentBanner: true,
        presentList: true,
      ),
    );
  }

  @override
  Future<void> openSettings() async {
    try {
      await _settingsChannel.invokeMethod<void>('openNotificationSettings');
    } on MissingPluginException {
      // Builds without the native bridge have nothing to open.
      debugPrint('notification settings bridge is unavailable');
    } on PlatformException catch (error) {
      debugPrint('open notification settings failed: $error');
    }
  }

  /// Initialises the plugin once, with every `request*Permission` flag off:
  /// initialisation must never trigger the OS prompt — the prompt belongs to
  /// [requestPermission], in context.
  Future<void> _ensureInitialized(
    MacOSFlutterLocalNotificationsPlugin plugin,
  ) async {
    if (_initialized) {
      return;
    }
    await plugin.initialize(
      settings: const DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    );
    _initialized = true;
  }
}
