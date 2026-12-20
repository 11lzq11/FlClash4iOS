import Foundation
import Security

// The C ABI of libconcord.a (concord-android crate, statically linked into
// both the Runner and the PacketTunnel extension). See concord/bins/android
// and concord/crates/ffi for the contract.

typealias ConcordDeliver = @convention(c) (
  UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int
) -> Bool
typealias ConcordRelease = @convention(c) (UnsafeMutableRawPointer?) -> Void
typealias ConcordThreadHook = @convention(c) (UnsafeMutableRawPointer?) -> Void

@_silgen_name("concord_start")
func concord_start(_ hook: ConcordThreadHook?, _ context: UnsafeMutableRawPointer?) -> Int32

@_silgen_name("concord_open_callback")
func concord_open_callback(
  _ deliver: ConcordDeliver, _ context: UnsafeMutableRawPointer?, _ release: ConcordRelease?
) -> UInt64

@_silgen_name("concord_send")
func concord_send(_ session: UInt64, _ data: UnsafePointer<UInt8>?, _ len: Int) -> Int32

@_silgen_name("concord_close")
func concord_close(_ session: UInt64)

@_silgen_name("concord_adopt_fd")
func concord_adopt_fd(_ fd: Int32) -> UInt64

// Layout must match ConcordPlatformHost in concord/bins/android/src/abi.rs.
struct ConcordPlatformHost {
  var context: UnsafeMutableRawPointer?
  var protect: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Bool
  var resolveUid:
    @convention(c) (
      UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?
    ) -> Int32
  var resolvePackage:
    @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<UInt8>?, Int) -> Int
  var release: ConcordRelease?
}

@_silgen_name("concord_set_platform_host")
func concord_set_platform_host(_ host: UnsafePointer<ConcordPlatformHost>?) -> Int32

enum ConcordHost {
  /// Starts the core once per process and registers a platform host whose
  /// protect always answers true: iOS never routes an extension's own
  /// sockets into its tunnel, and the main app's sockets are the ones the
  /// tunnel is meant to carry only while it runs. Without a host the core
  /// holds every socket as unprotected.
  static func start() -> Bool {
    guard concord_start(nil, nil) == 0 else { return false }
    var host = ConcordPlatformHost(
      context: nil,
      protect: { _, _ in true },
      resolveUid: { _, _, _, _ in -1 },
      resolvePackage: { _, _, _, _ in 0 },
      release: nil
    )
    _ = withUnsafePointer(to: &host) { concord_set_platform_host($0) }
    return true
  }
}

struct ConcordError: Error, CustomStringConvertible {
  let message: String
  var description: String { message }
}

/// A JSON-RPC 2.0 session with the in-process core, the Swift counterpart of
/// Android's CoreClient: hello first, then calls answered by id. Event
/// frames ($/event) are dropped; this client only makes calls.
final class ConcordSession {
  private var handle: UInt64 = 0
  private var nextId: Int64 = 0
  private var pending: [Int64: (Result<Any?, Error>) -> Void] = [:]
  private let lock = NSLock()
  private var retainedSelf: Unmanaged<ConcordSession>?

  private init() {}

  static func open(clientName: String) throws -> ConcordSession {
    let session = ConcordSession()
    let context = Unmanaged.passRetained(session)
    session.retainedSelf = context
    let handle = concord_open_callback(
      { rawContext, bytes, length in
        guard let rawContext, let bytes, length > 0 else { return false }
        let owner = Unmanaged<ConcordSession>.fromOpaque(rawContext).takeUnretainedValue()
        owner.onFrame(Data(bytes: bytes, count: length))
        return true
      },
      context.toOpaque(),
      { rawContext in
        guard let rawContext else { return }
        Unmanaged<ConcordSession>.fromOpaque(rawContext).release()
      }
    )
    guard handle != 0 else {
      context.release()
      session.retainedSelf = nil
      throw ConcordError(message: "the core did not open a session")
    }
    session.handle = handle
    _ = try session.call(
      "core.hello",
      params: [
        "protocol": ["min": 1, "max": 1],
        "client": ["name": clientName, "version": ""],
      ]
    )
    return session
  }

  func close() {
    if handle != 0 {
      concord_close(handle)
      handle = 0
    }
  }

  /// Sends one raw JSON-RPC frame and answers with the raw response frame.
  /// Used by the extension's providerMessage forwarding.
  func forward(frame: Data, completion: @escaping (Data?) -> Void) {
    guard
      let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
      let method = object["method"] as? String
    else {
      completion(nil)
      return
    }
    let id = (object["id"] as? NSNumber)?.int64Value
    callAsync(method, params: object["params"]) { result in
      var response: [String: Any] = ["jsonrpc": "2.0"]
      if let id { response["id"] = id }
      switch result {
      case .success(let value):
        response["result"] = value ?? NSNull()
      case .failure(let error):
        response["error"] = ["code": -32000, "message": "\(error)"]
      }
      completion(try? JSONSerialization.data(withJSONObject: response))
    }
  }

  func call(_ method: String, params: Any? = nil, timeout: TimeInterval = 60) throws -> Any? {
    let semaphore = DispatchSemaphore(value: 0)
    var outcome: Result<Any?, Error> = .failure(ConcordError(message: "\(method) timed out"))
    callAsync(method, params: params) { result in
      outcome = result
      semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + timeout) == .timedOut {
      throw ConcordError(message: "\(method) timed out")
    }
    return try outcome.get()
  }

  func callAsync(
    _ method: String, params: Any? = nil,
    completion: @escaping (Result<Any?, Error>) -> Void
  ) {
    lock.lock()
    nextId += 1
    let id = nextId
    pending[id] = completion
    lock.unlock()
    var message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
    if let params { message["params"] = params }
    guard let data = try? JSONSerialization.data(withJSONObject: message) else {
      finish(id, .failure(ConcordError(message: "\(method) params are not JSON")))
      return
    }
    let sent = data.withUnsafeBytes { buffer -> Int32 in
      concord_send(handle, buffer.bindMemory(to: UInt8.self).baseAddress, data.count)
    }
    if sent == 0 {
      finish(id, .failure(ConcordError(message: "the core session is gone")))
    }
  }

  private func finish(_ id: Int64, _ result: Result<Any?, Error>) {
    lock.lock()
    let completion = pending.removeValue(forKey: id)
    lock.unlock()
    completion?(result)
  }

  private func onFrame(_ data: Data) {
    guard
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let id = (object["id"] as? NSNumber)?.int64Value
    else { return }
    if let error = object["error"] as? [String: Any] {
      let message = error["message"] as? String ?? "core error"
      finish(id, .failure(ConcordError(message: message)))
    } else {
      finish(id, .success(object["result"]))
    }
  }
}

/// Where the app and the extension meet: the App Group container. The core
/// home directory and the shared state the Dart side syncs live here.
///
/// Signing tools (LCSign and friends) often rewrite the bundle id and the
/// App Group with it (group.<new bundle id>), or strip the group from the
/// entitlements entirely, so the group is derived at runtime instead of
/// hardcoded: the original group first, then group.<base bundle id> where
/// base is this process's bundle id minus a trailing .PacketTunnel (the
/// extension derives the same base as the app), plus common suffix
/// variants. The app also passes its resolved group to the extension in
/// the tunnel providerConfiguration, which wins over derivation there.
enum SharedContainer {
  /// Set by the extension from providerConfiguration before resolving.
  static var preferredGroup: String?

  private static var cached: (group: String, url: URL)?
  private static var logged = false

  /// The application-groups the signature actually granted this process,
  /// read from its own entitlements. A signing tool may grant a group
  /// under a name no derivation would guess, or none at all; this is the
  /// ground truth both for resolving and for diagnostics. SecTask is
  /// not in the public iOS SDK headers, so resolve it at runtime and
  /// treat any failure as "granted nothing".
  static let grantedGroups: [String] = {
    typealias CreateFromSelf = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    typealias CopyValue = @convention(c) (
      CFTypeRef, CFString, UnsafeMutableRawPointer?
    ) -> Unmanaged<CFTypeRef>?
    guard
      let handle = dlopen(
        "/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
      let createSymbol = dlsym(handle, "SecTaskCreateFromSelf"),
      let copySymbol = dlsym(handle, "SecTaskCopyValueForEntitlement")
    else { return [] }
    defer { dlclose(handle) }
    let create = unsafeBitCast(createSymbol, to: CreateFromSelf.self)
    let copy = unsafeBitCast(copySymbol, to: CopyValue.self)
    guard let task = create(nil)?.takeRetainedValue(),
      let value = copy(
        task, "com.apple.security.application-groups" as CFString, nil
      )?.takeRetainedValue()
    else { return [] }
    if let groups = value as? [String] { return groups }
    if let group = value as? String { return [group] }
    return []
  }()

  static var grantedGroupsDescription: String {
    let groups = grantedGroups
    return groups.isEmpty ? "无" : groups.joined(separator: ", ")
  }

  static var candidates: [String] {
    var list = grantedGroups + ["group.com.follow.clash"]
    if let own = Bundle.main.bundleIdentifier {
      var base = own
      if base.hasSuffix(".PacketTunnel") {
        base = String(base.dropLast(".PacketTunnel".count))
      }
      list += [
        "group.\(base)",
        "group.\(own)",
        "group.\(base).shared",
        "group.\(base).appgroup",
      ]
      // Extension renamed to some other suffix: dropping the last
      // component still lands on the app's bundle id.
      if let dot = own.lastIndex(of: ".") {
        list.append("group.\(own[..<dot])")
      }
    }
    var seen = Set<String>()
    return list.filter { seen.insert($0).inserted }
  }

  static var resolved: (group: String, url: URL)? {
    if let cached { return cached }
    var tries = candidates
    if let preferredGroup {
      tries = [preferredGroup] + tries.filter { $0 != preferredGroup }
    }
    for group in tries {
      if let url = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: group)
      {
        cached = (group, url)
        if !logged {
          logged = true
          NSLog("FlClash App Group resolved: \(group) at \(url.path)")
        }
        return cached
      }
    }
    if !logged {
      logged = true
      NSLog(
        "FlClash App Group unavailable; granted \(grantedGroupsDescription); "
          + "tried \(tries.joined(separator: ", ")) "
          + "for bundle \(Bundle.main.bundleIdentifier ?? "?")")
    }
    return nil
  }

  static var appGroup: String? { resolved?.group }

  static var url: URL? { resolved?.url }

  static var homeURL: URL? { url?.appendingPathComponent("home", isDirectory: true) }

  static var sharedStateURL: URL? { url?.appendingPathComponent("shared_state.json") }

  /// Degraded home when no App Group is available (signing stripped it):
  /// the main app keeps its shared state in its own Documents so the UI
  /// and profile import still work; only starting the VPN needs the
  /// group, because the extension cannot see this directory.
  static var fallbackURL: URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
      .appendingPathComponent("flclash-shared", isDirectory: true)
  }

  static var writableSharedStateURL: URL? {
    sharedStateURL ?? fallbackURL?.appendingPathComponent("shared_state.json")
  }

  static func loadSharedState() -> [String: Any]? {
    for candidate in [sharedStateURL, writableSharedStateURL] {
      guard let candidate,
        let data = try? Data(contentsOf: candidate),
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { continue }
      return object
    }
    return nil
  }
}

/// Loopback handoff used when signing granted no usable App Group: the
/// app listens once on 127.0.0.1, the extension connects with a one-time
/// token from providerConfiguration and receives the shared state plus
/// the core home files into its own container, where they stay cached
/// for later starts without the app. providerConfiguration itself only
/// carries the token and port; the shared state can be far too large to
/// park in tunnel preferences.
enum HomeTransfer {
  static let maxTotalBytes = 64 * 1024 * 1024
  static let maxFileBytes = 32 * 1024 * 1024
  static let maxStateBytes = 4 * 1024 * 1024
  static let maxFiles = 2000

  struct FileEntry {
    let relativePath: String
    let url: URL
    let size: Int
  }

  static func makeToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    if status != errSecSuccess {
      bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  /// What the extension core needs out of the app's home: config.yaml
  /// (config.apply reads it from home), profiles and provider caches,
  /// geo data, scripts, mitm modules/resources and certs. The app's
  /// databases, preferences, lock, backup and logs stay behind.
  static func collectFiles(home: URL) throws -> [FileEntry] {
    let fm = FileManager.default
    let excludedNames: Set<String> = [
      "database.sqlite", "database.sqlite-wal", "database.sqlite-shm",
      "usage.sqlite", "usage.sqlite-wal", "usage.sqlite-shm",
      "shared_preferences.json", "FlClash.lock", "backup.zip",
      "shared_state.json",
    ]
    let includedDirs: Set<String> = [
      "profiles", "providers", "scripts", "mitm", "certs", "rules",
    ]
    func excluded(_ name: String) -> Bool {
      if excludedNames.contains(name) || name.hasPrefix(".") { return true }
      let lower = name.lowercased()
      return lower.hasSuffix(".log") || lower.hasSuffix(".tmp")
        || lower.hasSuffix("-wal") || lower.hasSuffix("-shm")
    }
    var entries: [FileEntry] = []
    var total = 0
    func add(_ url: URL, _ relativePath: String) throws {
      let values = try url.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
      guard values.isRegularFile == true, values.isSymbolicLink != true
      else { return }
      let size = values.fileSize ?? 0
      guard size <= maxFileBytes else {
        throw ConcordError(
          message: "配置传输超限：\(relativePath) 有 \(size / 1024 / 1024)MB，"
            + "单文件上限 \(maxFileBytes / 1024 / 1024)MB")
      }
      total += size
      guard total <= maxTotalBytes else {
        throw ConcordError(
          message: "配置传输超限：home 文件总共超过 "
            + "\(maxTotalBytes / 1024 / 1024)MB，删掉用不上的配置或规则文件再试")
      }
      entries.append(FileEntry(relativePath: relativePath, url: url, size: size))
      guard entries.count <= maxFiles else {
        throw ConcordError(message: "配置传输超限：home 文件数超过 \(maxFiles) 个")
      }
    }
    let top = try fm.contentsOfDirectory(
      at: home, includingPropertiesForKeys: [.isDirectoryKey])
    for item in top {
      let name = item.lastPathComponent
      if excluded(name) { continue }
      let isDir =
        (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
        ?? false
      if !isDir {
        try add(item, name)
      } else if includedDirs.contains(name),
        let walker = fm.enumerator(
          at: item,
          includingPropertiesForKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
          ])
      {
        for case let file as URL in walker {
          if excluded(file.lastPathComponent) { continue }
          let relative = String(file.path.dropFirst(home.path.count + 1))
          try add(file, relative)
        }
      }
    }
    return entries.sorted { $0.relativePath < $1.relativePath }
  }

  static func isSafeRelativePath(_ path: String) -> Bool {
    if path.isEmpty || path.hasPrefix("/") || path.contains("\\")
      || path.contains("\0")
    {
      return false
    }
    return !path.split(separator: "/").contains { $0 == ".." || $0 == "." }
  }
}

extension HomeTransfer {
  fileprivate static func makeSocket() -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd >= 0 {
      var one: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      var timeout = timeval(tv_sec: 15, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
      setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    return fd
  }

  fileprivate static func loopbackAddress(port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    return addr
  }

  fileprivate static func withSockaddr<T>(
    _ addr: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>) -> T
  ) -> T {
    withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0) }
    }
  }

  fileprivate static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buffer -> Bool in
      guard let base = buffer.baseAddress else { return data.isEmpty }
      var sent = 0
      while sent < data.count {
        let n = send(fd, base + sent, data.count - sent, 0)
        if n <= 0 {
          if errno == EINTR { continue }
          return false
        }
        sent += n
      }
      return true
    }
  }

  fileprivate static func readLine(_ fd: Int32, maxBytes: Int) -> Data? {
    var data = Data()
    var byte: UInt8 = 0
    while data.count <= maxBytes {
      let n = recv(fd, &byte, 1, 0)
      if n == 0 { return data.isEmpty ? nil : data }
      if n < 0 {
        if errno == EINTR { continue }
        return nil
      }
      if byte == 0x0A { return data }
      data.append(byte)
    }
    return nil
  }

  /// Streams exactly count bytes from the socket into a file handle.
  fileprivate static func readExact(
    _ fd: Int32, count: Int, into handle: FileHandle?
  ) -> Data? {
    var collected = handle == nil ? Data() : nil
    var remaining = count
    var buffer = [UInt8](repeating: 0, count: 65536)
    while remaining > 0 {
      let n = recv(fd, &buffer, min(buffer.count, remaining), 0)
      if n == 0 { return nil }
      if n < 0 {
        if errno == EINTR { continue }
        return nil
      }
      let chunk = Data(buffer[0..<n])
      if let handle {
        handle.write(chunk)
      } else {
        collected?.append(chunk)
      }
      remaining -= n
    }
    return collected ?? Data()
  }

  /// One-shot loopback server in the app process.
  final class Server {
    let port: UInt16
    private let listenFd: Int32
    private let home: URL
    private let sharedState: Data
    private let token: String
    private let files: [FileEntry]
    private var finished = false
    private let lock = NSLock()

    init(home: URL, sharedState: Data, token: String) throws {
      self.home = home
      self.sharedState = sharedState
      self.token = token
      self.files = try HomeTransfer.collectFiles(home: home)
      let fd = HomeTransfer.makeSocket()
      guard fd >= 0 else {
        throw ConcordError(message: "配置传输起不来：本机监听创建失败")
      }
      var one: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
      var addr = HomeTransfer.loopbackAddress(port: 0)
      let bound = HomeTransfer.withSockaddr(&addr) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
      guard bound == 0, listen(fd, 1) == 0 else {
        close(fd)
        throw ConcordError(message: "配置传输起不来：本机监听绑定失败")
      }
      var actual = sockaddr_in()
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let named = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getsockname(fd, $0, &length)
        }
      }
      guard named == 0 else {
        close(fd)
        throw ConcordError(message: "配置传输起不来：读不到监听端口")
      }
      self.listenFd = fd
      self.port = UInt16(bigEndian: actual.sin_port)
    }

    func serveOnce(timeout: TimeInterval = 60, completion: @escaping (Bool) -> Void) {
      DispatchQueue.global(qos: .userInitiated).async { [self] in
        var ok = false
        defer {
          close(listenFd)
          lock.lock()
          let already = finished
          finished = true
          lock.unlock()
          if !already { completion(ok) }
        }
        var pfd = pollfd(fd: listenFd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else {
          NSLog("FlClash home transfer: extension never connected")
          return
        }
        let client = accept(listenFd, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let line = HomeTransfer.readLine(client, maxBytes: 256),
          String(data: line, encoding: .utf8) == token
        else {
          NSLog("FlClash home transfer: bad token")
          return
        }
        let manifest: [String: Any] = [
          "sharedStateSize": sharedState.count,
          "files": files.map { ["path": $0.relativePath, "size": $0.size] },
        ]
        guard var header = try? JSONSerialization.data(withJSONObject: manifest)
        else { return }
        header.append(0x0A)
        guard HomeTransfer.writeAll(client, header),
          HomeTransfer.writeAll(client, sharedState)
        else { return }
        for file in files {
          guard let handle = try? FileHandle(forReadingFrom: file.url) else { return }
          var remaining = file.size
          var sent = true
          while remaining > 0 {
            let chunk = handle.readData(ofLength: min(65536, remaining))
            if chunk.isEmpty || !HomeTransfer.writeAll(client, chunk) {
              sent = false
              break
            }
            remaining -= chunk.count
          }
          try? handle.close()
          if !sent { return }
        }
        ok = true
        NSLog("FlClash home transfer: sent \(files.count) files from \(home.path)")
      }
    }

    func cancel() {
      // Shutting the listen socket down wakes poll; serveOnce still owns
      // the close and fires its completion once with false.
      shutdown(listenFd, SHUT_RDWR)
    }
  }
}

extension HomeTransfer {
  /// Extension side: pull the shared state and home files from the app,
  /// swap them into this container's home and cache the state. Returns
  /// the parsed shared state.
  static func receive(
    port: Int, token: String, into home: URL, stateURL: URL
  ) throws -> [String: Any] {
    func fail(_ detail: String) -> ConcordError {
      ConcordError(
        message: "配置传输失败：\(detail)。签名实际授予的 App Group："
          + "\(SharedContainer.grantedGroupsDescription)")
    }
    var fd: Int32 = -1
    for attempt in 0..<20 {
      fd = makeSocket()
      guard fd >= 0 else { throw fail("本机连接创建失败") }
      var addr = loopbackAddress(port: UInt16(clamping: port))
      let connected = withSockaddr(&addr) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
      if connected == 0 { break }
      close(fd)
      fd = -1
      if attempt == 19 { throw fail("连不上主 App（它可能已被系统挂起）") }
      Thread.sleep(forTimeInterval: 0.5)
    }
    defer { close(fd) }
    guard writeAll(fd, Data((token + "\n").utf8)),
      let header = readLine(fd, maxBytes: 1024 * 1024),
      let manifest = try? JSONSerialization.jsonObject(with: header)
        as? [String: Any],
      let stateSize = (manifest["sharedStateSize"] as? NSNumber)?.intValue,
      let fileList = manifest["files"] as? [[String: Any]]
    else { throw fail("主 App 回的数据读不懂") }
    guard stateSize >= 0, stateSize <= maxStateBytes else {
      throw ConcordError(message: "配置传输超限：共享状态超过 \(maxStateBytes / 1024 / 1024)MB")
    }
    guard fileList.count <= maxFiles else {
      throw ConcordError(message: "配置传输超限：文件数超过 \(maxFiles) 个")
    }
    var planned: [(path: String, size: Int)] = []
    var total = 0
    for item in fileList {
      guard let path = item["path"] as? String,
        let size = (item["size"] as? NSNumber)?.intValue,
        isSafeRelativePath(path), size >= 0, size <= maxFileBytes
      else {
        throw ConcordError(message: "配置传输超限或路径不合法，已拒绝")
      }
      total += size
      guard total <= maxTotalBytes else {
        throw ConcordError(
          message: "配置传输超限：home 文件总共超过 \(maxTotalBytes / 1024 / 1024)MB")
      }
      planned.append((path, size))
    }
    guard let stateData = readExact(fd, count: stateSize, into: nil),
      let state = try? JSONSerialization.jsonObject(with: stateData)
        as? [String: Any]
    else { throw fail("共享状态没传完") }

    let fm = FileManager.default
    let parent = home.deletingLastPathComponent()
    let staging = parent.appendingPathComponent(
      "home-staging-\(UUID().uuidString)", isDirectory: true)
    do {
      try fm.createDirectory(at: staging, withIntermediateDirectories: true)
      for file in planned {
        let target = staging.appendingPathComponent(file.path)
        try fm.createDirectory(
          at: target.deletingLastPathComponent(),
          withIntermediateDirectories: true)
        fm.createFile(atPath: target.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: target) else {
          throw fail("写不进扩展容器")
        }
        let done = readExact(fd, count: file.size, into: handle)
        try? handle.close()
        guard done != nil else { throw fail("\(file.path) 没传完") }
      }
    } catch {
      try? fm.removeItem(at: staging)
      throw error
    }
    // Swap staging into place, keeping the old cache until the new home
    // is fully received.
    let backup = parent.appendingPathComponent(
      "home-backup-\(UUID().uuidString)", isDirectory: true)
    do {
      if fm.fileExists(atPath: home.path) {
        try fm.moveItem(at: home, to: backup)
      }
      do {
        try fm.moveItem(at: staging, to: home)
      } catch {
        if fm.fileExists(atPath: backup.path) {
          try? fm.moveItem(at: backup, to: home)
        }
        throw error
      }
      try? fm.removeItem(at: backup)
      try fm.createDirectory(
        at: stateURL.deletingLastPathComponent(),
        withIntermediateDirectories: true)
      try stateData.write(to: stateURL, options: .atomic)
    } catch let error as ConcordError {
      throw error
    } catch {
      try? fm.removeItem(at: staging)
      throw fail("落盘失败：\(error.localizedDescription)")
    }
    NSLog("FlClash home transfer: received \(planned.count) files into \(home.path)")
    return state
  }
}
