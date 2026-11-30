import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  /// Height of the app's own title bar (titleBarHeight in desktop_chrome.dart).
  private let titleBarHeight: CGFloat = 40
  /// Left inset of the close button.
  private let trafficLightX: CGFloat = 14

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // The app's choice of full screen (app_state.dart, nativeFullScreen).
    let channel = FlutterMethodChannel(
      name: "remote_cl/window", binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "setNativeFullScreen":
        let native = (call.arguments as? Bool) ?? false
        if native != self.nativeFullScreen {
          // Leave the one in use before the other takes over.
          if self.simpleFullScreen { self.toggleSimpleFullScreen() }
          if self.styleMask.contains(.fullScreen) { self.toggleNativeFullScreen() }
          self.nativeFullScreen = native
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()

    // AppKit puts the traffic lights back at their default spot after
    // these, so move them again each time.
    let center = NotificationCenter.default
    for name in [
      NSWindow.didResizeNotification,
      NSWindow.didEndLiveResizeNotification,
      NSWindow.didExitFullScreenNotification,
      NSWindow.didBecomeKeyNotification,
      NSWindow.didResignKeyNotification,
      NSWindow.didChangeScreenNotification,
    ] {
      center.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
        self?.placeTrafficLights()
      }
    }
    DispatchQueue.main.async { [weak self] in self?.placeTrafficLights() }
  }

  /// macOS's own full screen (a Space of its own) rather than the window
  /// filling the screen. On a ProMotion display macOS hands an app in its
  /// own full screen far fewer refreshes than it can draw (frames cost a
  /// few ms, the rate drops to 30-40), so by default the window fills the
  /// screen instead, as iTerm2 does with native full screen off.
  var nativeFullScreen = false

  /// Filling the screen, and the frame to go back to.
  private(set) var simpleFullScreen = false
  private var frameBeforeFullScreen: NSRect?

  override func toggleFullScreen(_ sender: Any?) {
    if nativeFullScreen || styleMask.contains(.fullScreen) {
      super.toggleFullScreen(sender)
    } else {
      toggleSimpleFullScreen()
    }
  }

  private func toggleNativeFullScreen() { super.toggleFullScreen(nil) }

  func toggleSimpleFullScreen() {
    if simpleFullScreen {
      simpleFullScreen = false
      NSApp.presentationOptions = []
      if let frame = frameBeforeFullScreen { setFrame(frame, display: true, animate: false) }
      frameBeforeFullScreen = nil
    } else {
      guard let screen = self.screen ?? NSScreen.main else { return }
      frameBeforeFullScreen = frame
      simpleFullScreen = true
      // The menu bar and Dock come back when the pointer goes to them.
      NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
      setFrame(screen.frame, display: true, animate: false)
    }
    placeTrafficLights()
  }

  /// Filling the screen means covering the menu bar's strip too, which
  /// AppKit would otherwise keep a window out of.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    if simpleFullScreen { return frameRect }
    return super.constrainFrameRect(frameRect, to: screen)
  }

  override func layoutIfNeeded() {
    super.layoutIfNeeded()
    // Runs on every layout pass; placeTrafficLights only touches frames
    // that are off, so it does not make more layout (and redraws of the
    // title bar under the Flutter view) out of none.
    placeTrafficLights()
  }

  /// Centers the traffic lights vertically in the app's title bar, which is
  /// taller than the standard one they are laid out for.
  private func placeTrafficLights() {
    if styleMask.contains(.fullScreen) { return }
    guard
      let close = standardWindowButton(.closeButton),
      let mini = standardWindowButton(.miniaturizeButton),
      let zoom = standardWindowButton(.zoomButton),
      let container = close.superview?.superview
    else { return }

    // Grow the titlebar container to the app's bar so the buttons are not
    // clipped, keeping it pinned to the top of the window.
    var frame = container.frame
    let top = self.frame.height - titleBarHeight
    if frame.height != titleBarHeight || frame.origin.y != top {
      frame.size.height = titleBarHeight
      frame.origin.y = top
      container.frame = frame
    }
    if let bar = close.superview,
      bar.frame.height != titleBarHeight || bar.frame.width != container.frame.width
    {
      bar.frame = NSRect(x: 0, y: 0, width: container.frame.width, height: titleBarHeight)
    }

    let spacing = mini.frame.minX - close.frame.minX
    let gap = spacing > 0 ? spacing : 20
    let y = (titleBarHeight - close.frame.height) / 2
    for (i, button) in [close, mini, zoom].enumerated() {
      let origin = NSPoint(x: trafficLightX + CGFloat(i) * gap, y: y)
      if button.frame.origin != origin {
        button.setFrameOrigin(origin)
      }
    }
  }
}
