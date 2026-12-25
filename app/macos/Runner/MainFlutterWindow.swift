import Cocoa
import FlutterMacOS

// The main window. Closing it only hides it: the app stays in the menu bar
// (tray icon). The Dart side drives it through the "verroudns/window"
// channel: show, hide, quit.
class MainFlutterWindow: NSWindow, NSWindowDelegate {
  override func awakeFromNib() {
    // Pass the command line (e.g. --hidden at login) to Dart's main().
    let project = FlutterDartProject()
    project.dartEntrypointArguments = Array(CommandLine.arguments.dropFirst())
    let flutterViewController = FlutterViewController(project: project)
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    // Every dialog fits in it.
    self.contentMinSize = NSSize(width: 640, height: 480)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "verroudns/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "show":
        self.showAndFocus()
        result(nil)
      case "hide":
        self.orderOut(nil)
        result(nil)
      case "quit":
        result(nil)
        NSApp.terminate(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.delegate = self

    // Finder or Cmd-Tab: activating the app shows the window. A click on
    // the Dock icon while the app is already active does not activate it:
    // AppDelegate.applicationShouldHandleReopen covers that case.
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.makeKeyAndOrderFront(nil)
    }

    super.awakeFromNib()
  }

  private func showAndFocus() {
    NSApp.activate(ignoringOtherApps: true)
    self.makeKeyAndOrderFront(nil)
  }

  // The close button (and Cmd-W) hides the window instead of closing it.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    self.orderOut(nil)
    return false
  }
}
