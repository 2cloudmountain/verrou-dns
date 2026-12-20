import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // The window only hides: the app lives on in the menu bar (tray icon) and
  // quits from its menu or with Cmd-Q.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  // A click on the Dock icon while the window is hidden shows it again.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      mainFlutterWindow?.makeKeyAndOrderFront(nil)
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
