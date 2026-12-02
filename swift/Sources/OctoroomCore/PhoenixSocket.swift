import Foundation

// A Phoenix channels client (the V2 JSON protocol), enough for Octoroom: one
// socket that reconnects with backoff and heartbeats, and channels that
// rejoin after the socket comes back, re-reading their join params each time
// (so a rejoin carries the latest resume token), buffer pushes while not
// joined, and time out pushes that get no reply. It follows phoenix.js's
// behaviour, so the server sees the same client either way.

/// The connection under a `PhoenixSocket`. The default is a
/// `URLSessionWebSocketTask`; tests use a fake.
@MainActor
public protocol SocketTransport: AnyObject {
  var onOpen: (() -> Void)? { get set }
  var onMessage: ((String) -> Void)? { get set }
  /// Called once when the connection closes or fails to open.
  var onClose: ((Error?) -> Void)? { get set }
  func connect()
  func send(_ text: String)
  func disconnect()
}

public typealias SocketTransportFactory = @MainActor (URL) -> any SocketTransport

@MainActor
public final class PhoenixSocket {
  private enum ConnectionState {
    case disconnected(closedByUser: Bool)
    case connecting(transport: any SocketTransport, tries: Int)
    case connected(transport: any SocketTransport, heartbeat: Task<Void, Never>, pendingHeartbeat: String?)
    case waitingToReconnect(task: Task<Void, Never>, tries: Int)

    var transport: (any SocketTransport)? {
      switch self {
      case .connecting(let transport, _), .connected(let transport, _, _): return transport
      case .disconnected, .waitingToReconnect: return nil
      }
    }
  }

  public let endpoint: URL
  private let params: @MainActor () -> [String: String]
  private let makeTransport: SocketTransportFactory
  private let heartbeatInterval: Duration
  private let reconnectAfter: @Sendable (Int) -> Duration

  private var connectionState: ConnectionState = .disconnected(closedByUser: false)
  private var channels: [PhoenixChannel] = []
  private var sendBuffer: [String] = []
  private var ref = 0
  private var openCallbacks: [() -> Void] = []
  private var closeCallbacks: [() -> Void] = []

  public var isConnected: Bool {
    if case .connected = connectionState { return true }
    return false
  }

  /// - Parameters:
  ///   - endpoint: the socket's URL, e.g. `wss://example.com/socket` (no `/websocket`).
  ///   - params: sent as query parameters on every connect, e.g. an auth token.
  public init(
    endpoint: URL,
    params: @escaping @MainActor () -> [String: String] = { [:] },
    heartbeatInterval: Duration = .seconds(30),
    reconnectAfter: @escaping @Sendable (Int) -> Duration = PhoenixSocket.defaultBackoff,
    transport: @escaping SocketTransportFactory = { URLSessionSocketTransport(url: $0) }
  ) {
    self.endpoint = endpoint
    self.params = params
    self.heartbeatInterval = heartbeatInterval
    self.reconnectAfter = reconnectAfter
    self.makeTransport = transport
  }

  public convenience init(
    endpoint: URL,
    params: [String: String],
    transport: @escaping SocketTransportFactory = { URLSessionSocketTransport(url: $0) }
  ) {
    self.init(endpoint: endpoint, params: { params }, transport: transport)
  }

  /// phoenix.js's: quick retries first, then every 5 s.
  public nonisolated static func defaultBackoff(_ tries: Int) -> Duration {
    let steps = [10, 50, 100, 150, 200, 250, 500, 1000, 2000]
    return .milliseconds(tries <= steps.count ? steps[max(tries - 1, 0)] : 5000)
  }

  public func connect() {
    switch connectionState {
    case .connecting, .connected:
      return
    case .waitingToReconnect(let task, _):
      task.cancel()
      openTransport(tries: 0)
    case .disconnected:
      openTransport(tries: 0)
    }
  }

  public func disconnect() {
    let transport: (any SocketTransport)?
    let notifyClosed: Bool

    switch connectionState {
    case .disconnected:
      connectionState = .disconnected(closedByUser: true)
      sendBuffer = []
      return
    case .waitingToReconnect(let task, _):
      task.cancel()
      transport = nil
      notifyClosed = false
    case .connecting(let active, _):
      detach(active)
      transport = active
      notifyClosed = true
    case .connected(let active, let heartbeat, _):
      heartbeat.cancel()
      detach(active)
      transport = active
      notifyClosed = true
    }

    connectionState = .disconnected(closedByUser: true)
    sendBuffer = []

    if notifyClosed {
      for channel in channels { channel.socketClosed() }
      for callback in closeCallbacks { callback() }
    }
    transport?.disconnect()
  }

  /// A channel on this socket. `params` is read on every (re)join.
  public func channel(_ topic: String, params: @escaping @MainActor () -> JSONValue = { [:] })
    -> PhoenixChannel
  {
    let channel = PhoenixChannel(topic: topic, params: params, socket: self)
    channels.append(channel)
    return channel
  }

  public func onOpen(_ callback: @escaping () -> Void) { openCallbacks.append(callback) }
  public func onClose(_ callback: @escaping () -> Void) { closeCallbacks.append(callback) }

  // MARK: - internal

  func makeRef() -> String {
    ref += 1
    return String(ref)
  }

  func remove(_ channel: PhoenixChannel) {
    channels.removeAll { $0 === channel }
  }

  func send(joinRef: String?, ref: String?, topic: String, event: String, payload: JSONValue) {
    let message: JSONValue = [
      joinRef.map(JSONValue.string) ?? .null,
      ref.map(JSONValue.string) ?? .null,
      .string(topic), .string(event), payload,
    ]
    guard let data = try? JSONEncoder().encode(message), let text = String(data: data, encoding: .utf8)
    else { return }
    if case .connected(let transport, _, _) = connectionState {
      transport.send(text)
    } else {
      sendBuffer.append(text)
    }
  }

  private func openTransport(tries: Int) {
    let transport = makeTransport(socketURL())
    connectionState = .connecting(transport: transport, tries: tries)
    transport.onOpen = { [weak self, weak transport] in
      guard let self, let transport, self.connectionState.transport === transport else { return }
      self.didOpen(transport)
    }
    transport.onMessage = { [weak self, weak transport] text in
      guard let self, let transport, self.connectionState.transport === transport else { return }
      self.didReceive(text)
    }
    transport.onClose = { [weak self, weak transport] _ in
      guard let self, let transport, self.connectionState.transport === transport else { return }
      self.didClose(transport)
    }
    transport.connect()
  }

  private func detach(_ transport: any SocketTransport) {
    transport.onOpen = nil
    transport.onMessage = nil
    transport.onClose = nil
  }

  private func socketURL() -> URL {
    var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
    if !components.path.hasSuffix("/websocket") {
      components.path = (components.path.hasSuffix("/") ? components.path : components.path + "/")
        + "websocket"
    }
    var items = components.queryItems ?? []
    items += params().sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    items.append(URLQueryItem(name: "vsn", value: "2.0.0"))
    components.queryItems = items
    return components.url!
  }

  private func didOpen(_ transport: any SocketTransport) {
    let heartbeat = makeHeartbeatTask(for: transport)
    connectionState = .connected(transport: transport, heartbeat: heartbeat, pendingHeartbeat: nil)
    let buffered = sendBuffer
    sendBuffer = []
    for text in buffered { transport.send(text) }
    for callback in openCallbacks { callback() }
    for channel in channels { channel.socketOpened() }
  }

  private func didClose(_ transport: any SocketTransport) {
    let previousTries: Int
    switch connectionState {
    case .connecting(let active, let tries) where active === transport:
      previousTries = tries
    case .connected(let active, let heartbeat, _) where active === transport:
      heartbeat.cancel()
      previousTries = 0
    default:
      return
    }

    detach(transport)
    // Drop any unsent frames queued for the dead connection; channels will
    // re-issue fresh `phx_join` messages via `socketOpened()`.
    sendBuffer = []

    let nextTries = previousTries + 1
    let delay = reconnectAfter(nextTries)
    let task = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, !Task.isCancelled else { return }
      if case .waitingToReconnect(_, let tries) = self.connectionState {
        self.openTransport(tries: tries)
      }
    }
    connectionState = .waitingToReconnect(task: task, tries: nextTries)

    for channel in channels { channel.socketClosed() }
    for callback in closeCallbacks { callback() }
  }

  private func makeHeartbeatTask(for transport: any SocketTransport) -> Task<Void, Never> {
    let interval = heartbeatInterval
    return Task { [weak self, weak transport] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard let self, let transport, !Task.isCancelled else { return }
        guard case .connected(let active, let heartbeat, let pending) = self.connectionState,
          active === transport
        else { return }
        if pending != nil {
          // No reply to the last one: the connection is dead even if the OS
          // hasn't noticed. Drop it and reconnect.
          self.didClose(active)
          active.disconnect()
          return
        }
        let ref = self.makeRef()
        self.connectionState = .connected(
          transport: active, heartbeat: heartbeat, pendingHeartbeat: ref)
        self.send(joinRef: nil, ref: ref, topic: "phoenix", event: "heartbeat", payload: [:])
      }
    }
  }

  private func didReceive(_ text: String) {
    guard let data = text.data(using: .utf8),
      let message = try? JSONDecoder().decode(JSONValue.self, from: data),
      let parts = message.arrayValue, parts.count == 5,
      let topic = parts[2].stringValue, let event = parts[3].stringValue
    else { return }
    let joinRef = parts[0].stringValue
    let ref = parts[1].stringValue
    let payload = parts[4]

    if topic == "phoenix", event == "phx_reply", let ref,
      case .connected(let transport, let heartbeat, let pending) = connectionState,
      ref == pending
    {
      connectionState = .connected(transport: transport, heartbeat: heartbeat, pendingHeartbeat: nil)
      return
    }
    for channel in channels where channel.topic == topic {
      channel.receive(event: event, payload: payload, ref: ref, joinRef: joinRef)
    }
  }
}

@MainActor
public final class PhoenixChannel {
  public enum State: Sendable { case closed, joining, joined, errored, leaving }

  private enum Phase {
    case unjoined
    case joining(joinRef: String, timer: Task<Void, Never>, tries: Int)
    case joined(joinRef: String)
    case erroredWaitingForSocket
    case erroredBackoff(timer: Task<Void, Never>, tries: Int)
    case leaving
    case closed

    var publicState: State {
      switch self {
      case .unjoined, .closed: return .closed
      case .joining: return .joining
      case .joined: return .joined
      case .erroredWaitingForSocket, .erroredBackoff: return .errored
      case .leaving: return .leaving
      }
    }

    var joinRef: String? {
      switch self {
      case .joining(let ref, _, _), .joined(let ref): return ref
      default: return nil
      }
    }
  }

  /// The result of each join attempt: the reply's response, or why it failed.
  public typealias JoinReply = Result<JSONValue, OctoroomError>

  public let topic: String
  public var state: State { phase.publicState }
  private let params: @MainActor () -> JSONValue
  private weak var socket: PhoenixSocket?

  private var phase: Phase = .unjoined
  private var joinTimeout: Duration = .seconds(10)
  private var joinHandler: ((JoinReply) -> Void)?
  private var bindings: [String: [(JSONValue) -> Void]] = [:]
  private var errorCallbacks: [() -> Void] = []
  private var closeCallbacks: [() -> Void] = []
  private var pending: [String: Pending] = [:]
  private var bufferedPushes: [BufferedPush] = []
  private var nextOutgoingId = 0

  private final class Pending {
    let event: String
    let continuation: CheckedContinuation<JSONValue, Error>
    var timer: Task<Void, Never>?
    init(event: String, continuation: CheckedContinuation<JSONValue, Error>) {
      self.event = event
      self.continuation = continuation
    }
  }

  private struct BufferedPush {
    let id: Int
    let event: String
    let payload: JSONValue
    let timeout: Duration
    let pending: Pending
  }

  init(topic: String, params: @escaping @MainActor () -> JSONValue, socket: PhoenixSocket) {
    self.topic = topic
    self.params = params
    self.socket = socket
  }

  /// Handles every server push of `event`.
  public func on(_ event: String, _ handler: @escaping (JSONValue) -> Void) {
    bindings[event, default: []].append(handler)
  }

  /// Called when the channel errors: its socket dropped, or the server's
  /// channel process crashed. It rejoins by itself.
  public func onError(_ callback: @escaping () -> Void) { errorCallbacks.append(callback) }

  /// Called when the channel closes: the server stopped it, or `leave()`.
  public func onClose(_ callback: @escaping () -> Void) { closeCallbacks.append(callback) }

  /// Joins, and rejoins whenever the connection comes back. `onReply` gets
  /// the result of every attempt, the first and each rejoin.
  public func join(timeout: Duration = .seconds(10), onReply: @escaping (JoinReply) -> Void) {
    guard case .unjoined = phase else {
      preconditionFailure("join called on \(topic) in phase \(phase)")
    }
    joinTimeout = timeout
    joinHandler = onReply
    sendJoin(tries: 0)
  }

  /// Pushes an event and waits for the server's reply: its response on `ok`,
  /// `OctoroomError.rejected` on `error`. While not joined, the push waits
  /// in a buffer (its timeout running) and goes out once the channel joins.
  public func push(_ event: String, _ payload: JSONValue = [:], timeout: Duration = .seconds(10))
    async throws -> JSONValue
  {
    switch phase {
    case .unjoined, .leaving, .closed:
      throw OctoroomError.channelClosed
    case .joining, .joined, .erroredWaitingForSocket, .erroredBackoff:
      break
    }

    return try await withCheckedThrowingContinuation { continuation in
      let entry = Pending(event: event, continuation: continuation)
      if canPush {
        send(entry, event: event, payload: payload, timeout: timeout)
      } else {
        nextOutgoingId += 1
        let id = nextOutgoingId
        bufferedPushes.append(
          BufferedPush(id: id, event: event, payload: payload, timeout: timeout, pending: entry))
        entry.timer = Task { [weak self] in
          try? await Task.sleep(for: timeout)
          guard let self, !Task.isCancelled,
            let index = self.bufferedPushes.firstIndex(where: { $0.id == id })
          else { return }
          let item = self.bufferedPushes.remove(at: index)
          item.pending.continuation.resume(throwing: OctoroomError.timedOut(event))
        }
      }
    }
  }

  /// Leaves the channel and stops rejoining it.
  public func leave() {
    switch phase {
    case .unjoined, .leaving, .closed:
      return
    case .joined(let joinRef):
      phase = .leaving
      if let socket {
        socket.send(
          joinRef: joinRef, ref: socket.makeRef(), topic: topic, event: "phx_leave", payload: [:])
      }
      close()
    case .joining(_, let timer, _):
      timer.cancel()
      phase = .leaving
      close()
    case .erroredBackoff(let timer, _):
      timer.cancel()
      phase = .leaving
      close()
    case .erroredWaitingForSocket:
      phase = .leaving
      close()
    }
  }

  // MARK: - internal

  private var canPush: Bool {
    if case .joined = phase { return socket?.isConnected ?? false }
    return false
  }

  private func send(_ entry: Pending, event: String, payload: JSONValue, timeout: Duration) {
    guard let socket else {
      entry.continuation.resume(throwing: OctoroomError.channelClosed)
      return
    }
    let ref = socket.makeRef()
    pending[ref] = entry
    entry.timer = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard let self, !Task.isCancelled, let entry = self.pending.removeValue(forKey: ref) else { return }
      entry.continuation.resume(throwing: OctoroomError.timedOut(event))
    }
    socket.send(joinRef: phase.joinRef, ref: ref, topic: topic, event: event, payload: payload)
  }

  private func sendJoin(tries: Int) {
    guard let socket else { return }
    cancelPhaseTimer()
    let ref = socket.makeRef()
    let timeout = joinTimeout
    let timer = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard let self, !Task.isCancelled else { return }
      guard case .joining(let activeRef, _, let attempt) = self.phase, activeRef == ref else { return }
      // Tell the server to drop the late join, if it ever arrives, and try again.
      self.socket?.send(
        joinRef: ref, ref: self.socket?.makeRef(), topic: self.topic, event: "phx_leave", payload: [:])
      self.scheduleRejoin(after: attempt)
      self.joinHandler?(.failure(.timedOut("join")))
    }
    phase = .joining(joinRef: ref, timer: timer, tries: tries)
    socket.send(joinRef: ref, ref: ref, topic: topic, event: "phx_join", payload: params())
  }

  private func scheduleRejoin(after previousTries: Int) {
    cancelPhaseTimer()
    let nextTries = previousTries + 1
    let steps: [Duration] = [.seconds(1), .seconds(2), .seconds(5)]
    let delay = nextTries <= steps.count ? steps[nextTries - 1] : .seconds(10)
    let timer = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, !Task.isCancelled else { return }
      guard case .erroredBackoff(_, let tries) = self.phase,
        self.socket?.isConnected ?? false
      else { return }
      self.sendJoin(tries: tries)
    }
    phase = .erroredBackoff(timer: timer, tries: nextTries)
  }

  private func cancelPhaseTimer() {
    switch phase {
    case .joining(_, let timer, _), .erroredBackoff(let timer, _):
      timer.cancel()
    default:
      break
    }
  }

  private func failPending(_ error: Error) {
    let inFlight = pending
    pending = [:]
    for entry in inFlight.values {
      entry.timer?.cancel()
      entry.continuation.resume(throwing: error)
    }
  }

  func socketOpened() {
    switch phase {
    case .erroredWaitingForSocket:
      sendJoin(tries: 0)
    case .erroredBackoff(let timer, _):
      timer.cancel()
      sendJoin(tries: 0)
    default:
      break
    }
  }

  func socketClosed() {
    switch phase {
    case .erroredBackoff(let timer, _):
      timer.cancel()
      phase = .erroredWaitingForSocket
    case .joining(_, let timer, _):
      timer.cancel()
      phase = .erroredWaitingForSocket
      failPending(OctoroomError.channelClosed)
      for callback in errorCallbacks { callback() }
    case .joined:
      phase = .erroredWaitingForSocket
      failPending(OctoroomError.channelClosed)
      for callback in errorCallbacks { callback() }
    default:
      break
    }
  }

  func receive(event: String, payload: JSONValue, ref: String?, joinRef: String?) {
    let lifecycle = ["phx_close", "phx_error", "phx_join", "phx_reply", "phx_leave"]
    if let joinRef, joinRef != phase.joinRef, lifecycle.contains(event) { return }

    switch event {
    case "phx_reply":
      guard let ref else { return }
      if case .joining(let activeRef, _, _) = phase, ref == activeRef {
        handleJoinReply(payload)
      } else if let entry = pending.removeValue(forKey: ref) {
        entry.timer?.cancel()
        let response = payload["response"] ?? .null
        if payload["status"]?.stringValue == "ok" {
          entry.continuation.resume(returning: response)
        } else {
          let reason = response["reason"]?.stringValue ?? "\(entry.event) failed"
          entry.continuation.resume(throwing: OctoroomError.rejected(reason))
        }
      }
    case "phx_error":
      switch phase {
      case .joining(_, let timer, let tries):
        timer.cancel()
        failPending(OctoroomError.channelClosed)
        scheduleRejoin(after: tries)
        for callback in errorCallbacks { callback() }
      case .joined:
        failPending(OctoroomError.channelClosed)
        scheduleRejoin(after: 0)
        for callback in errorCallbacks { callback() }
      default:
        break
      }
    case "phx_close":
      close()
    default:
      for handler in bindings[event] ?? [] { handler(payload) }
    }
  }

  private func handleJoinReply(_ payload: JSONValue) {
    guard case .joining(let activeRef, let timer, let tries) = phase else { return }
    timer.cancel()
    let response = payload["response"] ?? .null
    if payload["status"]?.stringValue == "ok" {
      phase = .joined(joinRef: activeRef)
      let queued = bufferedPushes
      bufferedPushes = []
      for item in queued {
        item.pending.timer?.cancel()
        send(item.pending, event: item.event, payload: item.payload, timeout: item.timeout)
      }
      joinHandler?(.success(response))
    } else {
      scheduleRejoin(after: tries)
      joinHandler?(.failure(.rejected(response["reason"]?.stringValue ?? "join failed")))
    }
  }

  private func close() {
    if case .closed = phase { return }
    cancelPhaseTimer()
    phase = .closed
    failPending(OctoroomError.channelClosed)
    let queued = bufferedPushes
    bufferedPushes = []
    for item in queued {
      item.pending.timer?.cancel()
      item.pending.continuation.resume(throwing: OctoroomError.channelClosed)
    }
    let callbacks = closeCallbacks
    joinHandler = nil
    bindings = [:]
    errorCallbacks = []
    closeCallbacks = []
    socket?.remove(self)
    for callback in callbacks { callback() }
  }
}

/// The default transport: a `URLSessionWebSocketTask`.
@MainActor
public final class URLSessionSocketTransport: SocketTransport {
  private enum State {
    case idle
    case active(session: URLSession, task: URLSessionWebSocketTask, receiveTask: Task<Void, Never>)
    case closed
  }

  public var onOpen: (() -> Void)?
  public var onMessage: ((String) -> Void)?
  public var onClose: ((Error?) -> Void)?

  private let url: URL
  private var state: State = .idle

  public init(url: URL) {
    self.url = url
  }

  public func connect() {
    guard case .idle = state else { return }
    let delegate = Delegate(owner: self)
    let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    let task = session.webSocketTask(with: url)
    let receiveTask = makeReceiveTask(task)
    state = .active(session: session, task: task, receiveTask: receiveTask)
    task.resume()
  }

  public func send(_ text: String) {
    guard case .active(_, let task, _) = state else { return }
    task.send(.string(text)) { _ in }
  }

  public func disconnect() {
    if case .active(_, let task, _) = state {
      task.cancel(with: .normalClosure, reason: nil)
    }
    finish(nil)
  }

  private func makeReceiveTask(_ task: URLSessionWebSocketTask) -> Task<Void, Never> {
    Task { [weak self] in
      while !Task.isCancelled {
        do {
          let message = try await task.receive()
          guard let self, case .active(_, let active, _) = self.state, active === task else { return }
          switch message {
          case .string(let text): self.onMessage?(text)
          case .data(let data): if let text = String(data: data, encoding: .utf8) { self.onMessage?(text) }
          @unknown default: break
          }
        } catch {
          guard let self, case .active(_, let active, _) = self.state, active === task else { return }
          self.finish(error)
          return
        }
      }
    }
  }

  fileprivate func opened() {
    guard case .active = state else { return }
    onOpen?()
  }

  fileprivate func finish(_ error: Error?) {
    guard case .active(let session, _, let receiveTask) = state else { return }
    state = .closed
    receiveTask.cancel()
    session.invalidateAndCancel()
    let onClose = self.onClose
    self.onOpen = nil
    self.onMessage = nil
    self.onClose = nil
    onClose?(error)
  }

  private final class Delegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    weak var owner: URLSessionSocketTransport?

    @MainActor init(owner: URLSessionSocketTransport) {
      self.owner = owner
    }

    func urlSession(
      _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
      didOpenWithProtocol protocol: String?
    ) {
      Task { @MainActor [weak owner] in owner?.opened() }
    }

    func urlSession(
      _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
      didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
      Task { @MainActor [weak owner] in owner?.finish(nil) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      Task { @MainActor [weak owner] in owner?.finish(error) }
    }
  }
}
