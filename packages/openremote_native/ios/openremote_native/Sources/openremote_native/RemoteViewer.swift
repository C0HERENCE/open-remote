// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AVFoundation
import CoreImage
import CoreVideo
import Flutter
import Foundation
import Network
import OpenRemoteViewerCore

/// Latest decoded frame for Flutter's `Texture` widget on iOS.
final class RemoteVideoTexture: NSObject, FlutterTexture {
  private let registry: FlutterTextureRegistry
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var colorShown: (() -> Void)?
  private var active = true
  private(set) var textureId: Int64 = 0
  private var announced = (0, 0)
  private var publishedAt = DispatchTime.now()
  private var counted = true
  private var displayTotal = 0.0
  private var displayCount = 0
  private var lastOutput: DispatchTime?
  private var largestOutputGapNs: UInt64 = 0
  private var outputGaps50 = 0
  private var outputGaps = 0
  // Smooth playback (流畅优先, as on macOS): hand Flutter decoded frames in order,
  // one per display refresh, instead of only the newest. When the host's clock
  // and this display's drift into phase, two frames land between refreshes and
  // the first was never shown; the queue shows it one refresh late instead. At
  // most 2 wait, and a backlog that lasts ~0.5 s is skipped. On by default;
  // ORRemoteViewer.setSmooth turns it off.
  private var fifo = true
  private var pending: [(image: CVPixelBuffer, colorShown: (() -> Void)?, at: DispatchTime)] = []
  private var backlog = 0
  var onFirstOutput: (() -> Void)?
  var onSize: ((Int, Int) -> Void)?
  var onPictureFrame: (@MainActor (CVPixelBuffer) -> Void)?

  init(registry: FlutterTextureRegistry) {
    self.registry = registry
    super.init()
    textureId = registry.register(self)
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    var again = false
    if fifo, active, !pending.isEmpty {
      let next = pending.removeFirst()
      latest = next.image
      colorShown = next.colorShown
      publishedAt = next.at
      counted = false
      backlog = pending.isEmpty ? 0 : backlog + 1
      if backlog > 30 {
        pending.removeFirst()
        backlog = 0
      }
      again = !pending.isEmpty
    }
    guard active, let latest else { return nil }
    if again {
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.registry.textureFrameAvailable(self.textureId)
      }
    }
    if !counted {
      counted = true
      let now = DispatchTime.now()
      displayTotal += Double(now.uptimeNanoseconds - publishedAt.uptimeNanoseconds) / 1e6
      if let lastOutput {
        let gap = now.uptimeNanoseconds - lastOutput.uptimeNanoseconds
        if gap > 50_000_000 { outputGaps50 += 1 }
        if gap > 100_000_000 { outputGaps += 1 }
        largestOutputGapNs = max(largestOutputGapNs, gap)
      } else {
        DispatchQueue.main.async { [weak self] in self?.onFirstOutput?() }
      }
      lastOutput = now
      displayCount += 1
    }
    if let shown = colorShown {
      colorShown = nil
      DispatchQueue.main.async(execute: shown)
    }
    return Unmanaged.passRetained(latest)
  }

  func publish(_ image: CVPixelBuffer, colorShown: (() -> Void)? = nil) {
    lock.lock()
    guard active else {
      lock.unlock()
      return
    }
    // strategy: D3
    if fifo {
      pending.append((image, colorShown, .now()))
      if pending.count > 2 { pending.removeFirst() }
      if latest == nil { latest = image }  // snapshot / first frame
    } else {
      latest = image
      self.colorShown = colorShown
      publishedAt = .now()
      counted = false
    }
    lock.unlock()
    let size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let active = self.active
      self.lock.unlock()
      guard active else { return }
      if size != self.announced {
        self.announced = size
        self.onSize?(size.0, size.1)
      }
      self.registry.textureFrameAvailable(self.textureId)
      self.onPictureFrame?(image)
    }
  }

  /// The picture on screen now, without taking the next queued one.
  func currentPicture() -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    return active ? latest : nil
  }

  /// Turns smooth playback on or off (any thread).
  func setSmooth(_ on: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard fifo != on else { return }
    fifo = on
    if !on, let last = pending.last {
      latest = last.image
      colorShown = last.colorShown
      publishedAt = last.at
      counted = false
    }
    pending.removeAll()
    backlog = 0
  }

  func snapshotPNG() -> (Data, Int, Int)? {
    lock.lock()
    let image = active ? latest : nil
    lock.unlock()
    guard let image else { return nil }
    let frame = CIImage(cvPixelBuffer: image)
    let color = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CIContext(options: [.cacheIntermediates: false])
    guard let png = context.pngRepresentation(of: frame, format: .RGBA8, colorSpace: color) else { return nil }
    return (png, CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
  }

  func takeDisplayStats() -> (count: Int, averageMs: Double?, maxGapMs: Double?, gaps: Int, gaps50: Int) {
    lock.lock()
    defer { lock.unlock() }
    let count = displayCount
    let average = count > 0 ? displayTotal / Double(count) : nil
    let maxGap = largestOutputGapNs > 0 ? Double(largestOutputGapNs) / 1e6 : nil
    displayTotal = 0
    displayCount = 0
    largestOutputGapNs = 0
    defer { outputGaps = 0; outputGaps50 = 0 }
    return (count, average, maxGap, outputGaps, outputGaps50)
  }

  func dispose() {
    lock.lock()
    let wasActive = active
    active = false
    latest = nil
    pending.removeAll()
    colorShown = nil
    lock.unlock()
    onSize = nil
    onFirstOutput = nil
    onPictureFrame = nil
    if wasActive { registry.unregisterTexture(textureId) }
  }
}

private let frameKindEnded: UInt8 = 0
private let frameKindVideo: UInt8 = 1
private let frameKindAV1: UInt8 = 5
private let frameKindVideoTimed: UInt8 = 8
private let frameKindAV1Timed: UInt8 = 9
private let frameKindMultiScreen: UInt8 = 10
private let frameKindWindowVideo: UInt8 = 11
private let frameKindWindowControl: UInt8 = 12
private let frameKindAudio: UInt8 = 2
private let frameKindCommand: UInt8 = 3
private let frameKindClipboard: UInt8 = 6

/// Thread-safe registry mapping C callback context tokens to live Swift sessions.
private final class SessionCallbackRegistry {
  static let shared = SessionCallbackRegistry()
  private let lock = NSLock()
  private var nextToken: UInt = 1
  private var map: [UInt: RemoteViewerSession] = [:]

  func register(_ session: RemoteViewerSession) -> UInt {
    lock.lock()
    defer { lock.unlock() }
    let token = nextToken
    nextToken &+= 1
    if nextToken == 0 { nextToken = 1 }
    map[token] = session
    return token
  }

  func lookup(_ token: UInt) -> RemoteViewerSession? {
    lock.lock()
    defer { lock.unlock() }
    return map[token]
  }

  func remove(_ token: UInt) {
    lock.lock()
    defer { lock.unlock() }
    map.removeValue(forKey: token)
  }
}

private func openremoteFrameCallback(
  ctx: UInt, kind: UInt8, data: UnsafePointer<UInt8>?, length: Int32
) {
  guard let session = SessionCallbackRegistry.shared.lookup(ctx) else { return }
  if kind == frameKindEnded {
    SessionCallbackRegistry.shared.remove(ctx)
    DispatchQueue.main.async { session.finish() }
    return
  }
  guard let data, length > 0 else { return }
  let payload = Data(bytes: data, count: Int(length))
  session.handleCoreFrame(kind: kind, body: payload)
}

/// One outgoing remote session backed by the in-process Go `OpenRemoteViewerCore`
/// library: receives H.264/H.265 video + Opus audio and sends input/control JSON.
final class RemoteViewerSession {
  private var pathMonitor: NWPathMonitor?
  enum Failure: Error { case start }

  let texture: RemoteVideoTexture
  let hdrVideo = RemoteHDRVideo()
  private var colorMode = ""
  private var colorReported = false
  private var colorRequest = ""
  private var firstHDRSerial: UInt32 = 0
  private var presentedHDRSerial: UInt32 = 0
  private var pendingHDRDisplay: (UInt32, [String: Any])?
  private var coreHandle: Int64 = 0
  private var callbackToken: UInt = 0
  private let decodeQueue = DispatchQueue(label: "org.openremote.app.ios.decode", qos: .userInteractive)
  private let sendQueue = DispatchQueue(label: "org.openremote.app.ios.send", qos: .userInteractive)
  private let audio = RemoteAudioPlayer()
  private let multiScreenRegistry: FlutterTextureRegistry
  private var multiScreenTextures: [UInt8: RemoteVideoTexture] = [:] // main
  private var multiScreenDecoders: [UInt8: VideoDecoder] = [:]  // decodeQueue
  private var multiScreenEpoch: UInt32 = 0 // decodeQueue
  private var displayedMultiScreenEpoch: UInt32 = 0 // main

  private final class WindowDecodeSlot {
    let slot: UInt8
    let epoch: UInt32
    let windowID: UInt64
    let texture: RemoteVideoTexture
    var decoder: VideoDecoder!
    var decodeTotalMs = 0.0
    var decodeCount = 0
    var videoWidth = 0
    var videoHeight = 0
    var statsAt = DispatchTime.now()

    init(slot: UInt8, epoch: UInt32, windowID: UInt64, texture: RemoteVideoTexture) {
      self.slot = slot
      self.epoch = epoch
      self.windowID = windowID
      self.texture = texture
      self.decoder = VideoDecoder { [weak self, weak texture] image in
        self?.videoWidth = CVPixelBufferGetWidth(image)
        self?.videoHeight = CVPixelBufferGetHeight(image)
        texture?.publish(image)
      }
    }
  }
  private var smooth = true
  private var windowTextures: [UInt8: (epoch: UInt32, windowID: UInt64, texture: RemoteVideoTexture)] = [:] // main
  private var windowDecoders: [UInt8: WindowDecodeSlot] = [:] // decodeQueue
  private var decoder: VideoDecoder?
  private var av1Decoder: AV1VideoDecoder?
  private var colorDecoder: VideoDecoder?
  private var decodingHDR = false
  private var decodedColor = false
  private var hdrSerial: UInt32 = 0
  private var decodeTotal = 0.0
  private var decodeCount = 0
  private let receiveStats = ReceiveIntervalStats()
  private var statsAt = DispatchTime.now()
  private var reportedDecoder = ""
  private var closed = false
  private var network: ViewerNetworkMonitor?
  private var microphoneAvailable = false
  private var micSequence: UInt32 = 0
  private var micEpoch: UInt32?
  private var micTimeout: DispatchWorkItem?
  private var microphone: RemoteMicrophone?
  private var pictureInPicture: RemotePictureInPicture?
  private let micSlots = DispatchSemaphore(value: 4)
  private var ended = false
  private var retainPicture = false
  private var waitingForRelease = false
  private let onEvent: ([String: Any]) -> Void

  init(
    registry: FlutterTextureRegistry, server: String, token: String, source: String, target: String,
    displayID: String = "", assistTarget: String = "", verifyCode: String = "", useFavoriteCode: Bool = false,
    saveFavoriteCode: Bool = false,
    mode: String, profile: String, relayOnly: Bool = false, observeStartup: Bool = false,
    observeStreamHealth: Bool = false, onEvent: @escaping ([String: Any]) -> Void
  ) throws {
    texture = RemoteVideoTexture(registry: registry)
    multiScreenRegistry = registry
    self.onEvent = onEvent
    let tex = texture
    decoder = VideoDecoder { image in tex.publish(image) }
    av1Decoder = AV1VideoDecoder { image in tex.publish(image) }
    texture.onFirstOutput = { [weak self] in self?.emit(["kind": "video-output-first"]) }
    texture.onSize = { [weak self] w, h in
      self?.emit(["kind": "video-size", "width": w, "height": h])
    }

    if observeStreamHealth {
      pathMonitor = NWPathMonitor()
      pathMonitor?.start(queue: .main)
    }
    callbackToken = SessionCallbackRegistry.shared.register(self)
    hdrVideo.shown = { [weak self] serial in self?.hdrPresented(serial) }
    hdrVideo.unavailable = { [weak self] in self?.colorUnavailable("h265-hdr") }
    let colorCodecs = [
      VideoDecoder.supportsColor("h265-444") ? ",h265-444" : "",
      RemoteHDRVideo.supported && VideoDecoder.supportsColor("h265-hdr") ? ",h265-hdr" : "",
    ].joined()
    let legacyCodecs = RemoteCodecs.argument(hevc: RemoteCodecs.canDecodeHEVC) + colorCodecs
    let codecs = AV1VideoDecoder.supported ? "av1," + legacyCodecs : legacyCodecs
    let handle = server.withCString { originPtr in
      codecs.withCString { codecsPtr in
        openremote_viewer_start(originPtr, codecsPtr, openremoteFrameCallback, callbackToken)
      }
    }
    guard handle > 0 else {
      pathMonitor?.cancel()
      SessionCallbackRegistry.shared.remove(callbackToken)
      texture.dispose()
      throw Failure.start
    }
    coreHandle = handle
    var connect: [String: Any] = ["kind": "connect", "token": token, "source": source, "mode": mode, "profile": profile]
    connect["receiveTiming"] = true
    connect["multiscreen"] = true
    connect["windowRemote"] = true
    if !displayID.isEmpty { connect["displayId"] = displayID }
    if relayOnly { connect["relayOnly"] = true }
    if observeStartup { connect["observeStartup"] = true }
    if observeStreamHealth { connect["observeStreamHealth"] = true }
    if !assistTarget.isEmpty {
      connect["assistTarget"] = assistTarget
      if !verifyCode.isEmpty { connect["verifyCode"] = verifyCode }
      if useFavoriteCode { connect["useFavoriteCode"] = true }
      if saveFavoriteCode { connect["saveFavoriteCode"] = true }
    } else {
      connect["target"] = target
    }
    send(connect)
    network = ViewerNetworkMonitor { [weak self] command in
      guard let self, !self.closed else { return }
      self.send(["kind": command])
    }
  }

  fileprivate func handleCoreFrame(kind: UInt8, body: Data) {
    switch kind {
    case frameKindVideo, frameKindAV1, frameKindVideoTimed, frameKindAV1Timed:
      let (kind, body, receiveStart) = unpackReceiveTiming(kind, body)
      guard kind != 0 else { return }
      decodeQueue.async { [weak self] in
        guard let self, let decoder = self.decoder else { return }
        let started = DispatchTime.now()
        let av1 = kind == frameKindAV1
        let received: (() -> Void)? = receiveStart == nil ? nil : { self.receiveStats.record(receiveStart) }
        self.decodedColor = false
        if let color = self.colorDecoder {
          color.decode(body, onDecoded: received)
        } else if av1 {
          self.av1Decoder?.decode(body, onDecoded: received)
        } else {
          decoder.decode(body, onDecoded: received)
        }
        let codec = av1 ? "AV1" : decoder.hevc ? "H.265" : "H.264"
        let name = "\(codec) · VideoToolbox"
        if self.colorDecoder == nil, name != self.reportedDecoder, av1 ? self.av1Decoder?.ready == true : !decoder.needsKeyframe {
          self.reportedDecoder = name
          DispatchQueue.main.async { self.emit(["kind": "decoder", "decoder": name]) }
        }
        self.decodeTotal += Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
        self.decodeCount += 1
        let now = DispatchTime.now()
        let windowNs = now.uptimeNanoseconds - self.statsAt.uptimeNanoseconds
        if windowNs >= 1_000_000_000 {
          self.statsAt = now
          var event: [String: Any] = [
            "kind": "local-frame-stats",
            "decodeMs": self.decodeTotal / Double(max(self.decodeCount, 1)),
          ]
          if let receive = self.receiveStats.take() { event["receiveIntervalMs"] = receive }
          let display = self.texture.takeDisplayStats()
          event["outputFps"] = Double(display.count) * 1e9 / Double(windowNs)
          event["displayMs"] = display.averageMs
          event["largestOutputGapMs"] = display.maxGapMs
          event["outputGapsOver50Ms"] = display.gaps50
          event["outputGapsOver100Ms"] = display.gaps
          self.decodeTotal = 0
          self.decodeCount = 0
          DispatchQueue.main.async { self.emit(event) }
        }
      }
    case frameKindMultiScreen:
      guard body.count > 5, let slot = body.first else { return }
      let epoch = body.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
      decodeQueue.async { [weak self] in
        guard let self, epoch == self.multiScreenEpoch else { return }
        self.multiScreenDecoders[slot]?.decode(Data(body.dropFirst(5)))
      }
    case frameKindWindowVideo:
      guard body.count > 5, let slot = body.first else { return }
      let epoch = body.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
      let bitstream = Data(body.dropFirst(5))
      decodeQueue.async { [weak self] in
        guard let self, let entry = self.windowDecoders[slot], entry.epoch == epoch else { return }
        let started = DispatchTime.now()
        entry.decoder.decode(bitstream)
        entry.decodeTotalMs += Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
        entry.decodeCount += 1
        let now = DispatchTime.now()
        let windowNs = now.uptimeNanoseconds - entry.statsAt.uptimeNanoseconds
        if windowNs >= 1_000_000_000 {
          entry.statsAt = now
          let display = entry.texture.takeDisplayStats()
          let decName = "\(entry.decoder.hevc ? "H.265" : "H.264") · VideoToolbox (GPU)"
          var stats: [String: Any] = [
            "kind": "window-local-stats",
            "slot": Int(entry.slot),
            "epoch": entry.epoch,
            "windowId": entry.windowID,
            "decodeMs": entry.decodeTotalMs / Double(max(entry.decodeCount, 1)),
            "outputFps": Double(display.count) * 1e9 / Double(windowNs),
            "decoder": decName,
          ]
          if entry.videoWidth > 0 && entry.videoHeight > 0 {
            stats["videoWidth"] = entry.videoWidth
            stats["videoHeight"] = entry.videoHeight
          }
          entry.decodeTotalMs = 0
          entry.decodeCount = 0
          DispatchQueue.main.async { self.emit(stats) }
        }
      }
    case frameKindWindowControl:
      guard let event = try? JSONSerialization.jsonObject(with: body) as? [String: Any], event["kind"] is String
      else { return }
      DispatchQueue.main.async { [weak self] in self?.receive(event) }
    case frameKindAudio:
      audio.decode(body)
    case frameKindCommand, frameKindClipboard:
      guard let event = try? JSONSerialization.jsonObject(with: body) as? [String: Any], event["kind"] is String
      else { return }
      switch event["kind"] as? String {
      case "color-track":
        decodeQueue.async { [weak self] in
          guard let self else { return }
          self.configureColor(event)
          DispatchQueue.main.async { self.receive(event) }
        }
      case "display-frame":
        decodeQueue.async { [weak self] in
          guard let self else { return }
          if self.decodingHDR {
            if self.decodedColor {
              let serial = self.hdrSerial
              DispatchQueue.main.async { self.displayAfterHDR(serial, event) }
            }
          } else if self.colorDecoder == nil || self.decodedColor {
            DispatchQueue.main.async { self.receive(event) }
          }
        }
      default:
        DispatchQueue.main.async { [weak self] in self?.receive(event) }
      }
    default:
      break
    }
  }

  private func configureColor(_ event: [String: Any]) {
    let codec = event["codec"] as? String ?? ""
    let request = event["id"] as? String ?? ""
    let hdr = codec == "h265-hdr"
    decodingHDR = hdr
    colorDecoder = nil
    reportedDecoder = ""
    guard hdr || codec == "h265-444" else { return }
    colorDecoder = VideoDecoder(colorCodec: codec, onImage: { [weak self] image in
      guard let self else { return }
      self.decodedColor = true
      if hdr {
        self.hdrSerial = self.hdrSerial == .max ? 1 : self.hdrSerial + 1
        let frame = RemoteColorFrame(decodedHDR: image, serial: self.hdrSerial)
        DispatchQueue.main.async { self.presentHDR(frame, request: request) }
      } else {
        self.texture.publish(image, colorShown: { [weak self] in self?.colorShown(codec, request: request) })
      }
    }, unavailable: { [weak self] in
      DispatchQueue.main.async { self?.colorUnavailable(codec, request: request) }
    })
  }

  private func presentHDR(_ frame: RemoteColorFrame, request: String) {
    guard !closed, colorMode == "h265-hdr", colorRequest == request else { return }
    if firstHDRSerial == 0 { firstHDRSerial = frame.serial }
    emit(["kind": "video-size", "width": frame.width, "height": frame.height])
    hdrVideo.push(frame)
  }

  private func hdrPresented(_ serial: UInt32) {
    guard colorMode == "h265-hdr", firstHDRSerial != 0, Int32(bitPattern: serial &- firstHDRSerial) >= 0 else { return }
    presentedHDRSerial = serial
    colorShown("h265-hdr", request: colorRequest)
    if let (minimum, event) = pendingHDRDisplay, Int32(bitPattern: serial &- minimum) >= 0 {
      pendingHDRDisplay = nil
      receive(event)
    }
  }

  private func displayAfterHDR(_ serial: UInt32, _ event: [String: Any]) {
    if presentedHDRSerial != 0, Int32(bitPattern: presentedHDRSerial &- serial) >= 0 {
      receive(event)
    } else {
      pendingHDRDisplay = (serial, event)
    }
  }

  private func colorShown(_ codec: String, request: String) {
    guard !closed, colorMode == codec, colorRequest == request, !colorReported else { return }
    colorReported = true
    send(["kind": "video-color-rendered", "codec": codec, "id": request])
    let profile = codec == "h265-hdr" ? "Main 10" : "4:4:4"
    emit(["kind": "decoder", "decoder": "H.265 \(profile) · VideoToolbox (GPU)"])
  }

  private func colorUnavailable(_ codec: String, request: String? = nil) {
    guard !closed, colorMode == codec, request == nil || colorRequest == request else { return }
    send(["kind": "video-color-lost", "codec": codec])
  }

  private func receive(_ event: [String: Any]) {
    guard !closed, let kind = event["kind"] as? String else { return }
    if kind == "accepted", event["audio"] as? Bool == true { audio.start() }
    switch kind {
    case "multiscreen-state":
      configureMultiScreen(event)
      return
    case "window-state":
      configureWindows(event)
      return
    case "color-track":
      colorMode = event["codec"] as? String ?? ""
      colorReported = false
      colorRequest = event["id"] as? String ?? ""
      firstHDRSerial = 0
      presentedHDRSerial = 0
      pendingHDRDisplay = nil
      hdrVideo.clear()
    case "microphone-available": microphoneAvailable = true
    case "microphone-unavailable":
      microphoneAvailable = false
      stopMicrophone()
    case "microphone-setup", "microphone-ready", "microphone-error":
      guard let epoch = (event["epoch"] as? NSNumber)?.uint32Value, epoch == micEpoch else { return }
      if kind == "microphone-setup", micTimeout != nil {
        waitForMicrophone(epoch, seconds: 125, error: "virtual-device-install-cancelled")
        emit(["kind": "microphone-setup"])
      } else if kind == "microphone-ready" {
        guard micTimeout != nil else { return }
        micTimeout?.cancel()
        micTimeout = nil
        startMicrophone(epoch)
      } else if kind == "microphone-error" {
        stopMicrophone(error: event["error"] as? String ?? "microphone-link-unavailable")
      }
      return
    default: break
    }
    emit(event)
  }

  private func emit(_ event: [String: Any]) {
    guard !closed || event["kind"] as? String == "ended" else { return }
    if event["kind"] as? String == "error" {
      retainPicture = ["session_rejoin", "network_unavailable"].contains(event["errorCode"] as? String ?? "")
    }
    if event["kind"] as? String == "route", let path = pathMonitor?.currentPath {
      var sample = event
      sample["networkType"] = path.usesInterfaceType(.wifi) ? "wifi" :
        path.usesInterfaceType(.cellular) ? "cellular" :
        path.usesInterfaceType(.wiredEthernet) ? "ethernet" : "unknown"
      onEvent(sample)
    } else {
      onEvent(event)
    }
  }

  private func send(_ command: [String: Any]) {
    let handle = coreHandle
    guard handle > 0, let data = try? JSONSerialization.data(withJSONObject: command, options: .withoutEscapingSlashes) else { return }
    sendQueue.async {
      data.withUnsafeBytes { raw in
        guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        _ = openremote_viewer_send(handle, ptr, Int32(data.count))
      }
    }
  }

  private func configureMultiScreen(_ event: [String: Any]) {
    let state = event["multiscreen"] as? [String: Any] ?? [:]
    let epoch = (state["epoch"] as? NSNumber)?.uint32Value ?? 0
    if epoch != displayedMultiScreenEpoch {
      displayedMultiScreenEpoch = epoch
      for texture in multiScreenTextures.values { texture.dispose() }
      multiScreenTextures.removeAll()
      for tile in state["tiles"] as? [[String: Any]] ?? [] {
        if let slot = (tile["slot"] as? NSNumber)?.uint8Value, (1...3).contains(slot) {
          let tex = RemoteVideoTexture(registry: multiScreenRegistry)
          tex.setSmooth(smooth)
          multiScreenTextures[slot] = tex
        }
      }
      let textures = multiScreenTextures
      decodeQueue.async { [weak self] in
        guard let self else { return }
        self.multiScreenEpoch = epoch
        self.multiScreenDecoders = textures.mapValues { texture in
          VideoDecoder { image in texture.publish(image) }
        }
      }
      if epoch != 0 { send(["kind": "request-keyframe"]) }
    }
    var value = event
    value["textures"] = Dictionary(uniqueKeysWithValues: multiScreenTextures.map { (String($0.key), $0.value.textureId) })
    emit(value)
  }

  func input(_ value: [String: Any]) {
    guard !closed else { return }
    send(["kind": "input", "input": value])
  }

  func clipboard(_ value: [String: Any]) {
    guard !closed else { return }
    send(["kind": value["id"] == nil ? "clipboard" : "clipboard-v2", "clip": value])
  }

  func setSmooth(_ on: Bool) {
    smooth = on
    texture.setSmooth(on)
    for tex in multiScreenTextures.values { tex.setSmooth(on) }
    for entry in windowTextures.values { entry.texture.setSmooth(on) }
  }

  func setMuted(_ muted: Bool) { audio.setMuted(muted) }

  func launchApp(_ request: String, _ appID: String) {
    send(["kind": "launch-app", "id": request, "appId": appID])
  }

  private func configureWindows(_ event: [String: Any]) {
    let streams = event["streams"] as? [[String: Any]] ?? []
    var activeSlots = Set<UInt8>()
    var added: [(slot: UInt8, epoch: UInt32, windowID: UInt64, texture: RemoteVideoTexture)] = []
    var removed: [UInt8] = []

    for item in streams {
      guard let slotNum = (item["slot"] as? NSNumber)?.uint8Value, (1...8).contains(slotNum),
            let epoch = (item["epoch"] as? NSNumber)?.uint32Value, epoch != 0,
            let wid = (item["windowId"] as? NSNumber)?.uint64Value, wid != 0
      else { continue }
      activeSlots.insert(slotNum)
      if let existing = windowTextures[slotNum], existing.epoch == epoch, existing.windowID == wid {
        continue
      }
      if let existing = windowTextures.removeValue(forKey: slotNum) {
        existing.texture.dispose()
        removed.append(slotNum)
      }
      let tex = RemoteVideoTexture(registry: multiScreenRegistry)
      tex.setSmooth(smooth)
      windowTextures[slotNum] = (epoch, wid, tex)
      added.append((slotNum, epoch, wid, tex))
    }

    for slotNum in Array(windowTextures.keys) where !activeSlots.contains(slotNum) {
      if let old = windowTextures.removeValue(forKey: slotNum) {
        old.texture.dispose()
        removed.append(slotNum)
      }
    }

    if !removed.isEmpty || !added.isEmpty {
      decodeQueue.async { [weak self] in
        guard let self else { return }
        for slotNum in removed {
          self.windowDecoders.removeValue(forKey: slotNum)
        }
        for item in added {
          self.windowDecoders[item.slot] = WindowDecodeSlot(
            slot: item.slot, epoch: item.epoch, windowID: item.windowID, texture: item.texture
          )
        }
      }
      for item in added {
        send(["kind": "window-keyframe", "slot": Int(item.slot)])
      }
    }

    var value = event
    value["textures"] = Dictionary(uniqueKeysWithValues: windowTextures.map { (String($0.key), $0.value.texture.textureId) })
    emit(value)
  }

  func windowScreenshot(slot: Int, _ result: @escaping ((Data, Int, Int)?) -> Void) {
    guard !closed, (1...8).contains(slot), let tex = windowTextures[UInt8(slot)]?.texture else {
      return result(nil)
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let frame = tex.snapshotPNG()
      DispatchQueue.main.async { result(frame) }
    }
  }

  func quality(_ value: [String: Any]) {
    guard let kind = value["kind"] as? String,
      ["multiscreen-set", "quality-set", "video-format-set", "video-codec-set", "display-mode-set", "session-set", "cursor-stream", "display-set", "display-add", "display-remove", "display-config", "display-primary", "display-confirm", "display-retry", "unlock-request",
       "window-list-request", "window-open", "window-close", "window-resize", "window-focus", "window-keyframe", "window-main-pause"].contains(kind)
    else { return }
    send(value)
  }

  func setMicrophone(_ enabled: Bool) {
    guard !closed else { return }
    guard enabled else { return stopMicrophone() }
    guard micEpoch == nil else { return }
    guard microphoneAvailable else { return stopMicrophone(error: "microphone-link-unavailable") }
    micSequence += 1
    let epoch = micSequence
    micEpoch = epoch
    waitForMicrophone(epoch, seconds: 5, error: "microphone-link-unavailable")
    send(["kind": "microphone-start", "epoch": epoch, "installDriver": true])
  }

  private func waitForMicrophone(_ epoch: UInt32, seconds: TimeInterval, error: String) {
    micTimeout?.cancel()
    let timeout = DispatchWorkItem { [weak self] in
      guard let self, self.micEpoch == epoch, self.micTimeout != nil else { return }
      self.stopMicrophone(error: error)
    }
    micTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
  }

  private func startMicrophone(_ epoch: UInt32) {
    guard microphone == nil else { return }
    let capture = RemoteMicrophone()
    let slots = micSlots
    do {
      try capture.start { [weak self] packet in
        guard slots.wait(timeout: .now()) == .success else { return }
        let captured = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async {
          defer { slots.signal() }
          guard let self, self.micEpoch == epoch,
            DispatchTime.now().uptimeNanoseconds - captured < 100_000_000 else { return }
          self.send(["kind": "microphone-packet", "epoch": epoch, "packet": packet.base64EncodedString()])
        }
      } failure: { [weak self] in
        if self?.micEpoch == epoch { self?.stopMicrophone(error: "microphone-capture-failed") }
      }
      microphone = capture
      emit(["kind": "microphone-state", "enabled": true])
    } catch {
      stopMicrophone(error: "microphone-capture-failed")
    }
  }

  private func stopMicrophone(error: String? = nil) {
    let epoch = micEpoch
    micEpoch = nil
    micTimeout?.cancel()
    micTimeout = nil
    if let microphone {
      microphone.stop()
      self.microphone = nil
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }
    if let epoch { send(["kind": "microphone-stop", "epoch": epoch]) }
    if epoch != nil || error != nil {
      var event: [String: Any] = ["kind": "microphone-state", "enabled": false]
      event["error"] = error
      emit(event)
    }
  }

  @MainActor
  func enterPictureInPicture(position: CGRect?, done: @escaping (Bool) -> Void) {
    guard !closed, colorMode != "h265-hdr", pictureInPicture == nil, let frame = texture.currentPicture() else { return done(false) }
    let picture = RemotePictureInPicture { [weak self] active in
      guard let self else { return }
      if !active {
        self.pictureInPicture = nil
        self.texture.onPictureFrame = nil
      }
      self.emit(["kind": "picture-in-picture", "active": active])
    }
    pictureInPicture = picture
    texture.onPictureFrame = { [weak picture] frame in picture?.push(frame) }
    picture.start(frame: frame, position: position) { [weak self] active in
      if !active {
        self?.pictureInPicture = nil
        self?.texture.onPictureFrame = nil
      }
      done(active)
    }
  }

  func screenshot(_ result: @escaping ((Data, Int, Int)?) -> Void) {
    guard !closed else { return result(nil) }
    if colorMode == "h265-hdr" {
      guard let frame = hdrVideo.frame else { return result(nil) }
      DispatchQueue.global(qos: .userInitiated).async {
        let png = frame.snapshotPNG()
        DispatchQueue.main.async { result(png.map { ($0, frame.width, frame.height) }) }
      }
      return
    }
    let texture = self.texture
    DispatchQueue.global(qos: .userInitiated).async {
      let frame = texture.snapshotPNG()
      DispatchQueue.main.async { result(frame) }
    }
  }

  func stop() {
    guard !closed else { return }
    pathMonitor?.cancel()
    stopMicrophone()
    if let picture = pictureInPicture { DispatchQueue.main.async { picture.stop() } }
    closed = true
    network?.stop()
    network = nil
    audio.stop()
    texture.dispose()
    for texture in multiScreenTextures.values { texture.dispose() }
    multiScreenTextures.removeAll()
    for entry in windowTextures.values { entry.texture.dispose() }
    windowTextures.removeAll()
    send(["kind": "input", "input": ["kind": "release"]])
    send(["kind": "stop"])
    let handle = coreHandle
    coreHandle = 0
    if handle > 0 {
      sendQueue.async { openremote_viewer_stop(handle) }
    }
    if waitingForRelease { finish() }
    decodeQueue.async { [weak self] in
      self?.decoder = nil
      self?.av1Decoder = nil
      self?.multiScreenDecoders.removeAll()
      self?.windowDecoders.removeAll()
    }
  }

  fileprivate func finish() {
    // EOF may beat Flutter's retry callback. Keep the texture registered
    // until viewerStop (first replacement frame or recovery cancellation).
    if retainPicture && !closed {
      retainPicture = false
      stopMicrophone()
      audio.stop()
      network?.stop()
      network = nil
      waitingForRelease = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 65) { [weak self] in self?.finish() }
      return
    }
    waitingForRelease = false
    stop()
    guard !ended else { return }
    ended = true
    onEvent(["kind": "ended"])
  }
}
