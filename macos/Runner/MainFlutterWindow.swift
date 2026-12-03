import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    PresencePlugin.register(
      with: flutterViewController.registrar(forPlugin: "PresencePlugin"))

    EventKitPlugin.register(
      with: flutterViewController.registrar(forPlugin: "EventKitPlugin"))

    NotificationSettingsPlugin.register(
      with: flutterViewController.registrar(forPlugin: "NotificationSettingsPlugin"))

    super.awakeFromNib()
  }
}
