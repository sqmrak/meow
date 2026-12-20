import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var savedWindow: (frame: NSRect, style: NSWindow.StyleMask)?

  override var canBecomeKey: Bool { true }

  private func compact(_ aspect: CGFloat) {
    guard !styleMask.contains(.fullScreen), let area = screen?.visibleFrame else { return }
    if savedWindow == nil {
      savedWindow = (frame, styleMask)
      styleMask = .borderless
    }
    let height = 0.85 * min(area.height, area.width / aspect)
    let width = height * aspect
    setFrame(NSRect(x: area.midX - width / 2, y: area.midY - height / 2,
                    width: width, height: height), display: true)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    let channel = FlutterMethodChannel(name: "dev.brighton.app/window",
                                       binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return result(nil) }
      switch call.method {
      case "compact":
        if let aspect = call.arguments as? Double { self.compact(CGFloat(aspect)) }
      case "restore":
        if let saved = self.savedWindow {
          self.styleMask = saved.style
          self.setFrame(saved.frame, display: true)
          self.savedWindow = nil
        }
      case "move":
        if let event = NSApp.currentEvent { self.performDrag(with: event) }
      default:
        return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
