import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  // Results waiting for the APNs device token (see lib/platform/push.dart).
  private var tokenWaiters: [FlutterResult] = []
  private var pushChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RemoteClPush") else { return }
    let channel = FlutterMethodChannel(name: "remote_cl/push", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "register" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.registerForPush(result)
    }
    pushChannel = channel
    if let dropRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "RemoteClDrop") {
      DropBridge.shared.start(messenger: dropRegistrar.messenger())
    }
  }

  private func registerForPush(_ result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      DispatchQueue.main.async {
        guard granted else {
          result(nil)
          return
        }
        self.tokenWaiters.append(result)
        UIApplication.shared.registerForRemoteNotifications()
      }
    }
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    tokenWaiters.forEach { $0(token) }
    tokenWaiters.removeAll()
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    // Usually a build without the Push Notifications capability.
    tokenWaiters.forEach {
      $0(FlutterError(code: "register_failed", message: error.localizedDescription, details: nil))
    }
    tokenWaiters.removeAll()
  }
}

/// Drag and drop into the app (iPad, or iPhone between apps): photos and
/// files dropped on the app's view are copied to a temporary folder and
/// their paths sent to Dart over "remote_cl/drop" ("drop": [paths]);
/// "hover": true/false while something is dragged over it.
final class DropBridge: NSObject, UIDropInteractionDelegate {
  static let shared = DropBridge()
  private var channel: FlutterMethodChannel?
  private weak var view: UIView?

  func start(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "remote_cl/drop", binaryMessenger: messenger)
    attachWhenReady(tries: 40)
  }

  /// The Flutter view exists once a scene has a window: look for it a few
  /// times after the engine starts.
  private func attachWhenReady(tries: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      let windows = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap { $0.windows }
      if let root = windows.first(where: { $0.isKeyWindow })?.rootViewController ?? windows.first?.rootViewController {
        self.attach(to: root.view)
      } else if tries > 0 {
        self.attachWhenReady(tries: tries - 1)
      }
    }
  }

  private func attach(to view: UIView) {
    guard self.view !== view else { return }
    view.addInteraction(UIDropInteraction(delegate: self))
    self.view = view
  }

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    return session.hasItemsConforming(toTypeIdentifiers: ["public.item"])
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    return UIDropProposal(operation: .copy)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
    channel?.invokeMethod("hover", arguments: true)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
    channel?.invokeMethod("hover", arguments: false)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
    channel?.invokeMethod("hover", arguments: false)
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("drop-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let group = DispatchGroup()
    let lock = NSLock()
    var paths: [String] = []
    for (i, item) in session.items.enumerated() {
      let provider = item.itemProvider
      let types = provider.registeredTypeIdentifiers
      // A photo comes as HEIC and JPEG alike: JPEG is what others read.
      let preferred = ["public.png", "public.jpeg"].first(where: { types.contains($0) }) ?? types.first
      guard let type = preferred else { continue }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
        defer { group.leave() }
        guard let url = url else { return }
        var name = provider.suggestedName ?? "file-\(i + 1)"
        let ext = url.pathExtension
        if !ext.isEmpty && (name as NSString).pathExtension.isEmpty {
          name += "." + ext
        }
        name = name.replacingOccurrences(of: "/", with: "_")
        var dest = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) {
          dest = folder.appendingPathComponent("\(i + 1)-\(name)")
        }
        // The URL is only good until this returns: copy it now.
        if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
          lock.lock()
          paths.append(dest.path)
          lock.unlock()
        }
      }
    }
    group.notify(queue: .main) {
      self.channel?.invokeMethod("hover", arguments: false)
      if !paths.isEmpty {
        self.channel?.invokeMethod("drop", arguments: paths)
      }
    }
  }
}
