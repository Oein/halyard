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
      case "titleBarDoubleClick":
        self.titleBarDoubleClick()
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
    // Hidden to the menu bar, the app leaves the Dock (an accessory app,
    // tray.dart). Shown again by any way at all (a notification, Finder,
    // the menu bar item), it comes back to the Dock with its menus: an
    // accessory app's window gets no menu bar and is left out of Cmd+Tab.
    center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: self, queue: .main) { _ in
      if NSApp.activationPolicy() != .regular {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
      }
    }
    DispatchQueue.main.async { [weak self] in self?.placeTrafficLights() }

    // Flutter builds the menu bar anew as the app's menus change: each
    // time, its full screen item gets fn F (the Globe key), macOS's own
    // shortcut for it, in place of ⌃⌘F.
    center.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { [weak self] _ in
      self?.scheduleMenuFix()
    }
    scheduleMenuFix()
  }

  private var menuFixPending = false

  private func scheduleMenuFix() {
    if menuFixPending { return }
    menuFixPending = true
    DispatchQueue.main.async { [weak self] in
      self?.menuFixPending = false
      if let menu = NSApp.mainMenu { Self.useGlobeF(in: menu) }
    }
  }

  /// Gives the full screen item in [menu] (and its submenus) fn F.
  private static func useGlobeF(in menu: NSMenu) {
    for item in menu.items {
      if item.action == #selector(NSWindow.toggleFullScreen(_:)),
        item.keyEquivalent != "f" || item.keyEquivalentModifierMask != [.function]
      {
        item.keyEquivalent = "f"
        item.keyEquivalentModifierMask = [.function]
      }
      if let sub = item.submenu { useGlobeF(in: sub) }
    }
  }

  /// fn F (Globe F) toggles full screen here too, whether or not the menu
  /// item took it first.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift, .function])
    if event.type == .keyDown, mods == [.function], event.charactersIgnoringModifiers?.lowercased() == "f" {
      toggleFullScreen(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  /// AppKit zooms the window for a double click anywhere in the title
  /// bar's strip, which here is the app's own bar: two quick presses of one
  /// of its buttons would resize the window. Such a click reaches the app as
  /// a single one (Flutter tells double clicks by itself), and the bar's
  /// empty part asks for the system's double-click action when it sees one
  /// (titleBarDoubleClick). The traffic lights keep theirs.
  override func sendEvent(_ event: NSEvent) {
    super.sendEvent(singleClickInTitleBar(event) ?? event)
  }

  private func singleClickInTitleBar(_ event: NSEvent) -> NSEvent? {
    guard event.type == .leftMouseDown || event.type == .leftMouseUp,
      event.clickCount > 1,
      !styleMask.contains(.fullScreen),
      event.locationInWindow.y >= frame.height - titleBarHeight
    else { return nil }
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      if let button = standardWindowButton(kind), let bar = button.superview,
        button.frame.contains(bar.convert(event.locationInWindow, from: nil))
      {
        return nil
      }
    }
    return NSEvent.mouseEvent(
      with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags,
      timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
      eventNumber: event.eventNumber, clickCount: 1, pressure: event.pressure)
  }

  /// A double click on the title bar's empty part does what System Settings
  /// says (Desktop & Dock, "Double-click a window's title bar to").
  private func titleBarDoubleClick() {
    if simpleFullScreen || styleMask.contains(.fullScreen) { return }
    let defaults = UserDefaults.standard
    var action = defaults.string(forKey: "AppleActionOnDoubleClick")
    if action == nil, defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") {
      action = "Minimize"
    }
    switch action ?? "Maximize" {
    case "None":
      break
    case "Minimize":
      miniaturize(nil)
    default:
      zoom(nil)
    }
  }

  /// macOS's own full screen (a Space of its own), the default. Off, the
  /// window fills the screen in its Space instead, as iTerm2 can: on a
  /// ProMotion display macOS hands an app in its own full screen far fewer
  /// refreshes than it can draw (frames cost a few ms, the rate drops to
  /// 30-40), which filling the screen avoids.
  var nativeFullScreen = true

  /// Filling the screen, and the frame to go back to.
  private(set) var simpleFullScreen = false
  private var frameBeforeFullScreen: NSRect?

  /// One press can reach toggleFullScreen twice (the menu's key equivalent
  /// and the window's own handling); the second within this is dropped,
  /// or it would leave full screen as soon as it entered.
  private var lastToggle = Date.distantPast

  override func toggleFullScreen(_ sender: Any?) {
    if nativeFullScreen || styleMask.contains(.fullScreen) {
      super.toggleFullScreen(sender)
      return
    }
    let now = Date()
    if now.timeIntervalSince(lastToggle) < 0.4 { return }
    lastToggle = now
    toggleSimpleFullScreen()
  }

  private func toggleNativeFullScreen() { super.toggleFullScreen(nil) }

  func toggleSimpleFullScreen() {
    if simpleFullScreen {
      simpleFullScreen = false
      NSApp.presentationOptions = []
      let back = frameBeforeFullScreen
      frameBeforeFullScreen = nil
      // Once the menu bar and Dock are back, so the frame is not kept out
      // of their strips half-way.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if let back {
          self.setFrame(back, display: true, animate: true)
        } else if let screen = self.screen ?? NSScreen.main {
          self.setFrame(screen.visibleFrame.insetBy(dx: 60, dy: 40), display: true, animate: true)
        }
        self.placeTrafficLights()
      }
    } else {
      guard let screen = self.screen ?? NSScreen.main else { return }
      frameBeforeFullScreen = frame
      simpleFullScreen = true
      // The menu bar and Dock come back when the pointer goes to them.
      NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
      setFrame(screen.frame, display: true, animate: false)
      placeTrafficLights()
    }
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
