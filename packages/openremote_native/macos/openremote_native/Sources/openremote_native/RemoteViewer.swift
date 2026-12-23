// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AVFoundation
import CoreImage
import CoreVideo
import FlutterMacOS
import Foundation
import ImageIO
import OSLog

/// Locates the `open-remote` helper: next to the app executable
/// (Contents/MacOS/open-remote), or `OPENREMOTE_HELPER` while developing.
enum RemoteHelper {
  static var url: URL? {
    if let path = ProcessInfo.processInfo.environment["OPENREMOTE_HELPER"],
      FileManager.default.isExecutableFile(atPath: path)
    {
      return URL(fileURLWithPath: path)
    }
    guard let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("open-remote"),
      FileManager.default.isExecutableFile(atPath: url.path)
    else { return nil }
    return url
  }

  /// The helper's environment: no proxy (the server is usually on the LAN)
  /// and no server secrets.
  static var environment: [String: String] {
    ProcessInfo.processInfo.environment.filter {
      let key = $0.key.lowercased()
      return !["http_proxy", "https_proxy", "all_proxy"].contains(key)
        && !key.hasSuffix("_host_key") && !key.hasSuffix("_turn_secret")
    }.merging(["GOTRACEBACK":"all","OPENREMOTE_LOG_DIR":MainThreadWatchdog.directory.path]) { _, new in new }
  }
}

/// Latest decoded frame for Flutter's `Texture` widget.
final class RemoteVideoTexture: NSObject, FlutterTexture {
  private let registry: FlutterTextureRegistry
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var cachedBgra: (publication: Int, buffer: CVPixelBuffer)?
  private var colorShown: (() -> Void)?
  private var published = 0
  private var active = true
  private(set) var textureId: Int64 = 0
  private var announced = (0, 0)
  private var sourceSize = (0, 0)
  private var multiScreenActive = false
  // Decoded-to-taken-by-Flutter time since the last takeDisplayAverage.
  private var publishedAt = DispatchTime.now()
  private var counted = true
  private var displayTotal = 0.0
  private var displayCount = 0
  private var lastOutputNs: UInt64?
  private var largestGapNs: UInt64 = 0
  private var outputGaps50 = 0
  private var outputGaps = 0
  private var frameTiming: FrameLatencyAnchor?
  private var frameLatencyTotal = 0.0
  private var frameLatencyCount = 0
  private var frameLatencyErrorUs: UInt32 = 0
  private var frameLatencySource = ""
  // Smooth playback (the 流畅优先 setting): hand Flutter
  // decoded frames in order, one per vsync, instead of only the newest. When the
  // host's clock and this display's drift into phase, two frames land between
  // vsyncs and the first was never shown; the queue shows it one vsync late
  // instead. At most 2 wait (bounded latency), and a backlog that lasts ~0.5 s
  // is skipped so the delay does not stick.
  private var fifo = false
  private var textureNotificationPending = false
  private var pending: [(image: CVPixelBuffer, publication: Int, colorShown: (() -> Void)?, at: DispatchTime, timing: FrameLatencyAnchor?)] = []
  private var shownPublication = 0
  private var backlog = 0
  /// Main thread: the picture's size changed (also on the first frame).
  var onSize: ((Int, Int) -> Void)?

  /// Draws the frames instead of Flutter. Ignores smooth playback, whose queue
  /// is part of the delay it removes. nil: Flutter draws.
  private var native: RemoteNativeVideo?
  var nativeVideo: RemoteNativeVideo? {
    lock.lock()
    defer { lock.unlock() }
    return native
  }

  init(registry: FlutterTextureRegistry, allowNativeVideo: Bool = false) {
    self.registry = registry
    if allowNativeVideo { native = RemoteNativeVideo() }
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
      shownPublication = next.publication
      colorShown = next.colorShown
      publishedAt = next.at
      frameTiming = next.timing
      counted = false
      backlog = pending.isEmpty ? 0 : backlog + 1
      if backlog > 30 {
        pending.removeFirst()
        backlog = 0
      }
      again = !pending.isEmpty
    }
    guard active, let latest else { return nil }
    if again { scheduleTextureNotificationLocked() }
    if !counted {
      counted = true
      countDisplayLocked(from: publishedAt, timing: frameTiming)
      frameTiming = nil
    }
    if let shown = colorShown {
      colorShown = nil
      DispatchQueue.main.async(execute: shown)
    }
    if CVPixelBufferIsPlanar(latest) {
      let key = fifo ? shownPublication : published
      if let cached = cachedBgra, cached.publication == key {
        return Unmanaged.passRetained(cached.buffer)
      }
      let source = latest
      lock.unlock()
      let converted = RemoteNativeVideo.convertNV12ToBGRA(source)
      lock.lock()
      if let converted {
        if active { cachedBgra = (key, converted) }
        return Unmanaged.passRetained(converted)
      }
      return nil
    }
    return Unmanaged.passRetained(latest)
  }

  private func countDisplayLocked(from publishedAt: DispatchTime, timing: FrameLatencyAnchor?) {
    let now = DispatchTime.now().uptimeNanoseconds
    displayTotal += Double(now - publishedAt.uptimeNanoseconds) / 1e6
    if let previous = lastOutputNs {
      let gap = now - previous
      largestGapNs = max(largestGapNs, gap)
      if gap > 50_000_000 { outputGaps50 += 1 }
      if gap > 100_000_000 { outputGaps += 1 }
    }
    lastOutputNs = now
    displayCount += 1
    guard let timing, let ms = timing.milliseconds(now: now) else { return }
    if frameLatencyCount > 0 && frameLatencySource != timing.source {
      frameLatencyTotal = 0
      frameLatencyCount = 0
      frameLatencyErrorUs = 0
    }
    frameLatencyTotal += ms
    frameLatencyCount += 1
    frameLatencyErrorUs = max(frameLatencyErrorUs, timing.errorUs)
    frameLatencySource = timing.source
  }

  /// The Metal command was committed (render thread).
  private func nativeSubmitted(_ image: CVPixelBuffer, _ publication: Int, at: DispatchTime, timing: FrameLatencyAnchor?) {
    lock.lock()
    let countedHere = active && !multiScreenActive
    if countedHere { countDisplayLocked(from: at, timing: timing) }
    lock.unlock()
    guard countedHere else { return }
  }

  /// A new track: do not redraw a picture of the old one. Any thread.
  func trackChanged() {
    nativeVideo?.clear()
    lock.lock()
    hdrLatest = nil
    lock.unlock()
  }

  /// The HDR picture on the screen, for a snapshot.
  private var hdrLatest: RemoteColorFrame?
  var hdrFrame: RemoteColorFrame? {
    lock.lock()
    defer { lock.unlock() }
    return hdrLatest
  }

  /// HDR takes the same way as SDR, except that Flutter cannot stand in. False
  /// without the native view.
  func publishHDR(_ frame: RemoteColorFrame) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard active, let native else { return false }
    published &+= 1
    hdrLatest = frame
    let size = (frame.width, frame.height), sizeChanged = size != sourceSize
    sourceSize = size
    let at = DispatchTime.now()
    native.enqueue(.init(image: frame.decodedHDR, publication: published, hdrSerial: frame.serial,
                         submitted: { [weak self] in
      guard let self else { return }
      self.lock.lock()
      if self.active { self.countDisplayLocked(from: at, timing: nil) }
      self.lock.unlock()
    }), sizeChanged: sizeChanged)
    if sizeChanged {
      DispatchQueue.main.async { [weak self] in self?.announce(size) }
    }
    return true
  }

  /// Main thread.
  private func announce(_ size: (Int, Int)) {
    guard size != announced else { return }
    announced = size
    onSize?(size.0, size.1)
  }

  /// Main thread: Metal failed, Flutter draws from here on.
  func fallBackToTexture() {
    lock.lock()
    defer { lock.unlock() }
    native = nil
    if active { scheduleTextureNotificationLocked() }
  }

  func publish(_ image: CVPixelBuffer, colorShown: (() -> Void)? = nil, timing: FrameLatencyAnchor? = nil) {
    lock.lock()
    guard active else {
      lock.unlock()
      return
    }
    published &+= 1
    let size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
    let sizeChanged = size != sourceSize
    if sizeChanged {
      sourceSize = size
      pending.removeAll(keepingCapacity: true)
      backlog = 0
    }
    if let native {
      let publication = published, at = DispatchTime.now()
      native.enqueue(.init(image: image, publication: publication, submitted: { [weak self] in
        self?.nativeSubmitted(image, publication, at: at, timing: timing)
        if let colorShown { DispatchQueue.main.async(execute: colorShown) }
      }), sizeChanged: sizeChanged)
      if !multiScreenActive {
        latest = image  // snapshot
        counted = true
        // Flutter only needs to hear about the size in the Metal view.
        if sizeChanged { scheduleTextureNotificationLocked() }
        lock.unlock()
        return
      }
    }
    // strategy: M7
    if fifo {
      pending.append((image, published, colorShown, .now(), timing))
      if pending.count > 2 { pending.removeFirst() }
      if latest == nil { latest = image }  // snapshot / first frame
    } else {
      latest = image
      self.colorShown = colorShown
      frameTiming = timing
      publishedAt = .now()
      counted = false
    }
    scheduleTextureNotificationLocked()
    lock.unlock()
  }

  // The merged view draws its primary tile in Flutter. Keep feeding the
  // native view's latest slot so returning to it also works on a still screen.
  func setMultiScreenActive(_ enabled: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard multiScreenActive != enabled else { return }
    multiScreenActive = enabled
    pending.removeAll(keepingCapacity: true)
    backlog = 0
    if enabled { scheduleTextureNotificationLocked() }
  }

  // The platform thread only needs one wakeup for the frames still available.
  private func scheduleTextureNotificationLocked() {
    // strategy: M8
    guard !textureNotificationPending else { return }
    textureNotificationPending = true
    let platform = CFRunLoopGetMain()
    CFRunLoopPerformBlock(platform, CFRunLoopMode.commonModes.rawValue) { [weak self] in
      self?.flushTextureNotification()
    }
    CFRunLoopWakeUp(platform)
  }

  private func flushTextureNotification() {
    lock.lock()
    textureNotificationPending = false
    let image = pending.first?.image ?? latest
    let isActive = active
    lock.unlock()
    guard isActive, let image else { return }
    let size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
    announce(size)
    registry.textureFrameAvailable(textureId)
  }

  /// Turns smooth playback on or off (any thread).
  func setSmooth(_ on: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard fifo != on else { return }
    fifo = on
    if !on, let last = pending.last {
      latest = last.image
      shownPublication = last.publication
      colorShown = last.colorShown
      publishedAt = last.at
      frameTiming = last.timing
      counted = false
    }
    pending.removeAll()
    backlog = 0
    if !counted {
      scheduleTextureNotificationLocked()
    }
  }

  var publication: Int {
    lock.lock()
    defer { lock.unlock() }
    return published
  }

  func takeDisplayStats() -> (average: Double?, count: Int, gaps: Int, gaps50: Int, maxGapMs: Double?) {
    lock.lock()
    defer { lock.unlock() }
    defer {
      displayTotal = 0
      displayCount = 0
      outputGaps = 0
      outputGaps50 = 0
      largestGapNs = 0
    }
    return (displayCount > 0 ? displayTotal / Double(displayCount) : nil, displayCount,
            outputGaps, outputGaps50, largestGapNs > 0 ? Double(largestGapNs) / 1e6 : nil)
  }

  func takeFrameLatencyAverage() -> (ms: Double, errorMs: Double, source: String)? {
    lock.lock()
    defer { lock.unlock() }
    guard frameLatencyCount > 0 else { return nil }
    let result = (frameLatencyTotal / Double(frameLatencyCount), Double(frameLatencyErrorUs) / 1000, frameLatencySource)
    frameLatencyTotal = 0
    frameLatencyCount = 0
    frameLatencyErrorUs = 0
    frameLatencySource = ""
    return result
  }

  /// Encodes the latest decoded frame to PNG (safe to call off the main thread).
  func snapshotPNG() -> (data: Data, width: Int, height: Int)? {
    lock.lock()
    let buffer = active ? latest : nil
    lock.unlock()
    guard let buffer else { return nil }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard width > 0, height > 0 else { return nil }
    let renderBuffer: CVPixelBuffer
    if CVPixelBufferIsPlanar(buffer), let converted = RemoteNativeVideo.convertNV12ToBGRA(buffer) {
      renderBuffer = converted
    } else {
      renderBuffer = buffer
    }
    let ciImage = CIImage(cvPixelBuffer: renderBuffer)
    let context = CIContext(options: nil)
    guard let cgImage = context.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height)) else {
      return nil
    }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return (out as Data, width, height)
  }

  func dispose() {
    lock.lock()
    let wasActive = active
    active = false
    native?.clear(stop: true)
    latest = nil
    cachedBgra = nil
    pending.removeAll()
    colorShown = nil
    frameTiming = nil
    lock.unlock()
    onSize = nil
    if wasActive { registry.unregisterTexture(textureId) }
  }
}

/// One outgoing session: `open-remote viewer` negotiates with the remote host,
/// sends back its screen and sound, and forwards our mouse, keyboard and
/// clipboard. Lines of JSON go in; framed media and events come out.
final class RemoteViewerSession {
  enum Failure: Error { case helperMissing, start }

  let sessionID: String
  let unifiedDetachedWindows: Bool
  let texture: RemoteVideoTexture
  let chrome = DetachedSessionChrome()
  private let multiScreen: MultiScreenViewer
  private let windowViewer: WindowRemoteViewer
  private var colorMode = ""
  private var colorReported = false
  private var colorRequest = ""
  private var firstHDRSerial: UInt32 = 0
  private var presentedHDRSerial: UInt32 = 0
  private var pendingHDRDisplay: (UInt32, [String: Any])?
  private let process = Process()
  private let input: FileHandle
  private let commands = DispatchQueue(label: "org.openremote.app.viewer.commands")
  private let audio = RemoteAudioPlayer()
  private let microphoneSlots = DispatchSemaphore(value: 6)
  private var microphone: RemoteMicrophoneCapture?
  private var microphoneAvailable = false
  private var microphoneSequence: UInt32 = 0
  private var microphoneEpoch: UInt32?
  private var microphoneTimeout: DispatchWorkItem?
  private var microphoneInputUID: String?
  private let awdlSession = UUID()
  private let desktopSession: Bool
  private var closed = false
  private var ended = false
  private var retainPicture = false
  private var waitingForRelease = false
  private let onEvent: ([String: Any]) -> Void

  /// [onEvent] runs on the main thread; the last event is `ended`.
  init(
    sessionID: String = UUID().uuidString,
    registry: FlutterTextureRegistry, server: String, token: String, source: String, target: String,
    assistTarget: String = "", verifyCode: String = "", useFavoriteCode: Bool = false,
    saveFavoriteCode: Bool = false,
    mode: String, profile: String, observeStreamHealth: Bool = false, allowNativeVideo: Bool = false,
    unifiedDetachedWindows: Bool = false,
    onEvent: @escaping ([String: Any]) -> Void
  ) throws {
    guard let helper = RemoteHelper.url else { throw Failure.helperMissing }
    self.sessionID = sessionID
    self.unifiedDetachedWindows = unifiedDetachedWindows
    let inputPipe = Pipe()
    let outputPipe = Pipe()
    // A dead helper must not SIGPIPE the app.
    _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    input = inputPipe.fileHandleForWriting
    texture = RemoteVideoTexture(registry: registry, allowNativeVideo: allowNativeVideo)
    multiScreen = MultiScreenViewer(registry: registry)
    windowViewer = WindowRemoteViewer()
    self.onEvent = onEvent
    desktopSession = mode == "control" || mode == "view"
    texture.nativeVideo?.unavailable = { [weak self] in
      guard let self, !self.closed else { return }
      self.texture.fallBackToTexture()
      self.multiScreen.videoFailed(0)
      if let image = self.texture.copyPixelBuffer()?.takeRetainedValue() { self.multiScreen.picture(0, image) }
      self.emit(["kind": "native-display-unavailable"])
    }
    process.executableURL = helper
    texture.nativeVideo?.hdrShown = { [weak self] serial in self?.hdrPresented(serial) }
    texture.nativeVideo?.hdrUnavailable = { [weak self] in self?.colorUnavailable("h265-hdr") }
    multiScreen.chrome = chrome
    multiScreen.sessionID = sessionID
    multiScreen.unifiedWindows = unifiedDetachedWindows
    multiScreen.onTokensChanged = { [weak self] tokens, epoch in
      self?.emit(["kind": "multiscreen-tokens", "epoch": epoch, "tokens": tokens])
    }
    windowViewer.chrome = chrome
    windowViewer.sessionID = sessionID
    windowViewer.unifiedWindows = unifiedDetachedWindows
    multiScreen.sendInput = { [weak self] in self?.input($0) }
    multiScreen.onClosed = { [weak self] slot, epoch in self?.emit(["kind": "multiscreen-window-closed", "slot":slot,"epoch":epoch]) }
    multiScreen.onViewport = { [weak self] in self?.emit($0) }
    multiScreen.mainVideo = { [weak self] in self?.texture.nativeVideo }
    multiScreen.onMerged = { [weak self] in self?.texture.setMultiScreenActive($0) }
    windowViewer.sendInput = { [weak self] in self?.input($0) }
    windowViewer.sendCommand = { [weak self] in self?.send($0) }
    windowViewer.onEvent = { [weak self] in self?.emit($0) }
    let colorCodecs =
      [VideoDecoder.supportsColor("h265-444") ? ",h265-444" : "",
       texture.nativeVideo != nil && RemoteNativeVideo.supportsHDR && VideoDecoder.supportsColor("h265-hdr") ? ",h265-hdr" : ""].joined()
    let legacyCodecs = RemoteCodecs.argument(hevc: RemoteCodecs.canDecodeHEVC) + colorCodecs
    let codecs = AV1VideoDecoder.supported ? "av1," + legacyCodecs : legacyCodecs
    process.arguments = ["viewer", "-server", server, "-codecs", codecs]
    process.environment = RemoteHelper.environment
    process.standardInput = inputPipe
    process.standardOutput = outputPipe
    process.standardError = MainThreadWatchdog.stderr("viewer")
    process.terminationHandler = { MainThreadWatchdog.exit($0) }
    do { try process.run() } catch {
      texture.dispose()
      throw Failure.start
    }
    texture.onSize = { [weak self] w, h in
      self?.emit(["kind": "video-size", "width": w, "height": h])
    }
    // The token goes only through the private pipe, never argv or env.
    var connect: [String: Any] = ["kind": "connect", "token": token, "source": source, "mode": mode, "profile": profile]
    connect["receiveTiming"] = true
    connect["multiscreen"] = true
    connect["windowRemote"] = true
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

    let output = outputPipe.fileHandleForReading
    let texture = self.texture
    let audio = self.audio
    let multiScreen = self.multiScreen
    let windowViewer = self.windowViewer
    // strategy: S5
    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
      let render: (CVPixelBuffer) -> Void = { image in
        texture.publish(image)
        multiScreen.picture(0, image)
      }
      let decoder = VideoDecoder(onImage: render)
      let av1Decoder = AV1VideoDecoder(onImage: render)
      var colorDecoder: VideoDecoder?
      let useNativeNV12 = texture.nativeVideo != nil
      decoder.preferNativeNV12 = useNativeNV12
      av1Decoder.preferNativeNV12 = useNativeNV12
      var hdrSerial: UInt32 = 0
      var hdrTrack = false
      var decodedColor = false
      // Per-frame decode time, reported once a second with the display wait.
      var decodeTotal = 0.0, decodeCount = 0
      let receiveStats = ReceiveIntervalStats()
      var statsAt = DispatchTime.now()
      var reported = ""
      var displayedPicture = false
      let recoverStalls = true
      var stallRecovery = DecoderStallRecovery()
      let stallDiagnostics = recoverStalls ? DecoderStallDiagnostics() : nil
      let stallLog = Logger(subsystem: "org.openremote.app", category: "decoder-recovery")
      var lastMultiScreenPicture: UInt8?
      RemoteFrame.read(from: output) { kind, body in
        switch kind {
        case RemoteFrame.video, RemoteFrame.av1, RemoteFrame.videoTimed, RemoteFrame.av1Timed:
          let (kind, body, receiveStart) = unpackReceiveTiming(kind, body)
          guard kind != 0 else { break }
          let received: (() -> Void)? = receiveStart == nil ? nil : { receiveStats.record(receiveStart) }
          let started = DispatchTime.now()
          let before = texture.publication
          let av1 = kind == RemoteFrame.av1
          decodedColor = false
          if let colorDecoder {
            colorDecoder.decode(body, onDecoded: received)
          } else if av1 {
            av1Decoder.decode(body, onDecoded: received)
          } else {
            let beforeWall = DispatchTime.now().uptimeNanoseconds
            let wallUs = Int64(Date().timeIntervalSince1970 * 1_000_000)
            let afterWall = DispatchTime.now().uptimeNanoseconds
            let timing = afterWall >= beforeWall && afterWall - beforeWall <= 1_000_000
              ? FrameLatencyAnchor.read(body, wallUs: wallUs, now: beforeWall) : nil
            let renderTimed: ((CVPixelBuffer) -> Void)? = timing != nil ? { image in
              texture.publish(image, timing: timing)
              multiScreen.picture(0, image)
            } : nil
            decoder.decode(body, onFrame: renderTimed, onDecoded: received,
                           onVTSubmitStatus: stallDiagnostics?.submitted, onVTOutputStatus: stallDiagnostics?.completed)
          }
          let publication = texture.publication
          displayedPicture = colorDecoder == nil ? publication != before : decodedColor
          if let stallDiagnostics, colorDecoder == nil, !av1, decoder.hevc {
            if let reason = stallRecovery.observe(at: DispatchTime.now().uptimeNanoseconds, publication: publication,
                                                  failed: stallDiagnostics.takeFailure()) {
              decoder.recoverFromStall()
              self?.send(["kind": "request-keyframe"])
              stallLog.notice("Reset HEVC decoder and requested keyframe: \(reason.rawValue, privacy: .public) \(stallDiagnostics.snapshot(), privacy: .public)")
            }
          } else {
            _ = stallDiagnostics?.takeFailure()
            stallRecovery.interrupt()
          }
          // Say which codec is decoded (once, and again if it changes).
          let codec = av1 ? "AV1" : decoder.hevc ? "H.265" : "H.264"
          let name = "\(codec) · VideoToolbox (GPU)"
          if colorDecoder == nil, name != reported, av1 ? av1Decoder.ready : !decoder.needsKeyframe {
            reported = name
            DispatchQueue.main.async { self?.emit(["kind": "decoder", "decoder": name]) }
          }
          decodeTotal += Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
          decodeCount += 1
          let statsNow = DispatchTime.now()
          let windowNs = statsNow.uptimeNanoseconds - statsAt.uptimeNanoseconds
          if windowNs >= 1_000_000_000 {
            statsAt = statsNow
            var event: [String: Any] = ["kind": "local-frame-stats", "decodeMs": decodeTotal / Double(max(decodeCount, 1))]
            if let receive = receiveStats.take() { event["receiveIntervalMs"] = receive }
            let display = texture.takeDisplayStats()
            event["displayMs"] = display.average
            event["outputFps"] = Double(display.count) * 1e9 / Double(windowNs)
            event["largestOutputGapMs"] = display.maxGapMs
            event["outputGapsOver50Ms"] = display.gaps50
            event["outputGapsOver100Ms"] = display.gaps
            if let latency = texture.takeFrameLatencyAverage() {
              event["frameLatencyMs"] = latency.ms
              event["frameLatencyErrorMs"] = latency.errorMs
              event["frameLatencySource"] = latency.source
            }
            decodeTotal = 0
            decodeCount = 0
            DispatchQueue.main.async { self?.emit(event) }
          }
        case RemoteFrame.multiscreen:
          lastMultiScreenPicture = multiScreen.decode(body)
        case RemoteFrame.windowVideo:
          windowViewer.decode(body)
        case RemoteFrame.audio:
          audio.decode(body)
        case RemoteFrame.command, RemoteFrame.clipboardRich, RemoteFrame.windowControl:
          guard let event = try? JSONSerialization.jsonObject(with: body) as? [String: Any], event["kind"] is String
          else { return }
          if event["kind"] as? String == "cursor-state" {
            let cursor = event["cursor"] as? [String: Any]
            DispatchQueue.main.async { [weak self] in
              guard let self, !self.closed else { return }
              self.chrome.updateCursor(cursor)
              self.emit(event)
            }
            return
          }
          if event["kind"] as? String == "window-state" {
            windowViewer.notePendingState(event)
            DispatchQueue.main.async { [weak self] in
              guard let self, !self.closed else { return }
              self.emit(windowViewer.configureState(event))
            }
            return
          }
          if event["kind"] as? String == "multiscreen-state" {
            multiScreen.notePendingConfigure(event)
            DispatchQueue.main.async { [weak self] in
              guard let self, !self.closed else { return }
              self.emit(multiScreen.configure(event))
            }
            return
          }
          if event["kind"] as? String == "color-track" {
            let codec = event["codec"] as? String ?? ""
            let request = event["id"] as? String ?? ""
            hdrTrack = codec == "h265-hdr"
            let hdr = hdrTrack
            texture.trackChanged()
            stallRecovery.interrupt()
            colorDecoder = nil
            if codec == "h265-444" || hdr {
              colorDecoder = VideoDecoder(colorCodec: codec, onImage: { image in
                decodedColor = true
                if hdr {
                  hdrSerial = hdrSerial == .max ? 1 : hdrSerial + 1
                  if !texture.publishHDR(RemoteColorFrame(decodedHDR: image, serial: hdrSerial)) {
                    DispatchQueue.main.async { self?.colorUnavailable(codec, request: request) }
                  }
                } else {
                  texture.publish(image, colorShown: { [weak self] in self?.colorShown(codec, request: request) })
                }
              }, unavailable: {
                DispatchQueue.main.async { self?.colorUnavailable(codec, request: request) }
              })
            }
          }
          if event["kind"] as? String == "display-multiscreen-frame" {
            guard let slot = (event["slot"] as? NSNumber)?.uint8Value,
                  slot == lastMultiScreenPicture else { return }
            lastMultiScreenPicture = nil
          }
          if event["kind"] as? String == "display-frame" {
            guard displayedPicture else { return }
            if hdrTrack {
              let serial = hdrSerial
              DispatchQueue.main.async { self?.displayAfterHDR(serial, event) }
              return
            }
          }
          let firstHDR = event["kind"] as? String == "color-track" && hdrTrack ? (hdrSerial == .max ? 1 : hdrSerial + 1) : 0
          DispatchQueue.main.async {
            self?.receive(event)
            if firstHDR != 0 { self?.firstHDRSerial = firstHDR }
          }
        default: break
        }
      }
      try? output.close()
      // Deliver the last framed event (including signaling errors) before ended.
      DispatchQueue.main.async { self?.finish() }
    }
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
    if kind == "accepted" {
      multiScreen.canControl = event["mode"] as? String == "control"
      windowViewer.canControl = event["mode"] as? String == "control"
      if event["audio"] as? Bool == true { audio.start() }
    }
    switch kind {
    case "color-track":
      colorMode = event["codec"] as? String ?? ""
      colorReported = false
      colorRequest = event["id"] as? String ?? ""
      firstHDRSerial = 0
      presentedHDRSerial = 0
      pendingHDRDisplay = nil
    case "microphone-available":
      microphoneAvailable = true
    case "microphone-unavailable":
      microphoneAvailable = false
      stopMicrophone()
    case "microphone-setup", "microphone-ready", "microphone-error":
      guard let epoch = (event["epoch"] as? NSNumber)?.uint32Value, epoch == microphoneEpoch else { return }
      if kind == "microphone-setup" {
        guard microphoneTimeout != nil else { return }
        waitForMicrophone(epoch, seconds: 125, error: "virtual-device-install-cancelled")
        emit(["kind": "microphone-setup"])
      } else if kind == "microphone-ready" {
        guard microphoneTimeout != nil else { return }
        microphoneTimeout?.cancel()
        microphoneTimeout = nil
        authorizeMicrophone(epoch: epoch)
      } else {
        stopMicrophone(error: event["error"] as? String ?? "microphone-link-unavailable")
      }
      return
    case "state" where event["state"] as? String == "recovering":
      stopMicrophone()
    default:
      break
    }
    emit(event)
    if desktopSession, kind == "state", event["state"] as? String == "connected" {
      MacAWDL.shared.start(awdlSession) { [weak self] risk in
        self?.emit(["kind": "local-awdl-risk", "awdlRisk": risk])
        self?.send(["kind": "awdl-risk", "awdlRisk": risk])
      }
    }
  }

  private func emit(_ event: [String: Any]) {
    guard !closed || event["kind"] as? String == "ended" else { return }
    if event["kind"] as? String == "error" {
      retainPicture = ["session_rejoin", "network_unavailable"].contains(event["errorCode"] as? String ?? "")
    }
    onEvent(event)
  }

  private func send(_ command: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: command, options: .withoutEscapingSlashes) else { return }
    commands.async { [input] in try? input.write(contentsOf: data + Data([10])) }
  }

  /// A pointer or key event, as `hostio.Input` (kind move/click/wheel/key/text/release).
  func input(_ value: [String: Any]) {
    guard !closed else { return }
    send(["kind": "input", "input": value])
  }

  /// Clipboard request: {"action":"write","text":…} or {"action":"read"}.
  func clipboard(_ value: [String: Any]) {
    guard !closed else { return }
    send(["kind": value["id"] == nil ? "clipboard" : "clipboard-v2", "clip": value])
  }

  func setMuted(_ muted: Bool) { audio.setMuted(muted) }

  /// Captures the latest decoded frame as PNG on a background queue; delivers on main.
  func screenshot(_ done: @escaping ((data: Data, width: Int, height: Int)?) -> Void) {
    guard !closed else { return done(nil) }
    if colorMode == "h265-hdr" {
      guard let frame = texture.hdrFrame else { return done(nil) }
      DispatchQueue.global(qos: .userInitiated).async {
        let png = frame.snapshotPNG()
        DispatchQueue.main.async { done(png.map { ($0, frame.width, frame.height) }) }
      }
      return
    }
    let texture = self.texture
    DispatchQueue.global(qos: .userInitiated).async {
      let result = texture.snapshotPNG()
      DispatchQueue.main.async { done(result) }
    }
  }

  func setMicrophone(_ enabled: Bool, inputUID: String?, installDriver: Bool) {
    guard !closed else { return }
    if !enabled {
      stopMicrophone()
      return
    }
    if microphoneEpoch != nil {
      guard microphoneInputUID != inputUID else { return }
      stopMicrophone(notify: false)
    }
    guard microphoneAvailable else {
      emit(["kind": "microphone-state", "error": "microphone-link-unavailable"])
      return
    }
    microphoneSequence += 1
    let epoch = microphoneSequence
    microphoneEpoch = epoch
    microphoneInputUID = inputUID
    waitForMicrophone(epoch, seconds: 5, error: "microphone-link-unavailable")
    send(["kind": "microphone-start", "epoch": epoch, "installDriver": installDriver])
  }

  private func waitForMicrophone(_ epoch: UInt32, seconds: TimeInterval, error: String) {
    microphoneTimeout?.cancel()
    let timeout = DispatchWorkItem { [weak self] in
      guard let self, self.microphoneEpoch == epoch, self.microphoneTimeout != nil else { return }
      self.stopMicrophone(error: error)
    }
    microphoneTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
  }

  private func authorizeMicrophone(epoch: UInt32) {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      startMicrophone(epoch: epoch)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
        DispatchQueue.main.async {
          guard let self, self.microphoneEpoch == epoch else { return }
          if granted { self.startMicrophone(epoch: epoch) }
          else { self.stopMicrophone(error: "microphone-permission-denied") }
        }
      }
    default:
      stopMicrophone(error: "microphone-permission-denied")
    }
  }

  private func startMicrophone(epoch: UInt32) {
    let device = microphoneInputUID.flatMap(RemoteMicrophoneDevice.inputID(for:))
    if microphoneInputUID != nil && device == nil {
      stopMicrophone(error: "microphone-input-unavailable")
      return
    }
    let capture = RemoteMicrophoneCapture()
    let slots = microphoneSlots
    do {
      try capture.start(device: device, output: { [weak self] data in
        guard let self, data.count <= 1275, slots.wait(timeout: .now()) == .success else { return }
        let captured = DispatchTime.now().uptimeNanoseconds
        // Keep a short queue and serialize start, stop and packets on the pipe.
        DispatchQueue.main.async { [weak self] in
          guard let self, self.microphoneEpoch == epoch,
            DispatchTime.now().uptimeNanoseconds - captured < 100_000_000,
            let body = try? JSONSerialization.data(withJSONObject: [
              "kind": "microphone-packet", "epoch": epoch, "packet": data.base64EncodedString(),
            ])
          else { slots.signal(); return }
          self.commands.async { [input = self.input] in
            defer { slots.signal() }
            if DispatchTime.now().uptimeNanoseconds - captured < 100_000_000 {
              try? input.write(contentsOf: body + Data([10]))
            }
          }
        }
      }, onDeviceLost: { [weak self] in
        guard let self, self.microphoneEpoch == epoch else { return }
        self.stopMicrophone(error: "microphone-capture-failed")
      })
      microphone = capture
      emit(["kind": "microphone-state", "enabled": true])
    } catch {
      stopMicrophone(error: "microphone-capture-failed")
    }
  }

  private func stopMicrophone(error: String? = nil, notify: Bool = true) {
    let epoch = microphoneEpoch
    microphoneEpoch = nil
    microphoneTimeout?.cancel()
    microphoneTimeout = nil
    microphone?.stop()
    microphone = nil
    if let epoch { send(["kind": "microphone-stop", "epoch": epoch]) }
    if notify && (epoch != nil || error != nil) {
      var event: [String: Any] = ["kind": "microphone-state", "enabled": false]
      if let error { event["error"] = error }
      emit(event)
    }
  }

  func setSmooth(_ on: Bool) {
    texture.setSmooth(on)
    multiScreen.setSmooth(on)
  }

  /// Bitrate ceiling (`quality-set`) or resolution box and frame rate
  /// (`video-format-set`); answered by quality-*/video-* events.
  func launchApp(_ request: String, _ appID: String) {
    send(["kind": "launch-app", "id": request, "appId": appID])
  }

  func quality(_ value: [String: Any]) {
    if value["kind"] as? String == "desktop-window-info" {
      chrome.device = value["device"] as? String ?? "远程设备"
      chrome.port = value["toolbarPort"] as? String ?? ""
      chrome.key = value["deviceKey"] as? String ?? ""
      if let dark = value["dark"] as? Bool { chrome.dark = dark }
      if let accent = (value["accent"] as? NSNumber)?.intValue { chrome.accent = accent }
      if let lang = value["lang"] as? String { chrome.lang = lang }
      if let profile = (value["profile"] as? NSNumber)?.intValue { chrome.profile = profile }
      return
    }
    if value["kind"] as? String == "cursor-stream" {
      let enabled = value["enabled"] as? Bool == true
      chrome.setLocalCursorEnabled(enabled)
      send(value)
      return
    }
    if value["kind"] as? String == "desktop-window-stats" {
      chrome.rtt = value["rtt"] as? Int
      multiScreen.stats(value)
      return
    }
    if value["kind"] as? String == "multiscreen-presentation" {
      send(value)
      multiScreen.setSplit(value["enabled"] as? Bool == true, options: value)
      if value["enabled"] as? Bool == true {
        if let image = texture.copyPixelBuffer()?.takeRetainedValue() { multiScreen.picture(0, image) }
        send(["kind": "request-keyframe"])
      }
      return
    }
    if value["kind"] as? String == "window-resize-local",
       let slot = (value["slot"] as? NSNumber)?.intValue,
       let width = (value["width"] as? NSNumber)?.intValue,
       let height = (value["height"] as? NSNumber)?.intValue {
      _ = windowViewer.resizeFromCtl(slot: slot, width: width, height: height)
      return
    }
    if value["kind"] as? String == "window-focus-main" {
      windowViewer.focusMainWindow()
      return
    }
    guard let kind = value["kind"] as? String,
      ["multiscreen-set", "quality-set", "video-format-set", "video-codec-set", "display-mode-set", "session-set", "display-set",
       "display-add", "display-remove", "display-config", "display-primary", "display-confirm", "display-retry", "unlock-request",
       "cursor-stream",
       "window-list-request", "window-open", "window-close", "window-resize", "window-focus", "window-keyframe", "window-main-pause"].contains(kind)
    else { return }
    send(value)
  }

  func windowScreenshot(slot: Int, _ done: @escaping ((data: Data, width: Int, height: Int)?) -> Void) {
    guard !closed else { return done(nil) }
    let viewer = self.windowViewer
    DispatchQueue.global(qos: .userInitiated).async {
      let result = viewer.snapshotPNG(slot: slot)
      DispatchQueue.main.async { done(result) }
    }
  }

  func windowFrames() -> [[String: Any]] { windowViewer.windowFrames() }

  /// Idempotent; the helper exits and `ended` follows.
  func stop() {
    guard !closed else { return }
    if desktopSession { MacAWDL.shared.end(awdlSession) }
    multiScreen.close()
    windowViewer.closeAll()
    NativeVideoRegistry.shared.unregisterAll(sessionID: sessionID)
    stopMicrophone()
    closed = true
    audio.stop()
    texture.dispose()
    send(["kind": "input", "input": ["kind": "release"]])
    send(["kind": "stop"])
    commands.async { [input] in try? input.close() }
    let child = process
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if child.isRunning { child.terminate() } }
    if waitingForRelease || !child.isRunning { finish() }
  }

  private func finish() {
    // EOF may beat Flutter's retry callback. Keep the texture registered
    // until viewerStop (first replacement frame or recovery cancellation).
    if retainPicture && !closed {
      retainPicture = false
      stopMicrophone()
      audio.stop()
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
