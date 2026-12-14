import Cocoa
import FlutterMacOS
import UserNotifications

/// Native notification-settings bridge for macOS.
///
/// flutter_local_notifications 22.3.1 ships an `openAppNotificationSettings`
/// method, but its `checkPermissions` maps only `.authorized` to `isEnabled`,
/// so the Dart side cannot distinguish "never asked" (`.notDetermined`) from
/// "denied" — the Settings row needs exactly that distinction. This bridge
/// reports the raw `UNAuthorizationStatus` and opens the app's notification
/// pane; banners and the permission prompt itself stay with the
/// flutter_local_notifications plugin.
///
/// Method channel (`attention_copilot/notifications`):
///  * `authorizationStatus` -> String: `notDetermined`, `authorized`,
///    `provisional`, `denied` or `unknown`.
///  * `openNotificationSettings` -> opens System Settings at the app's
///    notification pane, falling back to the general notifications pane.
class NotificationSettingsPlugin: NSObject {
  static let methodChannelName = "attention_copilot/notifications"

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = NotificationSettingsPlugin()
    let channel = FlutterMethodChannel(
      name: methodChannelName, binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "authorizationStatus":
        instance.authorizationStatus(result: result)
      case "openNotificationSettings":
        instance.openNotificationSettings(result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func authorizationStatus(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let status: String
      switch settings.authorizationStatus {
      case .notDetermined:
        status = "notDetermined"
      case .authorized:
        status = "authorized"
      case .provisional:
        status = "provisional"
      case .denied:
        status = "denied"
      default:
        status = "unknown"
      }
      // The completion handler runs on a background queue; FlutterResult
      // must be answered on the main thread.
      DispatchQueue.main.async {
        result(status)
      }
    }
  }

  private func openNotificationSettings(result: @escaping FlutterResult) {
    if let bundleId = Bundle.main.bundleIdentifier,
      let appPane = URL(
        string:
          "x-apple.systempreferences:com.apple.preference.notifications?id=\(bundleId)"
      ),
      NSWorkspace.shared.open(appPane)
    {
      result(nil)
      return
    }
    if let generalPane = URL(
      string: "x-apple.systempreferences:com.apple.preference.notifications"
    ) {
      NSWorkspace.shared.open(generalPane)
    }
    result(nil)
  }
}
