import Foundation
import Observation

// The Octoroom room client, a port of priv/static/octoroom.mjs: same channel
// protocol, same behaviour.
//
// One peer connection to Cloudflare carries what this client publishes
// (sendonly: mic, camera, screen, screen_audio) and every track the server
// pulls into this session. The server decides what this client hears: it
// sends Cloudflare's offers (`renegotiate`), asks for transceivers to be
// closed (`close`), and then says which mid is which track (`tracks`).
// Publishing more later goes through the server's queue too: the server
// asks for an offer (`push`) when it's this session's turn. Signaling is
// serialized: one exchange at a time.
//
// Workers (server-side participants, such as AI agents) this client is
// subscribed to are in `workers`, with `.workers` events when the list
// changes; their events come as `.workerEvent`. `send(to:_:)` messages
// one, and throws `OctoroomError.rejected` with the server's reason:
// "not_allowed" (it doesn't hear this client, or the room said no),
// "no_worker", "too_large" or "rate_limited".
//
// Reconnecting: the server hands out a resume token (refreshed with
// `resume_token`). When the socket reconnects, the channel rejoins with it
// and the server takes this client back as the same participant with the
// same Cloudflare session: the peer connection stays up the whole time, so
// audio keeps flowing. If there was nothing to resume, the client publishes
// again on a new peer connection.

@MainActor
@Observable
public final class RoomClient {
  public enum State: String, Sendable { case idle, joining, joined }

  /// Why the client left: `leave()` was called, the server removed it, or
  /// `join()` failed. Either way it can join again.
  public enum LeaveReason: String, Sendable { case left, closed, failed }

  public enum Event: Sendable {
    case state(State)
    case participants([Participant])
    case roomEvent(RoomEvent)
    /// The workers this client sees changed: the whole list.
    case workers([Worker])
    case workerEvent(WorkerEvent)
    /// The remote tracks changed: read `tracks`.
    case tracks
    /// What this client publishes changed: read `localTracks`.
    case local
    /// The video sources being captured for workers changed.
    case capture(Set<Source>)
    case connection(PeerConnectionState)
    case reconnecting
    case reconnected(resumed: Bool)
    case left(LeaveReason)
    case error(any Error)
  }

  private enum Phase {
    case idle
    case joiningChannel(
      generation: Int, channel: PhoenixChannel,
      continuation: CheckedContinuation<JSONValue, Error>?)
    case openingMedia(generation: Int, channel: PhoenixChannel)
    case connectingMedia(generation: Int, channel: PhoenixChannel)
    case joined(generation: Int, channel: PhoenixChannel)
    case reconnecting(generation: Int, channel: PhoenixChannel)
    case republishing(generation: Int, channel: PhoenixChannel)

    var publicState: State {
      switch self {
      case .idle: return .idle
      case .joiningChannel, .openingMedia, .connectingMedia: return .joining
      case .joined, .reconnecting, .republishing: return .joined
      }
    }

    var channel: PhoenixChannel? {
      switch self {
      case .idle:
        return nil
      case .joiningChannel(_, let ch, _), .openingMedia(_, let ch), .connectingMedia(_, let ch),
        .joined(_, let ch), .reconnecting(_, let ch), .republishing(_, let ch):
        return ch
      }
    }
  }

  /// How long the offer waits for a first ICE candidate. See `connectMedia`.
  public static let iceCandidateWait: Duration = .milliseconds(100)
  public static let connectTimeout: Duration = .seconds(15)
  public static let pushTimeout: Duration = .seconds(30)

  // MARK: observable state

  public private(set) var state: State = .idle
  public private(set) var participantId: String?
  public private(set) var participants: [Participant] = []
  /// The workers this client sees, in the order it learned of them.
  public private(set) var workers: [Worker] = []
  /// Tracks this client receives, in the order they arrived.
  public private(set) var tracks: [RemoteTrack] = []
  /// What this client publishes.
  public private(set) var localTracks: [Source: LocalTrack] = [:]
  public private(set) var connectionState: PeerConnectionState = .new
  public private(set) var isMuted = false
  /// Server-requested capture directives per video source.
  public private(set) var captureDirectives: [Source: CaptureConfig] = [:]
  /// Video sources currently being captured for workers.
  public private(set) var capturing: Set<Source> = []
  /// Whether this client honors server video capture directives.
  public private(set) var captureEnabled: Bool

  // MARK: configuration

  @ObservationIgnored public let socket: PhoenixSocket
  @ObservationIgnored public let topic: String
  @ObservationIgnored public let engine: any MediaEngine
  @ObservationIgnored private let params: JSONValue
  @ObservationIgnored private let providedMedia: [Source: any LocalMediaTrack]?
  @ObservationIgnored private let audio: Bool
  @ObservationIgnored private let video: Bool

  // MARK: internals

  @ObservationIgnored private var phase: Phase = .idle
  @ObservationIgnored private var pc: (any PeerConnection)?
  @ObservationIgnored private var iceServers: [IceServer] = []
  @ObservationIgnored public private(set) var resumeToken: String?
  @ObservationIgnored private var local: [Source: LocalEntry] = [:]
  @ObservationIgnored private var captureTasks: [Source: (config: CaptureConfig, trackId: String, task: Task<Void, Never>)] = [:]
  @ObservationIgnored private var queueTail: Task<Void, Never>?
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var connectionWaiters: [UUID: (PeerConnectionState?) -> Bool] = [:]
  @ObservationIgnored private var subscribers: [UUID: AsyncStream<Event>.Continuation] = [:]

  private final class LocalEntry {
    enum PublishState {
      case pendingInitial
      case publishing(Task<JSONValue, Error>, transceiver: (any Transceiver)?)
      case published(any Transceiver)
    }

    let media: any LocalMediaTrack
    let owned: Bool
    var muted: Bool
    var publishState: PublishState

    var transceiver: (any Transceiver)? {
      switch publishState {
      case .published(let t): return t
      case .publishing(_, let t): return t
      case .pendingInitial: return nil
      }
    }

    var readyTask: Task<JSONValue, Error>? {
      if case .publishing(let task, _) = publishState { return task }
      return nil
    }

    init(
      media: any LocalMediaTrack, owned: Bool, muted: Bool = false,
      publishState: PublishState = .pendingInitial
    ) {
      self.media = media
      self.owned = owned
      self.muted = muted
      self.publishState = publishState
    }
  }

  /// - Parameters:
  ///   - socket: a Phoenix socket; `join()` connects it if it isn't.
  ///   - topic: e.g. "room:lobby".
  ///   - params: passed to the room's `join/2`.
  ///   - engine: the media engine (`WebRTCEngine()` from the Octoroom module).
  ///   - media: publish these instead of opening the mic (and camera).
  ///   - audio: open the microphone on join.
  ///   - video: also open and publish the camera on join.
  public init(
    socket: PhoenixSocket, topic: String, params: JSONValue = [:], engine: any MediaEngine,
    media: [Source: any LocalMediaTrack]? = nil, audio: Bool = true, video: Bool = false,
    capture: Bool = true
  ) {
    self.socket = socket
    self.topic = topic
    self.params = params
    self.engine = engine
    self.providedMedia = media
    self.audio = audio
    self.video = video
    self.captureEnabled = capture
  }

  /// A new stream of this client's events. Each call gets its own stream.
  public func events() -> AsyncStream<Event> {
    let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
    let id = UUID()
    subscribers[id] = continuation
    continuation.onTermination = { [weak self] _ in
      Task { @MainActor in self?.subscribers[id] = nil }
    }
    return stream
  }

  private func emit(_ event: Event) {
    for continuation in subscribers.values { continuation.yield(event) }
  }

  private func setPhase(_ next: Phase) {
    phase = next
    let nextState = next.publicState
    if nextState != state {
      state = nextState
      emit(.state(nextState))
    }
  }

  // MARK: - joining and leaving

  /// Joins the room: opens the mic (and camera), publishes them, and plays
  /// what the server subscribes this client to. Returns the join reply.
  @discardableResult
  public func join() async throws -> JSONValue {
    guard case .idle = phase else {
      throw OctoroomError.invalidState("can't join while \(state)")
    }
    // `leave()` mid-join tears down and bumps the generation: this join
    // then stops at its next step instead of carrying on with a dead client.
    let generation = self.generation

    do {
      socket.connect()
      // A closure, so a rejoin sends the latest resume token.
      let channel = socket.channel(topic) { [weak self] in self?.joinParams() ?? [:] }
      setPhase(.joiningChannel(generation: generation, channel: channel, continuation: nil))
      bind(channel, generation: generation)

      let reply = try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<JSONValue, Error>) in
        guard case .joiningChannel(let gen, let ch, nil) = phase, gen == generation else {
          continuation.resume(throwing: OctoroomError.channelClosed)
          return
        }
        phase = .joiningChannel(generation: gen, channel: ch, continuation: continuation)
        channel.join(timeout: Self.pushTimeout) { [weak self] result in
          guard let self, self.generation == generation else { return }
          switch result {
          case .success(let reply):
            if case .joiningChannel(_, let ch, let cont) = self.phase {
              self.phase = .joiningChannel(generation: generation, channel: ch, continuation: nil)
              cont?.resume(returning: reply)
            } else {
              self.onRejoined(reply, generation: generation)
            }
          case .failure(let error):
            if case .joiningChannel(_, let ch, let cont) = self.phase {
              self.phase = .joiningChannel(generation: generation, channel: ch, continuation: nil)
              cont?.resume(throwing: error)
            }
          }
        }
      }
      try checkCurrent(generation)
      onJoinReply(reply)

      setPhase(.openingMedia(generation: generation, channel: channel))
      try await openLocalMedia(generation)
      try checkCurrent(generation)

      setPhase(.connectingMedia(generation: generation, channel: channel))
      try await connectMedia(generation)
      try checkCurrent(generation)

      setPhase(.joined(generation: generation, channel: channel))
      syncCapture()
      return reply
    } catch {
      if self.generation == generation { teardown(.failed) }
      throw error
    }
  }

  /// Leaves the room and stops what this client captured.
  public func leave() {
    guard case .idle = phase else {
      teardown(.left)
      return
    }
  }

  private func checkCurrent(_ generation: Int, pc expectedPC: (any PeerConnection)? = nil) throws {
    if self.generation != generation { throw OctoroomError.channelClosed }
    if let expectedPC, self.pc !== expectedPC { throw OctoroomError.channelClosed }
  }

  private func joinParams() -> JSONValue {
    guard let token = resumeToken, case .object(var object) = params else { return params }
    object["resume_token"] = .string(token)
    return .object(object)
  }

  private func bind(_ channel: PhoenixChannel, generation: Int) {
    channel.on("renegotiate") { [weak self] p in self?.serially { try await $0.onRenegotiate(p) } }
    channel.on("close") { [weak self] p in self?.serially { try await $0.onClose(p) } }
    channel.on("push") { [weak self] p in self?.serially { try await $0.onPush(p) } }
    channel.on("tracks") { [weak self] p in self?.serially { try $0.onTracks(p) } }
    channel.on("gain") { [weak self] p in
      guard let mid = p["mid"]?.stringValue, let gain = p["gain"]?.doubleValue else { return }
      self?.setGain(mid: mid, gain: gain)
    }
    channel.on("room_event") { [weak self] p in self?.onRoomEvent(p) }
    channel.on("worker") { [weak self] p in self?.onWorker(p) }
    channel.on("worker_event") { [weak self] p in
      guard let worker = p["worker"]?.stringValue, let type = p["type"]?.stringValue else { return }
      let event = WorkerEvent(
        worker: worker, output: p["output"]?.stringValue ?? "", type: type, data: p["data"] ?? [:])
      self?.emit(.workerEvent(event))
    }
    channel.on("capture") { [weak self] p in self?.onCapture(p) }
    channel.on("resume_token") { [weak self] p in
      if let token = p["token"]?.stringValue { self?.resumeToken = token }
    }
    channel.on("republish") { [weak self] _ in
      self?.serially { try await $0.restartMedia(generation) }
    }
    channel.onError { [weak self] in
      guard let self, self.generation == generation else { return }
      switch self.phase {
      case .joined(let gen, let ch), .republishing(let gen, let ch):
        self.setPhase(.reconnecting(generation: gen, channel: ch))
        self.emit(.reconnecting)
      default:
        break
      }
    }
    channel.onClose { [weak self, weak channel] in
      guard let self, let channel, self.phase.channel === channel else { return }
      self.teardown(.closed)
    }
  }

  private func onJoinReply(_ reply: JSONValue) {
    participantId = reply["participant_id"]?.stringValue
    participants = (try? reply["participants"]?.decode([Participant].self)) ?? []
    iceServers = (try? reply["ice_servers"]?.decode([IceServer].self)) ?? []
    resumeToken = reply["resume_token"]?.stringValue
    workers = (try? reply["workers"]?.decode([Worker].self)) ?? []
    captureDirectives = parseCaptureDirectives(reply["capture"])
    emit(.participants(participants))
    emit(.workers(workers))
    syncCapture()
  }

  private func onRejoined(_ reply: JSONValue, generation: Int) {
    guard self.generation == generation else { return }
    onJoinReply(reply)
    // Socket dropped and rejoined while initial join is still opening media or
    // connecting WebRTC: refresh metadata without emitting premature `.reconnected`.
    switch phase {
    case .openingMedia, .connectingMedia, .joiningChannel, .idle:
      return
    case .joined(let gen, let ch), .reconnecting(let gen, let ch), .republishing(let gen, let ch):
      setPhase(.joined(generation: gen, channel: ch))
    }

    let resumed = reply["resumed"]?.boolValue ?? false
    emit(.reconnected(resumed: resumed))
    // A restarted server adopts the session but not the mute flags.
    if resumed {
      for (source, entry) in local where entry.muted {
        Task { _ = try? await self.push("mute", ["source": .string(source.rawValue), "muted": true]) }
      }
    }
    // Nothing to resume (the token expired, or the session was never
    // published): start over as a new participant.
    if !resumed && state == .joined { serially { try await $0.restartMedia(generation) } }
  }

  // The mic (and the camera, with `video`), provided or opened by the engine.
  private func openLocalMedia(_ generation: Int) async throws {
    let owned = providedMedia == nil
    let media: [Source: any LocalMediaTrack]
    if let providedMedia {
      media = providedMedia
    } else {
      media = try await engine.openLocalMedia(audio: audio, video: video)
      // Left while the engine was opening devices (e.g. at a permission prompt).
      if self.generation != generation {
        for track in media.values { track.stop() }
        throw OctoroomError.channelClosed
      }
    }
    for (source, track) in media {
      let muted = source == .mic ? isMuted : false
      if muted { track.isEnabled = false }
      local[source] = LocalEntry(media: track, owned: owned, muted: muted)
    }
    if local.isEmpty { throw OctoroomError.media("nothing to publish: no audio or video track") }
    emitLocal()
  }

  // A peer connection to Cloudflare with every local source published on it.
  private func connectMedia(_ generation: Int) async throws {
    try checkCurrent(generation)
    let pc = try engine.makePeerConnection(iceServers: iceServers)
    self.pc = pc
    pc.onConnectionStateChange = { [weak self, weak pc] state in
      guard let self, let pc, self.pc === pc else { return }
      self.connectionState = state
      self.emit(.connection(state))
      self.connectionWaiters = self.connectionWaiters.filter { !$0.value(state) }
      if state == .failed { self.emit(.error(OctoroomError.connectionFailed("connection failed"))) }
    }

    let entries = Source.allCases.compactMap { source in local[source].map { (source, $0) } }
    for (_, entry) in entries {
      let transceiver = try pc.addTransceiver(sending: entry.media)
      entry.publishState = .published(transceiver)
    }
    let offer = try await pc.createOffer()
    try checkCurrent(generation, pc: pc)
    try await pc.setLocalDescription(.offer, sdp: offer)
    try checkCurrent(generation, pc: pc)
    // Cloudflare is ICE-lite: this client sends the connectivity checks,
    // from whatever candidates it has, to the ones in Cloudflare's answer,
    // and Cloudflare learns this client's address from them. So the offer
    // needn't carry every candidate, and gathering carries on after it's
    // sent. Waiting for gathering to finish cost the full timeout whenever
    // some interface's STUN never answered. The offer waits only for a first
    // candidate, briefly, in case one with none is refused.
    _ = await pc.firstIceCandidate(timeout: Self.iceCandidateWait)
    try checkCurrent(generation, pc: pc)

    var mids: [String: JSONValue] = [:]
    for (source, entry) in entries {
      mids[source.rawValue] = entry.transceiver?.mid.map(JSONValue.string) ?? .null
    }
    let reply = try await push("publish", ["sdp": .string(pc.localSDP ?? ""), "mids": .object(mids)])
    try checkCurrent(generation, pc: pc)
    try await pc.setRemoteDescription(.answer, sdp: reply["sdp"]?.stringValue ?? "")
    try checkCurrent(generation, pc: pc)
    try await peerConnected(pc, timeout: Self.connectTimeout)
    try checkCurrent(generation, pc: pc)
    _ = try await push("connected")
    try checkCurrent(generation, pc: pc)
    for (source, entry) in entries where entry.muted {
      Task { _ = try? await self.push("mute", ["source": .string(source.rawValue), "muted": true]) }
    }
  }

  // The server lost this client's session: publish again on a new one.
  private func restartMedia(_ generation: Int) async throws {
    guard self.generation == generation, !local.isEmpty else { return }
    if let ch = phase.channel {
      setPhase(.republishing(generation: generation, channel: ch))
    }
    clearRemote()
    let waiters = connectionWaiters
    connectionWaiters = [:]
    for waiter in waiters.values { _ = waiter(nil) }
    pc?.close()
    pc = nil
    for entry in local.values { entry.publishState = .pendingInitial }
    do {
      try await connectMedia(generation)
      if self.generation == generation, let ch = phase.channel {
        setPhase(.joined(generation: generation, channel: ch))
        syncCapture()
      }
    } catch {
      if self.generation == generation, let ch = phase.channel {
        setPhase(.joined(generation: generation, channel: ch))
      }
      throw error
    }
  }

  private func peerConnected(_ pc: any PeerConnection, timeout: Duration) async throws {
    switch pc.connectionState {
    case .connected:
      return
    case .failed:
      throw OctoroomError.connectionFailed("connection to Cloudflare failed")
    case .closed:
      throw OctoroomError.channelClosed
    default:
      break
    }

    let id = UUID()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let timeoutTask = Task { [weak self] in
        try? await Task.sleep(for: timeout)
        guard let self, !Task.isCancelled, self.connectionWaiters.removeValue(forKey: id) != nil else { return }
        continuation.resume(throwing: OctoroomError.timedOut("connection to Cloudflare"))
      }

      // Returns true when it has resumed the continuation; it's removed then.
      connectionWaiters[id] = { state in
        switch state {
        case .connected:
          timeoutTask.cancel()
          continuation.resume()
        case .failed:
          timeoutTask.cancel()
          continuation.resume(throwing: OctoroomError.connectionFailed("connection to Cloudflare failed"))
        case .closed, nil:
          timeoutTask.cancel()
          continuation.resume(throwing: OctoroomError.channelClosed)
        default:
          return false
        }
        return true
      }
    }
  }

  private func clearRemote() {
    tracks = []
    emit(.tracks)
  }

  private func teardown(_ reason: LeaveReason) {
    if case .idle = phase { return }
    let channel = phase.channel
    let joinContinuation: CheckedContinuation<JSONValue, Error>?
    if case .joiningChannel(_, _, let cont) = phase {
      joinContinuation = cont
    } else {
      joinContinuation = nil
    }

    generation += 1
    queueTail = nil
    setPhase(.idle)

    joinContinuation?.resume(throwing: OctoroomError.channelClosed)
    let waiters = connectionWaiters
    connectionWaiters = [:]
    for waiter in waiters.values { _ = waiter(nil) }

    clearRemote()
    captureDirectives = [:]
    stopAllCaptures()
    pc?.close()
    pc = nil
    connectionState = .new
    for entry in local.values where entry.owned { entry.media.stop() }
    local = [:]
    emitLocal()
    if reason != .closed { channel?.leave() }
    participants = []
    workers = []
    participantId = nil
    iceServers = []
    resumeToken = nil
    isMuted = false
    emit(.participants([]))
    emit(.workers([]))
    emit(.left(reason))
    if reason == .closed { emit(.error(OctoroomError.removed)) }
  }

  // MARK: - publishing

  /// Mutes or unmutes the mic.
  public func setMuted(_ muted: Bool) {
    isMuted = muted
    mute(.mic, muted)
  }

  /// Mutes or unmutes a published source. The track keeps its transceiver
  /// and keeps sending (silence, or black frames), so nothing renegotiates;
  /// other participants see `participant.track(source)?.muted`.
  public func mute(_ source: Source, _ muted: Bool) {
    guard let entry = local[source] else { return }
    entry.muted = muted
    entry.media.isEnabled = !muted
    if source == .mic { isMuted = muted }
    if state == .joined {
      Task { _ = try? await self.push("mute", ["source": .string(source.rawValue), "muted": .bool(muted)]) }
    }
    emitLocal()
    syncCapture()
  }

  /// Turns the camera on: a track you give, or one the engine opens.
  public func startCamera(_ track: (any LocalMediaTrack)? = nil) async throws {
    if let track { return try await publish([.camera: track]) }
    guard state == .joined else { throw OctoroomError.invalidState("can't publish while \(state)") }
    guard local[.camera] == nil else { throw OctoroomError.invalidState("camera is already published") }
    let generation = self.generation
    let camera = try await engine.openCamera()
    if self.generation != generation || state != .joined || local[.camera] != nil {
      camera.stop()
      throw OctoroomError.invalidState(
        state != .joined ? "can't publish while \(state)" : "camera is already published")
    }
    try await publish([.camera: camera], owned: true)
  }

  /// Publishes tracks by source, e.g. `[.camera: track]`, after joining.
  /// With `owned`, the tracks are stopped when unpublished.
  public func publish(_ tracks: [Source: any LocalMediaTrack], owned: Bool = false) async throws {
    guard state == .joined else { throw OctoroomError.invalidState("can't publish while \(state)") }
    if let taken = tracks.keys.first(where: { local[$0] != nil }) {
      throw OctoroomError.invalidState("\(taken.rawValue) is already published")
    }

    let sources = Source.allCases.filter { tracks[$0] != nil }
    let request = Task { try await self.push("publish_tracks", ["sources": .array(sources.map { .string($0.rawValue) })]) }
    for source in sources {
      local[source] = LocalEntry(
        media: tracks[source]!, owned: owned, publishState: .publishing(request, transceiver: nil))
    }
    emitLocal()

    do {
      _ = try await request.value
      for source in sources {
        if let entry = local[source], case .publishing(let task, let t) = entry.publishState, task == request {
          entry.publishState = t.map { .published($0) } ?? .pendingInitial
        }
      }
      syncCapture()
    } catch {
      // The session is being published again from scratch, these included.
      if case .rejected("republishing") = error as? OctoroomError {
        for source in sources {
          if let entry = local[source], entry.readyTask == request {
            entry.publishState = .pendingInitial
          }
        }
        syncCapture()
        return
      }
      for source in sources {
        guard let entry = local[source], entry.readyTask == request else { continue }
        local[source] = nil
        if owned { entry.media.stop() }
      }
      emitLocal()
      throw error
    }
  }

  /// Stops publishing a source: everyone's pulls of it close, then its transceiver does.
  public func stop(_ source: Source) async {
    guard let entry = local[source] else { return }
    _ = try? await entry.readyTask?.value
    guard local[source] === entry else { return }
    // Stop sending now (and turn the camera light off); the server closes
    // the transceiver once nobody pulls the track any more.
    entry.transceiver?.clearSenderTrack()
    if entry.owned { entry.media.stop() }
    local[source] = nil
    emitLocal()
    syncCapture()
    if state == .joined { _ = try? await push("unpublish", ["source": .string(source.rawValue)]) }
  }

  private func emitLocal() {
    var result: [Source: LocalTrack] = [:]
    for (source, entry) in local {
      result[source] = LocalTrack(source: source, media: entry.media, muted: entry.muted)
    }
    localTracks = result
    emit(.local)
  }

  /// Audio levels (0...1) per remote participant, per worker output track, and for the local mic.
  public func levels() async -> AudioLevels {
    var result = AudioLevels()
    guard let pc else { return result }
    let micId = local[.mic]?.media.id
    for entry in await pc.stats() where entry.kind == "audio" {
      if entry.type == "inbound-rtp", let mid = entry.mid,
        let track = tracks.first(where: { $0.mid == mid })
      {
        if track.source == .mic, let participantId = track.participantId {
          result.remote[participantId] = entry.audioLevel ?? 0
        } else if track.source == nil {
          result.workers[track.info.track] = entry.audioLevel ?? 0
        }
      } else if entry.type == "media-source", entry.trackIdentifier == micId {
        result.local = entry.audioLevel ?? 0
      }
    }
    return result
  }

  // MARK: - signaling

  private func serially(_ fn: @escaping (RoomClient) async throws -> Void) {
    let previous = queueTail
    let generation = self.generation
    queueTail = Task { [weak self] in
      await previous?.value
      guard let self, self.generation == generation else { return }
      do {
        try await fn(self)
      } catch {
        if self.generation == generation { self.emit(.error(error)) }
      }
    }
  }

  private func requirePC() throws -> any PeerConnection {
    guard let pc else { throw OctoroomError.invalidState("no peer connection") }
    return pc
  }

  private func onRenegotiate(_ p: JSONValue) async throws {
    let pc = try requirePC()
    try await pc.setRemoteDescription(.offer, sdp: p["sdp"]?.stringValue ?? "")
    try await pc.setLocalDescription(.answer, sdp: try await pc.createAnswer())
    _ = try await push("answer", ["op_id": p["op_id"] ?? .null, "sdp": .string(pc.localSDP ?? "")])
  }

  // The server's turn for this client to publish more: add the sources'
  // transceivers and offer them.
  private func onPush(_ p: JSONValue) async throws {
    let pc = try requirePC()
    let sources = (p["sources"]?.arrayValue ?? []).compactMap { $0.stringValue }
    var added: [(String, any Transceiver)] = []
    for name in sources {
      let source = Source(rawValue: name)
      let entry = source.flatMap { local[$0] }
      // Stopped while queued: publish nothing and let the server unpublish it.
      let transceiver: any Transceiver
      if let entry, entry.media.isLive {
        transceiver = try pc.addTransceiver(sending: entry.media)
      } else {
        transceiver = try pc.addTransceiver(kind: source?.kind ?? .audio)
      }
      if let entry {
        if case .publishing(let req, _) = entry.publishState {
          entry.publishState = .publishing(req, transceiver: transceiver)
        } else {
          entry.publishState = .published(transceiver)
        }
      }
      added.append((name, transceiver))
    }

    do {
      try await pc.setLocalDescription(.offer, sdp: try await pc.createOffer())
      var mids: [String: JSONValue] = [:]
      for (name, t) in added { mids[name] = t.mid.map(JSONValue.string) ?? .null }
      let reply = try await push(
        "push_offer",
        ["op_id": p["op_id"] ?? .null, "sdp": .string(pc.localSDP ?? ""), "mids": .object(mids)])
      try await pc.setRemoteDescription(.answer, sdp: reply["sdp"]?.stringValue ?? "")
    } catch {
      if pc.signalingState == .haveLocalOffer { try? await pc.setLocalDescription(.rollback, sdp: "") }
      for (name, t) in added {
        t.stop()
        if let source = Source(rawValue: name), let entry = local[source],
          case .publishing(let req, _) = entry.publishState
        {
          entry.publishState = .publishing(req, transceiver: nil)
        }
      }
      throw error
    }
    // The server pulls them for others once they flow.
    _ = try await push("connected")
    for (name, _) in added {
      if let source = Source(rawValue: name), let entry = local[source], entry.muted {
        Task { _ = try? await self.push("mute", ["source": .string(source.rawValue), "muted": true]) }
      }
    }
    syncCapture()
  }

  private func onClose(_ p: JSONValue) async throws {
    let pc = try requirePC()
    let mids = Set((p["mids"]?.arrayValue ?? []).compactMap { $0.stringValue })
    for t in pc.transceivers where t.mid.map(mids.contains) ?? false { t.stop() }
    try await pc.setLocalDescription(.offer, sdp: try await pc.createOffer())
    let reply = try await push("close_offer", ["op_id": p["op_id"] ?? .null, "sdp": .string(pc.localSDP ?? "")])
    try await pc.setRemoteDescription(.answer, sdp: reply["sdp"]?.stringValue ?? "")
  }

  private func onTracks(_ p: JSONValue) throws {
    var added = try p["added"]?.decode([TrackInfo].self) ?? []
    var removed = Set((p["removed"]?.arrayValue ?? []).compactMap { $0.stringValue })

    // After a reconnect the server sends everything this client hears: drop
    // what it didn't mention, and keep what's unchanged playing as it is.
    if p["reset"]?.boolValue == true {
      let now = Dictionary(added.map { ($0.mid, $0) }, uniquingKeysWith: { _, last in last })
      removed = Set(tracks.filter { now[$0.mid]?.track != $0.info.track }.map(\.mid))
      added = added.filter { info in tracks.first(where: { $0.mid == info.mid })?.info.track != info.track }
    }

    var next = tracks.filter { !removed.contains($0.mid) }
    let transceivers = pc?.transceivers ?? []
    for info in added {
      guard let media = transceivers.first(where: { $0.mid == info.mid })?.receiverTrack else { continue }
      // Audio plays by itself; video is for the app to show.
      if info.kind == .audio { media.setVolume(info.gain) }
      next.removeAll { $0.mid == info.mid }
      next.append(RemoteTrack(info: info, media: media))
    }
    tracks = next
    emit(.tracks)
  }

  private func setGain(mid: String, gain: Double) {
    guard let index = tracks.firstIndex(where: { $0.mid == mid }) else { return }
    var info = tracks[index].info
    info.gain = gain
    let media = tracks[index].media
    if info.kind == .audio { media.setVolume(gain) }
    tracks[index] = RemoteTrack(info: info, media: media)
    emit(.tracks)
  }

  private func onRoomEvent(_ p: JSONValue) {
    guard let type = p["type"]?.stringValue,
      let participant = try? p["participant"]?.decode(Participant.self)
    else { return }
    switch type {
    case "joined":
      participants = participants.filter { $0.id != participant.id } + [participant]
    case "left":
      participants = participants.filter { $0.id != participant.id }
    default:
      participants = participants.map { $0.id == participant.id ? participant : $0 }
    }
    emit(.roomEvent(RoomEvent(type: type, participant: participant)))
    emit(.participants(participants))
  }

  // A worker this client now sees, no longer sees, or whose presence
  // changed. An "added" for one it already has replaces it; an "updated"
  // for one it doesn't is ignored.
  private func onWorker(_ p: JSONValue) {
    guard let op = p["op"]?.stringValue, let id = p["worker"]?["id"]?.stringValue else { return }
    let index = workers.firstIndex { $0.id == id }
    switch (op, index) {
    case ("removed", .some(let i)):
      workers.remove(at: i)
    case ("removed", nil), ("updated", nil):
      return
    default:
      guard let worker = try? p["worker"]?.decode(Worker.self) else { return }
      if let i = index { workers[i] = worker } else { workers.append(worker) }
    }
    emit(.workers(workers))
  }

  /// Sends `payload` (an object) to worker `workerId`'s `handle_info/2`.
  /// Returns once the worker has it; throws `OctoroomError.rejected` with
  /// the server's reason.
  @discardableResult
  public func send(to workerId: String, _ payload: JSONValue) async throws -> JSONValue {
    try await push("worker_message", ["worker": .string(workerId), "payload": payload])
  }

  /// Enables or pauses client-side video frame capture for workers.
  public func setCaptureEnabled(_ enabled: Bool) {
    guard captureEnabled != enabled else { return }
    captureEnabled = enabled
    syncCapture()
  }

  private func onCapture(_ p: JSONValue) {
    captureDirectives = parseCaptureDirectives(p)
    syncCapture()
  }

  private func parseCaptureDirectives(_ payload: JSONValue?) -> [Source: CaptureConfig] {
    guard case .object(let raw) = payload?["sources"] else { return [:] }
    var result: [Source: CaptureConfig] = [:]
    for (key, value) in raw {
      guard let source = Source(rawValue: key), source.kind == .video,
        let config = try? value.decode(CaptureConfig.self), config.fps > 0
      else { continue }
      result[source] = config
    }
    return result
  }

  private func syncCapture() {
    var desired: [Source: (config: CaptureConfig, entry: LocalEntry)] = [:]
    if state == .joined && captureEnabled {
      for (source, config) in captureDirectives {
        guard let entry = local[source], !entry.muted, entry.media.isLive else { continue }
        desired[source] = (config, entry)
      }
    }

    for (source, current) in captureTasks {
      if let want = desired[source],
        want.config == current.config,
        want.entry.media.id == current.trackId
      {
        continue
      }
      current.task.cancel()
      captureTasks[source] = nil
    }

    for (source, want) in desired where captureTasks[source] == nil {
      let config = want.config
      let track = want.entry.media
      let generation = self.generation
      let intervalMs = max(200, Int((1000.0 / config.fps).rounded()))
      let task = Task { [weak self] in
        while !Task.isCancelled {
          guard let self, self.generation == generation else { return }
          guard let entry = self.local[source], entry.media.isLive else {
            self.syncCapture()
            return
          }
          if !entry.muted,
            let frame = await track.snapshot(
              maxDimension: config.maxDimension, quality: config.quality)
          {
            guard !Task.isCancelled, self.generation == generation else { return }
            var body: [String: JSONValue] = [
              "source": .string(source.rawValue),
              "mime_type": .string(frame.mimeType),
              "data": .string(frame.data.base64EncodedString()),
            ]
            if let w = frame.width { body["width"] = .number(Double(w)) }
            if let h = frame.height { body["height"] = .number(Double(h)) }
            _ = try? await self.push("video_frame", .object(body))
          }
          try? await Task.sleep(for: .milliseconds(intervalMs))
        }
      }
      captureTasks[source] = (config, track.id, task)
    }

    let next = Set(captureTasks.keys)
    if next != capturing {
      capturing = next
      emit(.capture(next))
    }
  }

  private func stopAllCaptures() {
    for (_, current) in captureTasks { current.task.cancel() }
    captureTasks = [:]
    if !capturing.isEmpty {
      capturing = []
      emit(.capture([]))
    }
  }

  private func push(_ event: String, _ payload: JSONValue = [:]) async throws -> JSONValue {
    guard let channel = phase.channel else { throw OctoroomError.channelClosed }
    return try await channel.push(event, payload, timeout: Self.pushTimeout)
  }
}
