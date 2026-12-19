import Foundation
import NetworkExtension

/// Runs the Concord core in the extension process: quick setup from the
/// shared state the app syncs into the App Group (the same shape Android's
/// service uses when the app process is gone), then TUN over a socketpair
/// whose one end the core adopts and whose other end bridges packetFlow.
final class PacketTunnelProvider: NEPacketTunnelProvider {
  private var session: ConcordSession?
  private var bridgeFd: Int32 = -1
  private var reading = false
  private let queue = DispatchQueue(label: "com.follow.clash.packet-tunnel")

  override func startTunnel(
    options: [String: NSObject]?,
    completionHandler: @escaping (Error?) -> Void
  ) {
    queue.async {
      do {
        try self.start()
        completionHandler(nil)
      } catch {
        NSLog("FlClash tunnel start failed: \(error)")
        completionHandler(error)
      }
    }
  }

  override func stopTunnel(
    with reason: NEProviderStopReason,
    completionHandler: @escaping () -> Void
  ) {
    queue.async {
      self.reading = false
      if let session = self.session {
        _ = try? session.call("tun.stop", timeout: 5)
        _ = try? session.call("engine.stop", timeout: 5)
        session.close()
        self.session = nil
      }
      if self.bridgeFd >= 0 {
        close(self.bridgeFd)
        self.bridgeFd = -1
      }
      completionHandler()
    }
  }

  override func handleAppMessage(
    _ messageData: Data,
    completionHandler: ((Data?) -> Void)? = nil
  ) {
    guard let session else {
      completionHandler?(nil)
      return
    }
    session.forward(frame: messageData) { response in
      completionHandler?(response)
    }
  }

  private func start() throws {
    if let proto = protocolConfiguration as? NETunnelProviderProtocol,
      let group = proto.providerConfiguration?["appGroup"] as? String
    {
      SharedContainer.preferredGroup = group
    }
    guard let state = SharedContainer.loadSharedState(),
      let vpn = state["vpnOptions"] as? [String: Any],
      let home = SharedContainer.homeURL
    else {
      throw ConcordError(message: "no shared state in App Group \(SharedContainer.appGroup ?? "unavailable"); open FlClash and sync a profile first")
    }
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    guard ConcordHost.start() else {
      throw ConcordError(message: "the core did not start")
    }
    let session = try ConcordSession.open(clientName: "flclash-ios-extension")
    self.session = session
    _ = try session.call(
      "core.init",
      params: ["home": home.path, "sdkInt": 18]
    )
    if let setup = state["setupParams"] {
      _ = try session.call("config.apply", params: setup, timeout: 120)
    }
    let settings = tunnelSettings(vpn: vpn)
    let semaphore = DispatchSemaphore(value: 0)
    var settingsError: Error?
    setTunnelNetworkSettings(settings) { error in
      settingsError = error
      semaphore.signal()
    }
    semaphore.wait()
    if let settingsError { throw settingsError }

    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
      throw ConcordError(message: "socketpair failed: \(errno)")
    }
    bridgeFd = pair[1]
    let handle = concord_adopt_fd(pair[0])
    guard handle != 0 else {
      close(pair[1])
      bridgeFd = -1
      throw ConcordError(message: "the core refused the tunnel descriptor")
    }
    let ipv6 = vpn["ipv6"] as? Bool ?? false
    let dnsHijacking = vpn["dnsHijacking"] as? Bool ?? false
    var address = ["198.18.0.1/30"]
    var dns = dnsHijacking ? ["0.0.0.0"] : ["198.18.0.2"]
    if ipv6 {
      address.append("fdfe:dcba:9876::1/126")
      if !dnsHijacking { dns.append("fdfe:dcba:9876::2") }
    }
    var params: [String: Any] = [
      "source": ["kind": "inherited", "handle": handle],
      "mtu": mtu(vpn: vpn),
      "address": address,
      "dns": dns,
    ]
    if let congestion = vpn["congestionController"] as? String, !congestion.isEmpty {
      params["congestionController"] = congestion
    }
    _ = try session.call("tun.start", params: params, timeout: 60)
    _ = try? session.call("engine.start", timeout: 30)
    startBridge()
  }

  private func mtu(vpn: [String: Any]) -> Int {
    let configured = (vpn["mtu"] as? NSNumber)?.intValue ?? 0
    return configured > 0 ? min(max(configured, 1280), 9000) : 9000
  }

  private func tunnelSettings(vpn: [String: Any]) -> NEPacketTunnelNetworkSettings {
    let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.18.0.1")
    let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
    ipv4.includedRoutes = includedRoutes4(vpn: vpn)
    settings.ipv4Settings = ipv4
    let ipv6Enabled = vpn["ipv6"] as? Bool ?? false
    if ipv6Enabled {
      let ipv6 = NEIPv6Settings(
        addresses: ["fdfe:dcba:9876::1"], networkPrefixLengths: [126])
      ipv6.includedRoutes = includedRoutes6(vpn: vpn)
      settings.ipv6Settings = ipv6
    }
    var dnsServers = ["198.18.0.2"]
    if ipv6Enabled { dnsServers.append("fdfe:dcba:9876::2") }
    let dns = NEDNSSettings(servers: dnsServers)
    dns.matchDomains = [""]
    settings.dnsSettings = dns
    settings.mtu = NSNumber(value: mtu(vpn: vpn))
    if vpn["systemProxy"] as? Bool == true,
      let port = (vpn["port"] as? NSNumber)?.intValue, port > 0
    {
      let proxy = NEProxySettings()
      proxy.httpEnabled = true
      proxy.httpServer = NEProxyServer(address: "127.0.0.1", port: port)
      proxy.httpsEnabled = true
      proxy.httpsServer = NEProxyServer(address: "127.0.0.1", port: port)
      proxy.exceptionList = vpn["bypassDomain"] as? [String] ?? []
      proxy.matchDomains = [""]
      settings.proxySettings = proxy
    }
    return settings
  }

  private func includedRoutes4(vpn: [String: Any]) -> [NEIPv4Route] {
    let routes = (vpn["routes"] as? [String] ?? []).compactMap { cidr -> NEIPv4Route? in
      let parts = cidr.split(separator: "/")
      guard parts.count == 2, let prefix = Int(parts[1]),
        !parts[0].contains(":")
      else { return nil }
      return NEIPv4Route(
        destinationAddress: String(parts[0]),
        subnetMask: Self.mask(prefix: prefix))
    }
    return routes.isEmpty ? [NEIPv4Route.default()] : routes
  }

  private func includedRoutes6(vpn: [String: Any]) -> [NEIPv6Route] {
    let routes = (vpn["routes"] as? [String] ?? []).compactMap { cidr -> NEIPv6Route? in
      let parts = cidr.split(separator: "/")
      guard parts.count == 2, let prefix = Int(parts[1]),
        parts[0].contains(":")
      else { return nil }
      return NEIPv6Route(
        destinationAddress: String(parts[0]),
        networkPrefixLength: NSNumber(value: prefix))
    }
    return routes.isEmpty ? [NEIPv6Route.default()] : routes
  }

  private static func mask(prefix: Int) -> String {
    let value: UInt32 = prefix == 0 ? 0 : UInt32.max << (32 - prefix)
    return [24, 16, 8, 0].map { String((value >> $0) & 0xff) }.joined(separator: ".")
  }

  private func startBridge() {
    reading = true
    readPacketsLoop()
    let fd = bridgeFd
    Thread.detachNewThread { [weak self] in
      var buffer = [UInt8](repeating: 0, count: 65536)
      while let self, self.reading {
        let count = recv(fd, &buffer, buffer.count, 0)
        if count <= 0 {
          if errno == EINTR { continue }
          break
        }
        let packet = Data(buffer[0..<count])
        let family: NSNumber = (buffer[0] >> 4) == 6 ? NSNumber(value: AF_INET6) : NSNumber(value: AF_INET)
        self.packetFlow.writePackets([packet], withProtocols: [family])
      }
    }
  }

  private func readPacketsLoop() {
    packetFlow.readPackets { [weak self] packets, _ in
      guard let self, self.reading else { return }
      for packet in packets {
        packet.withUnsafeBytes { buffer in
          _ = send(self.bridgeFd, buffer.baseAddress, packet.count, 0)
        }
      }
      self.readPacketsLoop()
    }
  }
}
