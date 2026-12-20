import Flutter
import Foundation
import Network
import NetworkExtension
import UIKit

/// The iOS side of the `com.follow.clash/service` and `com.follow.clash/app`
/// channels the Dart layer already speaks to Android through. The core runs
/// in this process for the UI (frames over FFI, as on Android); starting the
/// VPN hands the synced shared state to the PacketTunnel extension, which
/// runs its own core instance for the tunnel.
final class IosChannels: NSObject {
  private static var retained: IosChannels?

  private let serviceChannel: FlutterMethodChannel
  private let appChannel: FlutterMethodChannel
  private var observationSinks: [Int: FlutterEventSink] = [:]

  private var seq = 0
  private var intent = 0
  private var seen = 0
  private var owner: Int?
  private var wanted = false
  private var paused = false
  private var settled = true
  private var failure: String?
  private var failureMessage: String?
  private var failedOperation: Int?
  private var runSerial = 0
  private var run: [String: Any]?
  private var actual: [String: Any]?
  private var startedAt: Int64 = 0
  private var proxyRun = false

  private var manager: NETunnelProviderManager?
  private var session: ConcordSession?
  private var pathMonitor: NWPathMonitor?
  private var lastHomePath: String?
  private var transferServer: HomeTransfer.Server?
  private var transferBackgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var pendingTunnelStart = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let channels = IosChannels(messenger: registrar.messenger())
    retained = channels
    channels.install()
  }

  private init(messenger: FlutterBinaryMessenger) {
    serviceChannel = FlutterMethodChannel(
      name: "com.follow.clash/service", binaryMessenger: messenger)
    appChannel = FlutterMethodChannel(
      name: "com.follow.clash/app", binaryMessenger: messenger)
    super.init()
    let observations = FlutterEventChannel(
      name: "com.follow.clash/service/observation", binaryMessenger: messenger)
    observations.setStreamHandler(ObservationHandler(owner: self))
    NotificationCenter.default.addObserver(
      self, selector: #selector(vpnStatusChanged),
      name: .NEVPNStatusDidChange, object: nil)
  }

  private func install() {
    serviceChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleService(call, result: result)
    }
    appChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleApp(call, result: result)
    }
  }

  // MARK: - service channel

  private func handleService(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let revision = (args["revision"] as? NSNumber)?.intValue ?? 0
    switch call.method {
    case "init":
      result(ConcordHost.start() ? "" : "the core did not start")
    case "syncState":
      if let map = call.arguments as? [String: Any] {
        // iOS sends the Dart home path along: without an App Group the
        // extension cannot see that directory, so starting the VPN
        // streams it over loopback from exactly here.
        if let home = map["home"] as? String, !home.isEmpty {
          lastHomePath = home
        }
        result(syncState(map["state"] as? String ?? ""))
      } else {
        result(syncState(call.arguments as? String ?? ""))
      }
    case "session":
      result(nil)
    case "claim", "take":
      claim(revision: revision)
      result(0)
    case "restore":
      restore(autoRun: args["autoRun"] as? Bool ?? false, revision: revision, result: result)
    case "stop", "rollback", "cancel":
      stopRun(revision: revision)
      result(NSNumber(value: startedAt))
    case "pause":
      paused = true
      settled = false
      intent = revision
      seen = revision
      stopTunnelOnly()
      emit()
      result(0)
    case "resume":
      paused = false
      intent = revision
      seen = revision
      owner = revision
      emit()
      result(0)
    case "start":
      startRun(revision: revision)
      result(nil)
    case "restart":
      stopTunnelOnly()
      startRun(revision: revision)
      result(revision)
    case "setUsageRecording", "collectUsage", "dropUsage", "clearUsage":
      result(nil)
    case "listUsage":
      result([String]())
    case "readUsage":
      result("")
    case "providerFrame":
      providerFrame(call.arguments, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func syncState(_ json: String) -> String {
    // No App Group (signing stripped it) must not kill the dashboard:
    // keep the state in the app's own Documents and only fail when the
    // VPN actually needs the extension to read it.
    guard let url = SharedContainer.writableSharedStateURL else {
      return "no writable directory for shared state"
    }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(json.utf8).write(to: url, options: .atomic)
      return ""
    } catch {
      return "unable to save shared state: \(error)"
    }
  }

  private func claim(revision: Int) {
    intent = revision
    seen = revision
    owner = revision
    wanted = true
    paused = false
    settled = false
    failure = nil
    failureMessage = nil
    failedOperation = nil
    emit()
  }

  private func restore(autoRun: Bool, revision: Int, result: @escaping FlutterResult) {
    loadManager { [weak self] manager in
      guard let self else { return result(nil) }
      if manager?.connection.status == .connected {
        self.intent = revision
        self.seen = revision
        self.owner = revision
        self.wanted = true
        self.settled = true
        self.startedAt = Int64(Date().timeIntervalSince1970 * 1000)
        self.markRun()
        self.emit()
        result(NSNumber(value: self.startedAt))
      } else if autoRun {
        self.claim(revision: revision)
        result(0)
      } else {
        result(nil)
      }
    }
  }

  private func startRun(revision: Int) {
    intent = revision
    seen = revision
    owner = revision
    wanted = true
    paused = false
    settled = false
    failure = nil
    failureMessage = nil
    failedOperation = nil
    emit()
    let state = SharedContainer.loadSharedState()
    let vpn = state?["vpnOptions"] as? [String: Any]
    let enable = vpn?["enable"] as? Bool ?? false
    if !enable {
      proxyRun = true
      coreSession()?.callAsync("engine.start") { [weak self] outcome in
        DispatchQueue.main.async {
          guard let self, self.wanted, self.intent == revision else { return }
          switch outcome {
          case .success:
            self.startedAt = Int64(Date().timeIntervalSince1970 * 1000)
            self.settled = true
            self.markRun()
          case .failure(let error):
            self.fail(revision: revision, message: "\(error)")
          }
          self.emit()
        }
      }
      return
    }
    proxyRun = false
    let profileName = state?["currentProfileName"] as? String ?? ""
    let homeURL = resolvedHomeURL()
    let configSize =
      homeURL.flatMap {
        try? $0.appendingPathComponent("config.yaml")
          .resourceValues(forKeys: [.fileSizeKey]).fileSize
      } ?? 0
    if configSize == 0 {
      fail(
        revision: revision,
        message: profileName.isEmpty
          ? "还没添加配置。先到配置页导入并选中一个配置，再开 VPN"
          : "找不到配置文件。先到配置页重新导入并选中配置，再开 VPN")
      emit()
      return
    }
    var providerConfig: [String: Any] = [:]
    if let group = SharedContainer.appGroup {
      providerConfig["appGroup"] = group
    } else {
      // No usable App Group under this signature: stream the shared
      // state and home files to the extension over loopback instead.
      // providerConfiguration only carries the one-time token and port.
      guard let homeURL,
        let stateURL = SharedContainer.writableSharedStateURL,
        let stateData = try? Data(contentsOf: stateURL)
      else {
        fail(
          revision: revision,
          message: "配置传输失败：找不到要传给 VPN 扩展的配置。"
            + "签名实际授予的 App Group："
            + SharedContainer.grantedGroupsDescription)
        emit()
        return
      }
      let token = HomeTransfer.makeToken()
      do {
        let server = try HomeTransfer.Server(
          home: homeURL, sharedState: stateData, token: token)
        transferServer = server
        providerConfig = [
          "transferPort": Int(server.port), "transferToken": token,
        ]
        transferBackgroundTask = UIApplication.shared.beginBackgroundTask(
          withName: "FlClashHomeTransfer"
        ) { [weak self] in
          self?.endTransfer()
        }
        server.serveOnce { [weak self] ok in
          NSLog("FlClash home transfer finished ok=\(ok)")
          DispatchQueue.main.async { self?.endTransfer() }
        }
      } catch {
        fail(revision: revision, message: "\(error)")
        emit()
        return
      }
    }
    pendingTunnelStart = true
    // The extension core binds the same listeners; stop this process's
    // engine first so the ports are free when the tunnel comes up.
    coreSession()?.callAsync("engine.stop") { _ in }
    loadManager(create: true) { [weak self] manager in
      guard let self else { return }
      guard let manager else {
        self.fail(revision: revision, message: "the VPN configuration is unavailable")
        self.emit()
        return
      }
      manager.isEnabled = true
      if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
        // Always overwrite: a previous run's one-time transfer token
        // must not linger in the saved tunnel preferences.
        proto.providerConfiguration = providerConfig
        manager.protocolConfiguration = proto
      }
      manager.saveToPreferences { [weak self] error in
        guard let self else { return }
        if let error {
          self.fail(revision: revision, message: error.localizedDescription)
          self.emit()
          return
        }
        manager.loadFromPreferences { [weak self] _ in
          guard let self, self.wanted, self.intent == revision else { return }
          do {
            try manager.connection.startVPNTunnel()
          } catch {
            self.pendingTunnelStart = false
            self.fail(revision: revision, message: "VPN 启动失败：\(error.localizedDescription)")
            self.emit()
          }
        }
      }
    }
  }

  /// Dart's real home: what syncState last reported wins, then the App
  /// Group home, then the path_provider Application Support layout as a
  /// fallback if no sync has happened this launch.
  private func resolvedHomeURL() -> URL? {
    if let lastHomePath {
      return URL(fileURLWithPath: lastHomePath, isDirectory: true)
    }
    if let groupHome = SharedContainer.homeURL { return groupHome }
    let fm = FileManager.default
    var candidates: [URL] = []
    if let support = fm.urls(
      for: .applicationSupportDirectory, in: .userDomainMask
    ).first {
      if let bundleId = Bundle.main.bundleIdentifier {
        candidates.append(
          support.appendingPathComponent(bundleId, isDirectory: true))
      }
      candidates.append(support)
    }
    if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)
      .first
    {
      candidates.append(documents)
    }
    return candidates.first {
      fm.fileExists(
        atPath: $0.appendingPathComponent("config.yaml").path)
    } ?? candidates.first { fm.fileExists(atPath: $0.path) }
  }

  private func endTransfer() {
    transferServer = nil
    if transferBackgroundTask != .invalid {
      UIApplication.shared.endBackgroundTask(transferBackgroundTask)
      transferBackgroundTask = .invalid
    }
  }

  private func stopRun(revision: Int) {
    intent = revision
    seen = revision
    wanted = false
    pendingTunnelStart = false
    transferServer?.cancel()
    paused = false
    settled = true
    run = nil
    actual = nil
    if proxyRun {
      coreSession()?.callAsync("engine.stop") { _ in }
      proxyRun = false
    } else {
      stopTunnelOnly()
    }
    emit()
  }

  private func stopTunnelOnly() {
    manager?.connection.stopVPNTunnel()
  }

  private func fail(revision: Int, message: String) {
    wanted = false
    settled = true
    run = nil
    actual = nil
    failure = "tun"
    failureMessage = message
    failedOperation = revision
  }

  private func markRun() {
    runSerial += 1
    run = ["generation": 1, "serial": runSerial]
    let vpn = SharedContainer.loadSharedState()?["vpnOptions"] as? [String: Any]
    actual = [
      "options": vpn ?? Self.defaultVpnOptions,
      "startedAt": startedAt,
    ]
  }

  private static let defaultVpnOptions: [String: Any] = [
    "enable": false, "port": 0, "ipv6": false, "dnsHijacking": false,
    "accessControlProps": [
      "enable": false, "mode": "acceptSelected",
      "acceptList": [String](), "rejectList": [String](),
    ],
    "allowBypass": false, "systemProxy": false,
    "bypassDomain": [String](), "routes": [String](),
    "mtu": 0, "congestionController": "",
  ]

  @objc private func vpnStatusChanged(_ notification: Notification) {
    guard let connection = notification.object as? NEVPNConnection,
      connection === manager?.connection
    else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.wanted, !self.proxyRun else { return }
      switch connection.status {
      case .connected:
        self.pendingTunnelStart = false
        self.startedAt = Int64(Date().timeIntervalSince1970 * 1000)
        self.settled = true
        self.markRun()
        self.emit()
      case .disconnected, .invalid:
        if self.pendingTunnelStart && self.wanted && !self.settled {
          self.pendingTunnelStart = false
          self.fail(
            revision: self.intent,
            message: "VPN 没起来：配置传输或核心启动失败。"
              + "确认已导入并选中配置后重试；还不行把这条报错发我。"
              + "签名实际授予的 App Group："
              + SharedContainer.grantedGroupsDescription)
          self.emit()
        } else if self.settled && self.run != nil {
          self.wanted = false
          self.run = nil
          self.actual = nil
          self.emit()
        }
      default:
        break
      }
    }
  }

  private func loadManager(
    create: Bool = false,
    completion: @escaping (NETunnelProviderManager?) -> Void
  ) {
    if let manager { return completion(manager) }
    NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
      DispatchQueue.main.async {
        guard let self else { return completion(nil) }
        if let existing = managers?.first(where: {
          let id = ($0.protocolConfiguration as? NETunnelProviderProtocol)?
            .providerBundleIdentifier
          return id == Self.extensionBundleId || id == "com.follow.clash.PacketTunnel"
        }) {
          self.manager = existing
          return completion(existing)
        }
        guard create else { return completion(nil) }
        let manager = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.extensionBundleId
        if let group = SharedContainer.appGroup {
          proto.providerConfiguration = ["appGroup": group]
        }
        proto.serverAddress = "FlClash"
        manager.protocolConfiguration = proto
        manager.localizedDescription = "FlClash"
        self.manager = manager
        completion(manager)
      }
    }
  }

  /// Signing tools that rewrite the bundle id rename the extension to
  /// <new id>.PacketTunnel along with it.
  private static var extensionBundleId: String {
    if let own = Bundle.main.bundleIdentifier {
      return "\(own).PacketTunnel"
    }
    return "com.follow.clash.PacketTunnel"
  }

  private func providerFrame(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let data = (arguments as? FlutterStandardTypedData)?.data else {
      return result(nil)
    }
    loadManager { manager in
      guard let session = manager?.connection as? NETunnelProviderSession,
        session.status == .connected
      else { return result(nil) }
      do {
        try session.sendProviderMessage(data) { response in
          result(response.map { FlutterStandardTypedData(bytes: $0) })
        }
      } catch {
        result(nil)
      }
    }
  }

  private func coreSession() -> ConcordSession? {
    if let session { return session }
    session = try? ConcordSession.open(clientName: "flclash-ios-app")
    return session
  }

  // MARK: - observation

  fileprivate func addSink(_ id: Int, sink: @escaping FlutterEventSink) {
    observationSinks[id] = sink
    sink(observationEvent(listener: id))
  }

  fileprivate func removeSink(_ id: Int) {
    observationSinks.removeValue(forKey: id)
  }

  private func emit() {
    seq += 1
    for (id, sink) in observationSinks {
      sink(observationEvent(listener: id))
    }
  }

  private func observationEvent(listener: Int) -> [String: Any] {
    var snapshot: [String: Any] = [
      "seq": seq,
      "seen": seen,
      "intent": intent,
      "wanted": wanted,
      "paused": paused,
      "settled": settled,
      "owner": owner ?? NSNull(),
      "failure": failure ?? NSNull(),
      "failureMessage": failureMessage ?? NSNull(),
      "failedControl": NSNull(),
      "failedOperation": failedOperation ?? NSNull(),
      "run": run ?? NSNull(),
      "actual": actual ?? NSNull(),
    ]
    if settled && wanted && !paused && run == nil {
      snapshot["settled"] = false
    }
    let data = (try? JSONSerialization.data(withJSONObject: snapshot)) ?? Data()
    return [
      "listener": listener,
      "seen": seen,
      "snapshot": String(data: data, encoding: .utf8) ?? "{}",
    ]
  }

  // MARK: - app channel

  private func handleApp(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "getDeviceInfo":
      result([
        "sdkInt": ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        "isTelevision": false,
      ])
    case "getDeviceNames":
      result([UIDevice.current.name])
    case "getAppGroupPath":
      result(SharedContainer.url?.path)
    case "watchNetwork":
      watchNetwork(call.arguments as? Bool ?? false)
      result(true)
    case "getPackages", "getChinaPackageNames":
      result("[]")
    case "isInstalledAppsPermissionGranted", "requestInstalledAppsPermission",
      "requestLocalNetworkPermission", "canRequestPackageInstalls":
      result(true)
    case "extractAsset":
      result(extractAsset(asset: args["asset"] as? String ?? "", path: args["path"] as? String ?? ""))
    case "locateCaCertificate":
      result(["user": false, "system": false, "root": false])
    case "moveTaskToBack", "tip", "initShortcuts", "updateExcludeFromRecents",
      "isBootRestoreEnabled", "setBootRestore", "openInstallPermissionSettings",
      "openAppSettings", "hasRootAccess", "installCaCertificateWithRoot",
      "removeCaCertificateWithRoot":
      result(false)
    case "getPackageIcon", "getPackageLabel", "installPackage",
      "installCaCertificate", "getLastExitInfo":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func extractAsset(asset: String, path: String) -> Bool {
    // Flutter assets live in Frameworks/App.framework/flutter_assets,
    // not at the app bundle root.
    let fm = FileManager.default
    let appBundle = Bundle.main.bundleURL
    var candidates: [String] = [
      appBundle.appendingPathComponent(
        "Frameworks/App.framework/flutter_assets/\(asset)").path,
      appBundle.appendingPathComponent("flutter_assets/\(asset)").path,
    ]
    if let appFramework = Bundle(
      path: appBundle.appendingPathComponent("Frameworks/App.framework").path),
      let found = appFramework.path(
        forResource: "flutter_assets/\(asset)", ofType: nil)
    {
      candidates.append(found)
    }
    if let found = Bundle.main.path(
      forResource: "flutter_assets/\(asset)", ofType: nil)
    {
      candidates.append(found)
    }
    guard let source = candidates.first(where: { fm.fileExists(atPath: $0) })
    else {
      NSLog(
        "FlClash extractAsset: \(asset) not found, tried "
          + candidates.joined(separator: ", "))
      return false
    }
    do {
      let sourceSize =
        (try fm.attributesOfItem(atPath: source)[.size] as? NSNumber)?
        .int64Value ?? 0
      guard sourceSize > 0 else {
        NSLog("FlClash extractAsset: \(source) is empty")
        return false
      }
      try fm.createDirectory(
        at: URL(fileURLWithPath: path).deletingLastPathComponent(),
        withIntermediateDirectories: true)
      if fm.fileExists(atPath: path) {
        try fm.removeItem(atPath: path)
      }
      try fm.copyItem(atPath: source, toPath: path)
      let copiedSize =
        (try fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?
        .int64Value ?? 0
      guard copiedSize == sourceSize else {
        NSLog(
          "FlClash extractAsset: copied \(copiedSize) of \(sourceSize) bytes"
            + " for \(asset)")
        return false
      }
      return true
    } catch {
      NSLog("FlClash extractAsset failed for \(asset): \(error)")
      return false
    }
  }

  private func watchNetwork(_ on: Bool) {
    if !on {
      pathMonitor?.cancel()
      pathMonitor = nil
      return
    }
    guard pathMonitor == nil else { return }
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      DispatchQueue.main.async {
        self?.appChannel.invokeMethod(
          "networkChanged",
          arguments: [
            "wifi": path.usesInterfaceType(.wifi),
            "vpn": path.usesInterfaceType(.other),
          ])
      }
    }
    monitor.start(queue: DispatchQueue(label: "com.follow.clash.network"))
    pathMonitor = monitor
  }
}

private final class ObservationHandler: NSObject, FlutterStreamHandler {
  private weak var owner: IosChannels?
  private var listenerId: Int?

  init(owner: IosChannels) {
    self.owner = owner
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    let id = (arguments as? NSNumber)?.intValue ?? 0
    listenerId = id
    owner?.addSink(id, sink: events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    if let listenerId { owner?.removeSink(listenerId) }
    listenerId = nil
    return nil
  }
}
