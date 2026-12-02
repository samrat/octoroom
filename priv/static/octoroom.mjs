// Octoroom browser client.
//
//   import {RoomClient} from "octoroom"
//
//   const room = new RoomClient({socket, topic: `room:${id}`, params: {name}})
//   room.on("participants", (list) => render(list))
//   room.on("tracks", (tracks) => render(tracks))   // video: element.srcObject = track.stream
//   await room.join()   // asks for the mic, publishes it, plays what the server subscribes
//   room.setMuted(true)
//   await room.startCamera()          // or new RoomClient({..., video: true})
//   await room.shareScreen()
//   room.mute("camera", true)         // sends black frames; nothing renegotiates
//   await room.stop("camera")
//   await room.leave()
//
// One RTCPeerConnection to Cloudflare carries what this client publishes
// (sendonly: mic, camera, screen, screen_audio) and every track the server
// pulls into this session. The server decides what this client hears: it
// sends Cloudflare's offers (`renegotiate`), asks for transceivers to be
// closed (`close`), and then says which mid is which track (`tracks`).
// Publishing more later goes through the server's queue too: the server
// asks for an offer (`push`) when it's this session's turn. Signaling is
// serialized: one exchange at a time.
//
// Remote audio plays by itself. Remote video is for the app to show: each
// entry of `tracks()` (and of the "tracks" event) has `kind` ("audio" or
// "video"), `source` ("mic", "camera", "screen", "screen_audio", or null
// for a worker's output), `participant_id` and a `stream` to put in a
// <video>'s srcObject. Whether a participant's camera is muted is in
// `participants`: `participant.tracks.camera.muted`.
//
// Workers (server-side participants, such as AI agents) this client is
// subscribed to are in `workers`, and the "workers" event gives the list
// when it changes: each is {id, outputs, data, state, attributes}, where
// `state` and `attributes` are whatever the worker set. Its events come as
// "worker_event" ({worker, output, type, data}). To message one:
//
//   room.on("workers", (list) => render(list))
//   room.on("worker_event", ({worker, type, data}) => ...)
//   await room.send("assistant", {text: "add Acme to the sheet"})
//
// send() rejects with the server's reason: "not_allowed" (the worker
// doesn't hear this client, or the room said no), "no_worker",
// "too_large" or "rate_limited".
//
// Reconnecting: the server hands out a resume token (refreshed with
// `resume_token`). When the Phoenix socket reconnects, the channel rejoins
// with it and the server takes this client back as the same participant
// with the same Cloudflare session, even after a server restart: the peer
// connection stays up the whole time, so audio keeps flowing. If there was
// nothing to resume, the client publishes again on a new peer connection.
// Events: "reconnecting", "reconnected" ({resumed}).
//
// Join timing: once connected, the "timings" event gives what each step
// took, in ms: `join_ms` (the channel join), `media_ms` (getUserMedia,
// including any permission prompt), `ice_ms` (waiting for a first ICE
// candidate, with `ice_timed_out` when none came), `publish_ms` (the server creating the session and
// pushing the tracks) and `connect_ms` (ICE and DTLS to Cloudflare). They go
// to the server too, which reports them as telemetry (`Octoroom.Telemetry`).

// How long the offer waits for a first ICE candidate. See connectMedia.
const ICE_CANDIDATE_WAIT_MS = 100
const CONNECT_TIMEOUT_MS = 15_000
const PUSH_TIMEOUT_MS = 30_000

export class RoomClient {
  /**
   * @param {object} options
   * @param {import("phoenix").Socket} options.socket a connected Phoenix socket
   * @param {string} options.topic e.g. "room:lobby"
   * @param {object} [options.params] passed to the room's join/2
   * @param {MediaStream} [options.stream] publish this instead of asking for the mic; its
   *   video track, if it has one, is published as the camera
   * @param {MediaTrackConstraints|boolean} [options.audio] getUserMedia audio constraints
   * @param {MediaTrackConstraints|boolean} [options.video] also publish the camera on join
   */
  constructor({
    socket,
    topic,
    params = {},
    stream = null,
    audio = true,
    video = false,
    capture = true,
    captureFrame = null,
  }) {
    this.socket = socket
    this.topic = topic
    this.params = params
    this.providedStream = stream
    this.audioConstraints = audio
    this.videoConstraints = video
    this.captureEnabled = capture !== false
    this.captureFrameFn = captureFrame
    this.listeners = {}
    this.participants = []
    this.workers = []
    this.captureDirectives = {}
    this.captures = new Map() // source => {timer, inFlight, config, track, cleanup}
    this.capturing = []
    this.participantId = null
    this.iceServers = null
    this.muted = false
    this.remote = new Map() // mid => {mid, track, kind, source, participant_id, gain, stream, element}
    // What this client publishes: source => {track, owned, muted, transceiver, ready}.
    this.local = new Map()
    this.queue = Promise.resolve()
    // Public state: "idle" | "joining" | "joined".
    // Internal phase: "idle" | "joining_channel" | "opening_media" |
    //   "connecting_media" | "joined" | "reconnecting" | "republishing".
    this.phase = "idle"
    this.state = "idle"
    this.resumeToken = null
    this.sessionAbort = null
    // Bumped by every teardown, so a join or queued op from a prior session stops.
    this.generation = 0
  }

  on(event, fn) {
    ;(this.listeners[event] ||= []).push(fn)
    return () => (this.listeners[event] = this.listeners[event].filter((f) => f !== fn))
  }

  emit(event, payload) {
    for (const fn of this.listeners[event] || []) {
      try {
        fn(payload)
      } catch (error) {
        console.error(error)
      }
    }
  }

  setPhase(phase) {
    this.phase = phase
    const nextState = phase === "idle" ? "idle" : phase === "joining_channel" || phase === "opening_media" || phase === "connecting_media" ? "joining" : "joined"
    if (nextState !== this.state) {
      this.state = nextState
      this.emit("state", nextState)
    }
  }

  setState(state) {
    this.setPhase(state)
  }

  async join() {
    if (this.phase !== "idle") throw new Error(`can't join while ${this.state}`)
    const generation = this.generation
    const abort = new AbortController()
    this.sessionAbort = abort
    this.setPhase("joining_channel")
    // leave() mid-join rejects the step this join is waiting on, so it
    // settles now rather than when that step times out, and doesn't tear
    // down again (possibly a newer join).
    const left = new Promise((_, reject) => {
      this.abortJoin = (reason = "left while joining") => reject(new Error(reason))
    })
    const step = (promise) => {
      promise.catch(() => {})
      return Promise.race([promise, left])
    }

    try {
      // A function, so a rejoin sends the latest resume token.
      const channel = this.socket.channel(this.topic, () =>
        this.resumeToken ? {...this.params, resume_token: this.resumeToken} : this.params,
      )
      this.channel = channel
      channel.on("renegotiate", (p) => this.serially(() => this.onRenegotiate(p)))
      channel.on("close", (p) => this.serially(() => this.onClose(p)))
      channel.on("push", (p) => this.serially(() => this.onPush(p)))
      channel.on("tracks", (p) => this.serially(() => this.onTracks(p)))
      channel.on("gain", ({mid, gain}) => this.setGain(mid, gain))
      channel.on("room_event", (event) => this.onRoomEvent(event))
      channel.on("worker", (event) => this.onWorker(event))
      channel.on("worker_event", (event) => this.emit("worker_event", event))
      channel.on("capture", (payload) => this.onCapture(payload))
      channel.on("resume_token", ({token}) => (this.resumeToken = token))
      channel.on("republish", () => this.serially(() => this.restartMedia(generation)))
      channel.onError(() => {
        if (this.generation !== generation) return
        if (this.phase === "joined" || this.phase === "republishing") {
          this.setPhase("reconnecting")
          this.emit("reconnecting")
        }
      })
      channel.onClose(() => this.channel === channel && this.teardown("closed"))

      const joinStarted = performance.now()
      const reply = await step(new Promise((resolve, reject) => {
        channel
          .join(PUSH_TIMEOUT_MS)
          // Phoenix runs these again on every rejoin.
          .receive("ok", (reply) => {
            if (this.generation !== generation) return
            if (this.phase === "joining_channel") resolve(reply)
            else this.onRejoined(reply, generation)
          })
          .receive("error", (r) => this.phase === "joining_channel" && reject(new Error(r?.reason || "join failed")))
          .receive("timeout", () => this.phase === "joining_channel" && reject(new Error("join timed out")))
      }))
      if (this.generation !== generation) throw new Error("left while joining")
      this.onJoinReply(reply)
      const mediaStarted = performance.now()

      this.setPhase("opening_media")
      await step(this.openLocalMedia(generation))
      if (this.generation !== generation) throw new Error("left while joining")

      this.setPhase("connecting_media")
      await step(
        this.connectMedia(generation, {
          join_ms: mediaStarted - joinStarted,
          media_ms: performance.now() - mediaStarted,
        }),
      )
      if (this.generation !== generation) throw new Error("left while joining")
      this.abortJoin = null
      // Closing the tab looks like a dropped connection, which the server
      // holds for a while in case it comes back: say goodbye instead. On
      // beforeunload, because by pagehide the Phoenix socket's own pagehide
      // listener (added first, when the socket was made) has usually closed
      // the connection, and the leave never goes out. pagehide still leaves,
      // for browsers without beforeunload (iOS Safari) and for a page that
      // asked the user to confirm leaving: that unload may be cancelled.
      this.onPageHide = (event) => (event.type === "pagehide" || !event.defaultPrevented) && this.leave()
      window.addEventListener("beforeunload", this.onPageHide)
      window.addEventListener("pagehide", this.onPageHide)
      this.setPhase("joined")
      this.syncCapture()
      return reply
    } catch (error) {
      if (this.generation === generation) this.teardown("failed")
      throw error
    }
  }

  onJoinReply(reply) {
    this.participantId = reply.participant_id
    this.participants = reply.participants
    this.iceServers = reply.ice_servers
    this.resumeToken = reply.resume_token
    this.workers = reply.workers || []
    this.captureDirectives = reply.capture?.sources || {}
    this.emit("participants", this.participants)
    this.emit("workers", this.workers)
    this.syncCapture()
  }

  // The mic (and the camera, with `video`) from the provided stream or
  // getUserMedia, asking for both at once so the browser prompts once.
  async openLocalMedia(generation) {
    let stream = this.providedStream
    let owned = false
    if (!stream) {
      const video = this.videoConstraints || false
      stream = await navigator.mediaDevices.getUserMedia({audio: this.audioConstraints, video})
      owned = true
      // Left at the permission prompt: turn the devices back off.
      if (this.generation !== generation) {
        stream.getTracks().forEach((t) => t.stop())
        throw new Error("left while joining")
      }
    }
    this.stream = stream
    const [audio] = stream.getAudioTracks()
    const [video] = stream.getVideoTracks()
    if (audio) {
      audio.enabled = !this.muted
      this.local.set("mic", {track: audio, owned, muted: this.muted})
    }
    if (video) this.local.set("camera", {track: video, owned, muted: false})
    if (this.local.size === 0) throw new Error("nothing to publish: no audio or video track")
    this.emit("local", this.localTracks())
  }

  onRejoined(reply, generation = this.generation) {
    if (this.generation !== generation) return
    this.onJoinReply(reply)
    // Socket dropped and rejoined before initial media connection finished:
    // keep the refreshed join metadata without emitting a premature "reconnected".
    if (this.phase === "opening_media" || this.phase === "connecting_media") return

    this.setPhase("joined")
    this.emit("reconnected", {resumed: reply.resumed})
    // A restarted server adopts the session but not the mute flags.
    if (reply.resumed) {
      for (const [source, entry] of this.local) {
        if (entry.muted) this.push("mute", {source, muted: true}).catch(() => {})
      }
    }
    // Nothing to resume (the token expired, or the session was never
    // published): start over as a new participant.
    if (!reply.resumed && this.state === "joined") {
      this.serially(() => this.restartMedia(generation))
    }
  }

  // A peer connection to Cloudflare with every local source published on it.
  // `timings` (ms) are what the join measured before this; with this
  // function's own, they go to the server with `connected` and to the app as
  // a "timings" event.
  async connectMedia(generation = this.generation, timings = {}) {
    const assertCurrent = (pc) => {
      if (this.generation !== generation || (pc && this.pc !== pc)) {
        throw new Error("left while joining")
      }
    }
    assertCurrent()
    const signal = this.sessionAbort?.signal
    const pc = new RTCPeerConnection({iceServers: this.iceServers, bundlePolicy: "max-bundle"})
    this.pc = pc
    pc.onconnectionstatechange = () => {
      if (this.pc !== pc) return
      this.emit("connection", pc.connectionState)
      if (pc.connectionState === "failed") this.emit("error", new Error("connection failed"))
    }

    const entries = [...this.local]
    for (const [, entry] of entries) entry.transceiver = addSender(pc, entry.track)
    let mark = performance.now()
    const lap = () => {
      const now = performance.now()
      const ms = Math.round(now - mark)
      mark = now
      return ms
    }
    const offer = await pc.createOffer()
    assertCurrent(pc)
    await pc.setLocalDescription(offer)
    assertCurrent(pc)
    // Cloudflare is ICE-lite: this browser sends the connectivity checks,
    // from whatever candidates it has, to the ones in Cloudflare's answer,
    // and Cloudflare learns this browser's address from them. So the offer
    // needn't carry every candidate (Cloudflare takes no trickle ICE, but
    // needs none), and gathering carries on after it's sent: STUN and TURN
    // candidates found later are still used. Waiting for gathering to finish
    // cost the full timeout on every join, as some interface's STUN never
    // answers. The offer waits only for a first candidate, briefly, in case
    // one with none is refused.
    const candidate = await firstCandidate(pc, ICE_CANDIDATE_WAIT_MS, signal)
    assertCurrent(pc)
    timings = {...roundAll(timings), ice_ms: lap(), ice_timed_out: !candidate}

    const mids = Object.fromEntries(entries.map(([source, entry]) => [source, entry.transceiver.mid]))
    const {sdp} = await this.push("publish", {sdp: pc.localDescription.sdp, mids})
    assertCurrent(pc)
    timings.publish_ms = lap()
    await pc.setRemoteDescription({type: "answer", sdp})
    assertCurrent(pc)
    await peerConnected(pc, CONNECT_TIMEOUT_MS, signal)
    assertCurrent(pc)
    timings.connect_ms = lap()
    await this.push("connected", {timings})
    assertCurrent(pc)
    this.emit("timings", timings)
    for (const [source, entry] of entries) {
      if (entry.muted) this.push("mute", {source, muted: true}).catch(() => {})
    }
  }

  // The server lost this client's session: publish again on a new one.
  async restartMedia(generation = this.generation) {
    if (this.generation !== generation || this.local.size === 0) return
    this.setPhase("republishing")
    this.clearRemote()
    this.pc?.close()
    this.pc = null
    try {
      await this.connectMedia(generation)
      if (this.generation === generation) {
        this.setPhase("joined")
        this.syncCapture()
      }
    } catch (error) {
      if (this.generation === generation) this.setPhase("joined")
      throw error
    }
  }

  clearRemote() {
    for (const info of this.remote.values()) removeElement(info.element)
    this.remote.clear()
    this.emit("tracks", [])
  }

  async leave() {
    if (this.state === "idle") return
    this.teardown("left")
  }

  /** Mutes or unmutes the mic. */
  setMuted(muted) {
    this.muted = muted
    if (this.local.has("mic")) this.mute("mic", muted)
    else this.stream?.getAudioTracks().forEach((t) => (t.enabled = !muted))
  }

  /**
   * Mutes or unmutes a published source. The track keeps its transceiver
   * and keeps sending (silence, or black frames), so nothing renegotiates;
   * other participants see `tracks[source].muted`.
   */
  mute(source, muted) {
    const entry = this.local.get(source)
    if (!entry) return
    entry.muted = muted
    entry.track.enabled = !muted
    if (source === "mic") this.muted = muted
    if (this.state === "joined") this.push("mute", {source, muted}).catch(() => {})
    this.emit("local", this.localTracks())
    this.syncCapture()
  }

  /** Turns the camera on: a track you give, or one from getUserMedia with these constraints. */
  async startCamera(trackOrConstraints = true) {
    if (trackOrConstraints instanceof MediaStreamTrack) return this.publish({camera: trackOrConstraints})
    if (this.state !== "joined") throw new Error(`can't publish while ${this.state}`)
    if (this.local.has("camera")) throw new Error("camera is already published")
    const generation = this.generation
    const stream = await navigator.mediaDevices.getUserMedia({video: trackOrConstraints})
    if (this.generation !== generation || this.state !== "joined" || this.local.has("camera")) {
      stream.getTracks().forEach((t) => t.stop())
      throw new Error(this.state !== "joined" ? `can't publish while ${this.state}` : "camera is already published")
    }
    return this.publish({camera: stream.getVideoTracks()[0]}, {owned: true})
  }

  /**
   * Shares a screen, window or tab (the browser asks which). Its audio, when
   * the browser offers it, is published as `screen_audio`. Stopping from the
   * browser's own "Stop sharing" button unpublishes both.
   */
  async shareScreen(options = {video: true, audio: true}) {
    if (this.state !== "joined") throw new Error(`can't publish while ${this.state}`)
    if (this.local.has("screen")) throw new Error("screen is already published")
    const generation = this.generation
    const stream = await navigator.mediaDevices.getDisplayMedia(options)
    if (this.generation !== generation || this.state !== "joined" || this.local.has("screen")) {
      stream.getTracks().forEach((t) => t.stop())
      throw new Error(this.state !== "joined" ? `can't publish while ${this.state}` : "screen is already published")
    }
    const [video] = stream.getVideoTracks()
    const [audio] = stream.getAudioTracks()
    const tracks = audio ? {screen: video, screen_audio: audio} : {screen: video}
    video.addEventListener("ended", () => {
      if (this.generation !== generation || this.local.get("screen")?.track !== video) return
      this.stop("screen").catch(() => {})
      if (audio && this.local.get("screen_audio")?.track === audio) {
        this.stop("screen_audio").catch(() => {})
      }
    })
    return this.publish(tracks, {owned: true})
  }

  /**
   * Publishes tracks by source, e.g. `{camera: track}`, after joining. With
   * `owned`, the tracks are stopped when unpublished.
   */
  async publish(tracks, {owned = false} = {}) {
    if (this.state !== "joined") throw new Error(`can't publish while ${this.state}`)
    const sources = Object.keys(tracks)
    const taken = sources.find((source) => this.local.has(source))
    if (taken) throw new Error(`${taken} is already published`)

    const request = this.push("publish_tracks", {sources})
    for (const source of sources) {
      this.local.set(source, {track: tracks[source], owned, muted: false, ready: request})
    }
    this.emit("local", this.localTracks())

    try {
      await request
      for (const source of sources) {
        const entry = this.local.get(source)
        if (entry?.ready === request) entry.ready = null
      }
      this.syncCapture()
    } catch (error) {
      // The session is being published again from scratch, these included.
      if (error.message === "republishing") {
        for (const source of sources) {
          const entry = this.local.get(source)
          if (entry?.ready === request) entry.ready = null
        }
        this.syncCapture()
        return
      }
      for (const source of sources) {
        const entry = this.local.get(source)
        if (entry?.ready !== request) continue
        this.local.delete(source)
        if (owned) entry.track.stop()
      }
      this.emit("local", this.localTracks())
      throw error
    }
  }

  /** Stops publishing a source: everyone's pulls of it close, then its transceiver does. */
  async stop(source) {
    const entry = this.local.get(source)
    if (!entry) return
    await entry.ready?.catch(() => {})
    if (this.local.get(source) !== entry) return
    // Stop sending now (and turn the camera light off); the server closes
    // the transceiver once nobody pulls the track any more.
    entry.transceiver?.sender.replaceTrack(null).catch(() => {})
    if (entry.owned) entry.track.stop()
    this.local.delete(source)
    this.emit("local", this.localTracks())
    this.syncCapture()
    if (this.state === "joined") await this.push("unpublish", {source}).catch(() => {})
  }

  /** What this client publishes: {source: {track, muted}}. */
  localTracks() {
    return Object.fromEntries([...this.local].map(([source, {track, muted}]) => [source, {track, muted}]))
  }

  /**
   * Remote tracks this client receives: [{mid, track, kind, source,
   * participant_id, worker_id, gain, stream}]. Audio plays by itself; put a
   * video's `stream` in a <video>'s srcObject.
   */
  tracks() {
    return [...this.remote.values()].map(({element, ...info}) => info)
  }

  /**
   * Audio levels (0..1) per remote participant, per worker output track, and
   * for the local mic, from WebRTC stats:
   * `{local: number, remote: {participant_id: number}, workers: {track: number}}`.
   */
  async levels() {
    const result = {local: 0, remote: {}, workers: {}}
    if (!this.pc) return result
    const stats = await this.pc.getStats()
    stats.forEach((s) => {
      if (s.type === "inbound-rtp" && s.kind === "audio") {
        const info = this.remote.get(s.mid)
        if (info?.source === "mic") {
          result.remote[info.participant_id] = s.audioLevel ?? 0
        } else if (info && info.source == null && info.track) {
          result.workers[info.track] = s.audioLevel ?? 0
        }
      } else if (s.type === "media-source" && s.kind === "audio" && s.trackIdentifier === this.local.get("mic")?.track.id) {
        result.local = s.audioLevel ?? 0
      }
    })
    return result
  }

  // -- signaling --

  serially(fn) {
    const generation = this.generation
    this.queue = this.queue
      .then(() => {
        if (this.generation !== generation) return
        return fn()
      })
      .catch((error) => {
        if (this.generation !== generation) return
        this.emit("error", error)
      })
    return this.queue
  }

  async onRenegotiate({op_id, sdp}) {
    const pc = this.pc
    if (!pc) return
    const safeSdp = dropConflictingExtmaps(pc, sdp)
    await pc.setRemoteDescription({type: "offer", sdp: safeSdp})
    await pc.setLocalDescription(await pc.createAnswer())
    await this.push("answer", {op_id, sdp: pc.localDescription.sdp})
  }

  // The server's turn for this client to publish more: add the sources'
  // transceivers and offer them.
  async onPush({op_id, sources}) {
    const pc = this.pc
    if (!pc) return
    const added = []
    for (const source of sources) {
      const entry = this.local.get(source)
      // Stopped while queued: publish nothing and let the server unpublish it.
      const track = entry?.track.readyState === "live" ? entry.track : null
      const kind = source === "mic" || source === "screen_audio" ? "audio" : "video"
      const transceiver = track ? addSender(pc, track) : pc.addTransceiver(kind, {direction: "sendonly"})
      if (entry) entry.transceiver = transceiver
      added.push([source, transceiver])
    }

    try {
      await pc.setLocalDescription(await pc.createOffer())
      const mids = Object.fromEntries(added.map(([source, t]) => [source, t.mid]))
      const {sdp} = await this.push("push_offer", {op_id, sdp: pc.localDescription.sdp, mids})
      await pc.setRemoteDescription({type: "answer", sdp: dropConflictingExtmaps(pc, sdp)})
    } catch (error) {
      if (pc.signalingState === "have-local-offer") await pc.setLocalDescription({type: "rollback"})
      for (const [, t] of added) t.stop()
      throw error
    }
    // The server pulls them for others once they flow.
    await this.push("connected", {})
    for (const [source] of added) {
      const entry = this.local.get(source)
      if (entry?.muted) this.push("mute", {source, muted: true}).catch(() => {})
    }
    this.syncCapture()
  }

  async onClose({op_id, mids}) {
    const pc = this.pc
    if (!pc) return
    for (const t of pc.getTransceivers()) {
      if (mids.includes(t.mid)) t.stop()
    }
    await pc.setLocalDescription(await pc.createOffer())
    const {sdp} = await this.push("close_offer", {op_id, sdp: pc.localDescription.sdp})
    await pc.setRemoteDescription({type: "answer", sdp: dropConflictingExtmaps(pc, sdp)})
  }

  onTracks({added, removed, reset}) {
    if (!this.pc) return
    // After a reconnect the server sends everything this client hears: drop
    // what it didn't mention, and keep what's unchanged playing as it is.
    if (reset) {
      const now = new Map(added.map((info) => [info.mid, info]))
      removed = [...this.remote.keys()].filter((mid) => now.get(mid)?.track !== this.remote.get(mid).track)
      for (const info of added) {
        const existing = this.remote.get(info.mid)
        if (existing && existing.track === info.track) {
          existing.gain = info.gain
          existing.source = info.source
          existing.participant_id = info.participant_id
          if (existing.element) existing.element.volume = info.gain
        }
      }
      added = added.filter((info) => this.remote.get(info.mid)?.track !== info.track)
    }

    for (const mid of removed) {
      const info = this.remote.get(mid)
      if (info) {
        removeElement(info.element)
        this.remote.delete(mid)
      }
    }

    for (const info of added) {
      const transceiver = this.pc.getTransceivers().find((t) => t.mid === info.mid)
      if (!transceiver) continue
      const existing = this.remote.get(info.mid)
      if (existing) removeElement(existing.element)
      const stream = new MediaStream([transceiver.receiver.track])
      let element = null
      // Audio plays in a hidden element; video is for the app to show.
      if (info.kind !== "video") {
        element = document.createElement("audio")
        element.autoplay = true
        element.dataset.octoroomMid = info.mid
        element.srcObject = stream
        element.volume = info.gain
        element.style.display = "none"
        document.body.appendChild(element)
        element.play().catch(() => {})
      }
      this.remote.set(info.mid, {...info, stream, element})
    }

    this.emit("tracks", this.tracks())
  }

  setGain(mid, gain) {
    const info = this.remote.get(mid)
    if (!info) return
    info.gain = gain
    if (info.element) info.element.volume = gain
    this.emit("tracks", this.tracks())
  }

  onRoomEvent({type, participant}) {
    if (type === "joined") {
      this.participants = [...this.participants.filter((p) => p.id !== participant.id), participant]
    } else if (type === "left") {
      this.participants = this.participants.filter((p) => p.id !== participant.id)
    } else {
      this.participants = this.participants.map((p) => (p.id === participant.id ? participant : p))
    }
    this.emit("room_event", {type, participant})
    this.emit("participants", this.participants)
  }

  // A worker this client now sees, no longer sees, or whose presence
  // changed. An "added" for one it already has replaces it.
  onWorker({op, worker}) {
    const others = this.workers.filter((w) => w.id !== worker.id)
    if (op === "removed") {
      this.workers = others
    } else if (op === "updated" && others.length === this.workers.length) {
      return
    } else {
      const at = this.workers.findIndex((w) => w.id === worker.id)
      this.workers = at === -1 ? [...this.workers, worker] : this.workers.map((w, i) => (i === at ? worker : w))
    }
    this.emit("workers", this.workers)
  }

  /**
   * Sends `payload` (an object) to worker `workerId`. Resolves once the
   * worker has it; rejects with the server's reason.
   * @param {string} workerId
   * @param {object} payload
   */
  send(workerId, payload) {
    return this.push("worker_message", {worker: workerId, payload})
  }

  /**
   * Enables or pauses client-side video frame capture for workers.
   * @param {boolean} enabled
   */
  setCaptureEnabled(enabled) {
    const next = Boolean(enabled)
    if (this.captureEnabled === next) return
    this.captureEnabled = next
    this.syncCapture()
  }

  /** Video sources currently being captured for workers, e.g. ["camera", "screen"]. */
  capturingSources() {
    return [...this.capturing]
  }

  onCapture({sources} = {}) {
    this.captureDirectives = sources && typeof sources === "object" ? sources : {}
    this.syncCapture()
  }

  syncCapture() {
    const desired = new Map()
    if (this.state === "joined" && this.captureEnabled) {
      for (const [source, config] of Object.entries(this.captureDirectives || {})) {
        const entry = this.local.get(source)
        if (!entry || entry.muted || entry.track.readyState !== "live") continue
        if (!config || typeof config.fps !== "number" || config.fps <= 0) continue
        desired.set(source, {config, track: entry.track})
      }
    }

    for (const source of [...this.captures.keys()]) {
      const want = desired.get(source)
      const current = this.captures.get(source)
      if (!want || want.track !== current.track || !sameCaptureConfig(want.config, current.config)) {
        this.stopCaptureSource(source)
      }
    }

    for (const [source, {config, track}] of desired) {
      if (!this.captures.has(source)) this.startCaptureSource(source, track, config)
    }

    const next = [...this.captures.keys()].sort()
    if (!sameStringList(next, this.capturing)) {
      this.capturing = next
      this.emit("capture", {
        sources: [...next],
        directives: {...this.captureDirectives},
        enabled: this.captureEnabled,
      })
    }
  }

  startCaptureSource(source, track, config) {
    const intervalMs = Math.max(200, Math.round(1000 / config.fps))
    const session = {config, track, inFlight: false, stopped: false, helper: null, timer: null}
    const generation = this.generation

    const tick = async () => {
      if (session.stopped || session.inFlight || this.generation !== generation) return
      const entry = this.local.get(source)
      if (!entry || entry.muted || entry.track !== track || track.readyState !== "live") {
        if (track.readyState !== "live") {
          this.stopCaptureSource(source)
          this.syncCapture()
        }
        return
      }
      session.inFlight = true
      try {
        const frame = this.captureFrameFn
          ? await this.captureFrameFn(track, config, source)
          : await captureBrowserFrame(track, config, session)
        if (!frame || session.stopped || this.generation !== generation) return
        await this.push("video_frame", {
          source,
          mime_type: frame.mime_type || "image/jpeg",
          width: frame.width ?? null,
          height: frame.height ?? null,
          data: frame.data,
        }).catch(() => {})
      } catch {
        // Ignore transient capture errors; try again on next interval.
      } finally {
        session.inFlight = false
      }
    }

    session.timer = setInterval(tick, intervalMs)
    this.captures.set(source, session)
    // Capture an initial frame promptly once the track has pixels.
    Promise.resolve().then(tick)
  }

  stopCaptureSource(source) {
    const session = this.captures.get(source)
    if (!session) return
    session.stopped = true
    if (session.timer) clearInterval(session.timer)
    if (session.helper) {
      session.helper.video.srcObject = null
      session.helper = null
    }
    this.captures.delete(source)
  }

  stopAllCaptures() {
    for (const source of [...this.captures.keys()]) this.stopCaptureSource(source)
    if (this.capturing.length > 0) {
      this.capturing = []
      this.emit("capture", {sources: [], directives: {}, enabled: this.captureEnabled})
    }
  }

  push(event, payload) {
    if (!this.channel) return Promise.reject(new Error(`${event}: not in a room`))
    return new Promise((resolve, reject) => {
      this.channel
        .push(event, payload, PUSH_TIMEOUT_MS)
        .receive("ok", resolve)
        .receive("error", (r) => reject(new Error(r?.reason || `${event} failed`)))
        .receive("timeout", () => reject(new Error(`${event} timed out`)))
    })
  }

  teardown(reason) {
    if (this.phase === "idle") return
    this.generation++
    this.sessionAbort?.abort()
    this.sessionAbort = null
    this.abortJoin?.()
    this.abortJoin = null
    if (this.onPageHide) {
      window.removeEventListener("beforeunload", this.onPageHide)
      window.removeEventListener("pagehide", this.onPageHide)
    }
    this.onPageHide = null
    this.clearRemote()
    this.captureDirectives = {}
    this.stopAllCaptures()
    this.pc?.close()
    this.pc = null
    for (const entry of this.local.values()) if (entry.owned) entry.track.stop()
    this.local.clear()
    this.emit("local", {})
    this.stream = null
    this.muted = false
    this.participantId = null
    this.iceServers = null
    const channel = this.channel
    this.channel = null
    if (reason !== "closed") channel?.leave()
    this.participants = []
    this.workers = []
    this.resumeToken = null
    this.queue = Promise.resolve()
    this.emit("participants", [])
    this.emit("workers", [])
    this.setPhase("idle")
    // "left": leave() was called; "closed": the server removed this client;
    // "failed": join() failed. Either way the client can join again.
    this.emit("left", reason)
    if (reason === "closed") this.emit("error", new Error("removed from the room"))
  }
}

function addSender(pc, track) {
  return pc.addTransceiver(track, {direction: "sendonly", streams: [new MediaStream([track])]})
}

const EXTMAP_RE = /^a=extmap:(\d+)(?:\/[^\s]+)?\s+(\S+)/

function splitSdpSections(sdp) {
  const lines = sdp.split(/\r?\n/)
  const session = []
  const media = []
  let current = null

  for (const line of lines) {
    if (line.startsWith("m=")) {
      const port = line.split(" ")[1] || ""
      current = {port, mid: null, lines: [line]}
      media.push(current)
    } else if (current) {
      if (line.startsWith("a=mid:")) current.mid = line.slice(6).trim()
      current.lines.push(line)
    } else {
      session.push(line)
    }
  }

  return {session, media}
}

function collectActiveExtmaps(sdps) {
  const midById = new Map()
  const midByUri = new Map()
  const bundleById = new Map()
  const bundleByUri = new Map()

  for (const sdp of sdps) {
    if (typeof sdp !== "string" || !sdp.includes("a=extmap:")) continue
    for (const sec of splitSdpSections(sdp).media) {
      if (sec.port === "0" || !sec.mid) continue
      let byId = midById.get(sec.mid)
      let byUri = midByUri.get(sec.mid)
      if (!byId) {
        byId = new Map()
        byUri = new Map()
        midById.set(sec.mid, byId)
        midByUri.set(sec.mid, byUri)
      }
      for (const line of sec.lines) {
        const m = EXTMAP_RE.exec(line)
        if (!m) continue
        const [, id, uri] = m
        if (!byId.has(id)) byId.set(id, uri)
        if (!byUri.has(uri)) byUri.set(uri, id)
        if (!bundleById.has(id)) bundleById.set(id, uri)
        if (!bundleByUri.has(uri)) bundleByUri.set(uri, id)
      }
    }
  }

  return {midById, midByUri, bundleById, bundleByUri}
}

// Chromium rejects remote SDP offers/answers that reassign an active RTP header
// extension ID to a different URI (or move a URI to a different ID) on an active
// MID / BUNDLE group. Dropping colliding `a=extmap` lines lets `createAnswer()`
// cleanly omit those extensions per RFC 8285 instead of failing negotiation.
function dropConflictingExtmaps(pc, sdp) {
  if (typeof sdp !== "string" || !sdp.includes("a=extmap:")) return sdp
  const prior = [
    pc.currentRemoteDescription?.sdp || pc.remoteDescription?.sdp,
    pc.currentLocalDescription?.sdp || pc.localDescription?.sdp,
  ]
  const {midById, midByUri, bundleById, bundleByUri} = collectActiveExtmaps(prior)
  if (bundleById.size === 0) return sdp

  const eol = sdp.includes("\r\n") ? "\r\n" : "\n"
  const sections = splitSdpSections(sdp)
  const seenId = new Map(bundleById)
  const seenUri = new Map(bundleByUri)
  let changed = false

  const mediaLines = sections.media.flatMap((sec) => {
    if (sec.port === "0") return sec.lines
    const existingById = sec.mid ? midById.get(sec.mid) : null
    const existingByUri = sec.mid ? midByUri.get(sec.mid) : null

    return sec.lines.filter((line) => {
      const m = EXTMAP_RE.exec(line)
      if (!m) return true
      const [, id, uri] = m

      if (existingById?.get(id) === uri) return true

      const midConflict =
        (existingById?.has(id) && existingById.get(id) !== uri) ||
        (existingByUri?.has(uri) && existingByUri.get(uri) !== id)
      const bundleConflict =
        (seenId.has(id) && seenId.get(id) !== uri) ||
        (seenUri.has(uri) && seenUri.get(uri) !== id)

      if (midConflict || bundleConflict) {
        changed = true
        return false
      }

      seenId.set(id, uri)
      seenUri.set(uri, id)
      return true
    })
  })

  return changed ? [...sections.session, ...mediaLines].join(eol) : sdp
}

function sameCaptureConfig(a, b) {
  return a?.fps === b?.fps && a?.max_dimension === b?.max_dimension && a?.quality === b?.quality
}

function sameStringList(a, b) {
  return a.length === b.length && a.every((v, i) => v === b[i])
}

async function captureBrowserFrame(track, {max_dimension = 1024, quality = 0.75}, session) {
  if (typeof document === "undefined") return null
  if (!session.helper) {
    const video = document.createElement("video")
    video.muted = true
    video.playsInline = true
    video.srcObject = new MediaStream([track])
    await video.play().catch(() => {})
    if (session.stopped) {
      video.srcObject = null
      return null
    }
    const canvas = document.createElement("canvas")
    session.helper = {video, canvas, ctx: canvas.getContext?.("2d")}
  }
  const {video, canvas, ctx} = session.helper
  if (!ctx || video.readyState < 2 || !video.videoWidth || !video.videoHeight) return null
  const scale = Math.min(1, max_dimension / Math.max(video.videoWidth, video.videoHeight))
  const width = Math.max(1, Math.round(video.videoWidth * scale))
  const height = Math.max(1, Math.round(video.videoHeight * scale))
  if (canvas.width !== width || canvas.height !== height) {
    canvas.width = width
    canvas.height = height
  }
  ctx.drawImage(video, 0, 0, width, height)
  const url = canvas.toDataURL("image/jpeg", quality)
  const comma = url.indexOf(",")
  if (comma === -1) return null
  return {data: url.slice(comma + 1), mime_type: "image/jpeg", width, height}
}

function removeElement(element) {
  if (!element) return
  element.srcObject = null
  element.remove()
}

function roundAll(timings) {
  return Object.fromEntries(Object.entries(timings).map(([k, v]) => [k, Math.round(v)]))
}

// Resolves true once the local description has a candidate (or gathering
// finished), false if `timeoutMs` passed first or aborted.
function firstCandidate(pc, timeoutMs, signal) {
  const ready = () => pc.iceGatheringState === "complete" || /^a=candidate:/m.test(pc.localDescription?.sdp || "")
  if (ready()) return Promise.resolve(true)
  if (signal?.aborted || pc.connectionState === "closed") return Promise.resolve(false)
  return new Promise((resolve) => {
    const timer = setTimeout(() => done(false), timeoutMs)
    function done(found) {
      clearTimeout(timer)
      pc.removeEventListener("icecandidate", check)
      pc.removeEventListener("icegatheringstatechange", check)
      pc.removeEventListener("connectionstatechange", onClose)
      signal?.removeEventListener("abort", onAbort)
      resolve(found)
    }
    function check() {
      if (ready()) done(true)
    }
    function onClose() {
      if (pc.connectionState === "closed") done(false)
    }
    function onAbort() {
      done(false)
    }
    pc.addEventListener("icecandidate", check)
    pc.addEventListener("icegatheringstatechange", check)
    pc.addEventListener("connectionstatechange", onClose)
    signal?.addEventListener("abort", onAbort, {once: true})
  })
}

function peerConnected(pc, timeoutMs, signal) {
  if (pc.connectionState === "connected") return Promise.resolve()
  if (pc.connectionState === "failed") return Promise.reject(new Error("connection to Cloudflare failed"))
  if (pc.connectionState === "closed" || signal?.aborted) return Promise.reject(new Error("left while joining"))
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => finish(new Error("connection to Cloudflare timed out")), timeoutMs)
    function finish(error) {
      clearTimeout(timer)
      pc.removeEventListener("connectionstatechange", check)
      signal?.removeEventListener("abort", onAbort)
      error ? reject(error) : resolve()
    }
    function check() {
      if (pc.connectionState === "connected") finish()
      else if (pc.connectionState === "failed") finish(new Error("connection to Cloudflare failed"))
      else if (pc.connectionState === "closed") finish(new Error("left while joining"))
    }
    function onAbort() {
      finish(new Error("left while joining"))
    }
    pc.addEventListener("connectionstatechange", check)
    signal?.addEventListener("abort", onAbort, {once: true})
  })
}
