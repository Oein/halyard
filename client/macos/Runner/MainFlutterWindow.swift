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
