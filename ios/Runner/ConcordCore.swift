import Foundation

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
enum SharedContainer {
  static let appGroup = "group.com.follow.clash"

  static var url: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
  }

  static var homeURL: URL? { url?.appendingPathComponent("home", isDirectory: true) }

  static var sharedStateURL: URL? { url?.appendingPathComponent("shared_state.json") }

  static func loadSharedState() -> [String: Any]? {
    guard let sharedStateURL,
      let data = try? Data(contentsOf: sharedStateURL),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return object
  }
}
