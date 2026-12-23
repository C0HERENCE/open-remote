// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Screen (and optionally system sound) capture → H.264 / Opus.
@available(macOS 12.3, *)
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
  static let maximumBitrate = 500_000_000
  private var stream: SCStream?
  private var encoder: VideoEncoder?
  private var hdrConverter: HDR10Converter?
  // videoQueue only: the newest picture, how many idle frames re-encoded it
  // since, and when it arrived.
  private var lastImage: CVPixelBuffer?
  private var videoPaused = false  // videoQueue only
  private var settled = 0
  private var lastFresh = DispatchTime.now()
  private var frameInterval = DispatchTimeInterval.milliseconds(33)
  /// Re-encodes of a still picture (lets the encoder sharpen it); after
  /// that nothing is sent until the screen changes.
  private static let settleFrames = 6
  private var audio: OpusEncoder?
  private let videoWork = CaptureWork(DispatchQueue(label: "org.openremote.app.screen", qos: .userInteractive))
  private var videoQueue: DispatchQueue { videoWork.queue }
  private let audioQueue = DispatchQueue(label: "org.openremote.app.audio", qos: .userInitiated)
  private var reportFrameAverages: ((Double?, Double?, Double?, Int, Int) -> Void)?
  // Read and updated only by the SCK callback after capture starts.
  private var nextFrameStats = DispatchTime.distantFuture
  private var statsWindowStart = DispatchTime.now()
  private var completeFrames = 0
  private var captureTiming = CaptureTiming()
  private var frameSampler = SourceFrameSampler()
  private let machTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
  }()
  private var stopped = false
  private let onError: (ScreenStreamer, Error) -> Void
  private(set) var display: CGDirectDisplayID = 0
  private var config: SCStreamConfiguration?
  /// The encoded picture, once started.
  private(set) var size = (0, 0)
  private var showsCursor = true
  private var cursorUpdate: Task<Void, Never>?
  private var updatingFormat = false
  private var effectiveFPS = 0
  private var videoSize = (0, 0)  // videoQueue after start
  private var resize: Resize?    // videoQueue only
  private var holdVideo = false  // videoQueue only

  private struct Resize {
    let size: (Int, Int)
    var firstImage: CVPixelBuffer?
  }

  enum FormatUpdate {
    case cadence, resized, rejected(String), restart
  }

  init(onError: @escaping (ScreenStreamer, Error) -> Void) { self.onError = onError }

  /// Windows left out of the picture (the privacy screen's covers).
  var excludedWindows: () -> [CGWindowID] = { [] }
  private var target: SCDisplay?

  private func filter(_ display: SCDisplay, _ content: SCShareableContent) -> SCContentFilter {
    let excluded = Set(excludedWindows())
    let windows = excluded.isEmpty ? [] : content.windows.filter { excluded.contains($0.windowID) }
    return SCContentFilter(display: display, excludingWindows: windows)
  }

  /// The excluded windows changed: capture without them, then [done].
  func updateExclusions(_ done: @escaping () -> Void = {}) {
    guard let target else { return done() }
    Task { @MainActor [weak self] in
      defer { done() }
      // All windows: a cover still transparent does not count as on screen.
      guard let self, let stream = self.stream,
        let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      else { return }
      try? await stream.updateContentFilter(self.filter(target, content))
    }
  }

  /// Captures the main display scaled to fit [limitWidth]×[limitHeight].
  @MainActor
  func start(
    codec: String, audio withAudio: Bool, limitWidth: Int, limitHeight: Int, fps: Int, bitrate: Int,
    display requestedDisplay: CGDirectDisplayID? = nil, holdVideo: Bool = false,
    initialContent: SCShareableContent? = nil,
    video: @escaping (Data) -> Bool, sound: @escaping (Data) -> Void,
    reportFrameAverages: @escaping (Double?, Double?, Double?, Int, Int) -> Void
  ) async throws {
    let virtual = VirtualDisplay.shared
    var preferred = requestedDisplay
    var createdVirtual = false
    if preferred == nil, VirtualDisplay.needed {
      createdVirtual = virtual.displayID == 0
      let id = virtual.create()
      guard id != 0 else { throw RemoteMediaError.noDisplay }
      preferred = id
    }
    guard !stopped else { throw CancellationError() }
    var content: SCShareableContent
    if let initialContent, let preferred, !createdVirtual, excludedWindows().isEmpty,
      preferred == virtual.displayID, VirtualDisplay.needed,
      initialContent.displays.contains(where: { $0.displayID == preferred && VirtualDisplay.isUsable(preferred) }) {
      content = initialContent
    } else {
      content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }
    guard !stopped else { throw CancellationError() }
    if preferred == nil, !content.displays.contains(where: { VirtualDisplay.isUsable($0.displayID) }) {
      createdVirtual = virtual.displayID == 0
      let id = virtual.create()
      guard id != 0 else { throw RemoteMediaError.noDisplay }
      preferred = id
    }
    let target: SCDisplay?
    if let preferred {
      // WindowServer can report an online display before ScreenCaptureKit
      // includes it after a display topology change.
      for _ in 0..<10 {
        if content.displays.contains(where: { $0.displayID == preferred && VirtualDisplay.isUsable(preferred) }),
          !createdVirtual || virtual.selectConfiguredMode(preferred) {
          break
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        guard !stopped else { throw CancellationError() }
        content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !stopped else { throw CancellationError() }
      }
      if createdVirtual && !virtual.selectConfiguredMode(preferred) { throw RemoteMediaError.noDisplay }
      target = content.displays.first { $0.displayID == preferred && VirtualDisplay.isUsable(preferred) }
    } else {
      let usable = content.displays.filter { VirtualDisplay.isUsable($0.displayID) }
      let physical = usable.filter { !virtual.contains($0.displayID) }
      target = physical.first { $0.displayID == CGMainDisplayID() } ?? physical.first ?? usable.first
    }
    guard let target else { throw RemoteMediaError.noDisplay }
    self.target = target
    let (width, height) = fittedSize(target, limitWidth: limitWidth, limitHeight: limitHeight)
    let refresh = Self.displayRefresh(target.displayID)
    let fps = min(fps, refresh ?? fps)
    self.holdVideo = holdVideo
    effectiveFPS = fps
    let config = SCStreamConfiguration()
    if codec == "h265-hdr" {
      #if arch(arm64)
      guard #available(macOS 15.0, *),
            let screen = Self.screen(target.displayID), screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1,
            let converter = HDR10Converter(width: width, height: height)
      else { throw RemoteMediaError.colorUnavailable }
      config.captureDynamicRange = .hdrCanonicalDisplay
      config.pixelFormat = kCVPixelFormatType_64RGBAHalf
      config.colorSpaceName = CGColorSpace.extendedLinearSRGB
      hdrConverter = converter
      #else
      throw RemoteMediaError.colorUnavailable
      #endif
    } else {
      config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    encoder = try VideoEncoder(codec: codec, width: width, height: height, fps: fps, bitrate: bitrate, output: video)
    encoderName = encoder?.name ?? encoderName
    frameInterval = .microseconds(1_000_000 / max(fps, 1))
    size = (width, height)
    videoSize = size
    config.width = width
    config.height = height
    // At the display's full refresh rate, let WindowServer pace delivery (.zero)
    // and use an explicit interval only when throttling below display refresh.
    config.minimumFrameInterval = Self.minimumInterval(fps: fps, refresh: refresh)
    // strategy: H3
    config.queueDepth = 3
    config.showsCursor = showsCursor
    self.config = config
    var captureAudio = false
    if #available(macOS 13.0, *), withAudio {
      audio = try OpusEncoder(output: sound)
      config.capturesAudio = true
      config.excludesCurrentProcessAudio = true
      config.sampleRate = 48_000
      config.channelCount = 2
      captureAudio = true
    }
    let capture = SCStream(filter: filter(target, content), configuration: config, delegate: self)
    stream = capture
    try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
    if #available(macOS 13.0, *), captureAudio {
      try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
    }
    self.reportFrameAverages = reportFrameAverages
    statsWindowStart = .now()
    completeFrames = 0
    nextFrameStats = .now() + .seconds(1)
    do {
      try await capture.startCapture()
      MainThreadWatchdog.shared.capture("started")
    } catch {
      MainThreadWatchdog.shared.capture("failed", code: (error as NSError).code)
      throw error
    }
    guard !stopped else {
      try? await capture.stopCapture()
      throw CancellationError()
    }
    display = target.displayID
  }

  @MainActor
  func stop() async {
    guard !stopped else { return }
    stopped = true
    let old = stream
    stream = nil
    if let old {
      // replayd can disappear without invoking the stop completion. Do not
      // let an abandoned XPC request retain the encoder or block the next host.
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let gate = CaptureStopGate(continuation)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { gate.resume() }
        old.stopCapture { _ in gate.resume() }
      }
    }
    await withCheckedContinuation { continuation in
      videoWork.async {
        self.encoder?.drain()
        self.encoder = nil
        self.lastImage = nil
        self.resize = nil
        self.reportFrameAverages = nil
        continuation.resume()
      }
    }
  }

  private func fittedSize(_ target: SCDisplay, limitWidth: Int, limitHeight: Int) -> (Int, Int) {
    let mode = VirtualDisplay.shared.extent(target.displayID)
    // Native pixels (Retina), not points. The original-size preset on a
    // managed virtual screen follows its logical desktop.
    let nativeWidth = max(target.width, mode?.pixelWidth ?? 0)
    let nativeHeight = max(target.height, mode?.pixelHeight ?? 0)
    let original = (limitWidth, limitHeight) == (7680, 4320) || (limitWidth, limitHeight) == (4320, 7680)
    let follow = original && VirtualDisplay.shared.contains(target.displayID)
    return Self.fit(nativeWidth, nativeHeight,
                    limitWidth: follow ? min(limitWidth, mode?.width ?? nativeWidth) : limitWidth,
                    limitHeight: follow ? min(limitHeight, mode?.height ?? nativeHeight) : limitHeight)
  }

  static func fit(_ width: Int, _ height: Int, limitWidth: Int, limitHeight: Int) -> (Int, Int) {
    let scale = min(Double(limitWidth) / Double(width), Double(limitHeight) / Double(height), 1.0)
    return (max(2, Int(Double(width) * scale) & ~1), max(2, Int(Double(height) * scale) & ~1))
  }

  static func displayRefresh(_ display: CGDirectDisplayID) -> Int? {
    if VirtualDisplay.shared.contains(display),
       let refresh = CGDisplayCopyDisplayMode(display)?.refreshRate, refresh >= 1 {
      return Int(refresh.rounded())
    }
    guard let maximum = screen(display)?.maximumFramesPerSecond, maximum > 0 else { return nil }
    return maximum
  }

  private static func screen(_ display: CGDirectDisplayID) -> NSScreen? {
    NSScreen.screens.first {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
    }
  }

  static func minimumInterval(fps: Int, refresh: Int?) -> CMTime {
    if let refresh, fps >= refresh { return .zero }
    return CMTime(value: 1, timescale: Int32(fps + 1))
  }

  /// Reuse the same configuration fields on the running stream. Audio,
  /// color, and capture geometry stay independent of the output dimensions.
  private func configuration(from current: SCStreamConfiguration) -> SCStreamConfiguration {
    let next = SCStreamConfiguration()
    next.width = current.width
    next.height = current.height
    next.minimumFrameInterval = current.minimumFrameInterval
    next.queueDepth = current.queueDepth
    next.pixelFormat = current.pixelFormat
    next.colorSpaceName = current.colorSpaceName
    next.sourceRect = current.sourceRect
    next.destinationRect = current.destinationRect
    next.scalesToFit = current.scalesToFit
    next.showsCursor = showsCursor
    if #available(macOS 13.0, *) {
      next.capturesAudio = current.capturesAudio
      next.excludesCurrentProcessAudio = current.excludesCurrentProcessAudio
      next.sampleRate = current.sampleRate
      next.channelCount = current.channelCount
    }
    if #available(macOS 15.0, *) { next.captureDynamicRange = current.captureDynamicRange }
    return next
  }

  /// Whether the cursor is drawn into the picture (the viewer's "被控端鼠标").
  func setShowsCursor(_ show: Bool) {
    showsCursor = show
    Task { @MainActor [weak self] in self?.updateCursor() }
  }

  @MainActor
  private func updateCursor() {
    guard !updatingFormat, cursorUpdate == nil, let stream, let config, config.showsCursor != showsCursor else { return }
    let next = configuration(from: config)
    cursorUpdate = Task { @MainActor [weak self] in
      let applied: Bool
      do {
        try await stream.updateConfiguration(next)
        applied = true
      } catch {
        applied = false
      }
      guard let self, self.stream === stream else { return }
      if applied { self.config = next }
      self.cursorUpdate = nil
      // Only retry here when the user's choice changed while the call was in flight.
      if next.showsCursor != self.showsCursor { self.updateCursor() }
    }
  }

  private func onVideoQueue<T>(_ work: @escaping () -> T) async -> T {
    await withCheckedContinuation { continuation in
      videoWork.async { continuation.resume(returning: work()) }
    }
  }

  @MainActor
  func updateFormat(
    codec: String, limitWidth: Int, limitHeight: Int, sameLimits: Bool, fps: Int, bitrate: Int,
    output: @escaping (Data) -> Bool
  ) async -> FormatUpdate {
    guard !updatingFormat, let stream, let target else { return .restart }
    updatingFormat = true
    defer {
      updatingFormat = false
      updateCursor()
    }
    if let cursorUpdate { await cursorUpdate.value }
    guard !stopped, let config else { return .restart }

    let dimensions = sameLimits ? size : fittedSize(target, limitWidth: limitWidth, limitHeight: limitHeight)
    let refresh = Self.displayRefresh(display)
    let fps = min(fps, refresh ?? fps)
    let next = configuration(from: config)
    next.width = dimensions.0
    next.height = dimensions.1
    next.minimumFrameInterval = Self.minimumInterval(fps: fps, refresh: refresh)

    if dimensions == size {
      if next.minimumFrameInterval == config.minimumFrameInterval, fps == effectiveFPS { return .cadence }
      do {
        try await stream.updateConfiguration(next)
        guard !stopped else { return .restart }
        let applied = await onVideoQueue {
          guard self.encoder?.setExpectedFrameRate(fps) == true else { return false }
          self.frameInterval = .microseconds(1_000_000 / fps)
          return true
        }
        if applied {
          self.config = next
          effectiveFPS = fps
          return .cadence
        }
      } catch {
        RemoteTrace.shared.add("sck-cadence-update-error", 1)
      }
      // The legacy path can establish cadence on encoders that reject live
      // property changes. Reuse the old configuration until that restart.
      try? await stream.updateConfiguration(config)
      return .restart
    }

    let replacement: VideoEncoder
    let converter: HDR10Converter?
    do {
      replacement = try VideoEncoder(codec: codec, width: dimensions.0, height: dimensions.1,
                                     fps: fps, bitrate: bitrate, output: output)
      converter = codec == "h265-hdr" ? HDR10Converter(width: dimensions.0, height: dimensions.1) : nil
      if codec == "h265-hdr", converter == nil { throw RemoteMediaError.colorUnavailable }
    } catch {
      return .rejected(error.localizedDescription)
    }
    await onVideoQueue {
      self.resize = Resize(size: dimensions)
    }
    do {
      try await stream.updateConfiguration(next)
      // Even a still desktop gets a chance to provide a complete frame at
      // the new size. Leave old-size samples and cached pictures behind.
      for _ in 0..<18 {
        guard !stopped else { return .restart }
        if await onVideoQueue({ self.resize?.firstImage != nil }) {
          await onVideoQueue {
            self.encoder?.drain()
            self.encoder = replacement
            self.hdrConverter = converter
            self.videoSize = dimensions
            self.frameInterval = .microseconds(1_000_000 / fps)
            self.frameSampler.reset()
            self.lastImage = nil
            self.settled = 0
          }
          self.config = next
          self.size = dimensions
          self.effectiveFPS = fps
          self.encoderName = replacement.name
          return .resized
        }
        try await Task.sleep(nanoseconds: 10_000_000)
      }
    } catch {
      RemoteTrace.shared.add("sck-size-update-error", 1)
    }

    let restored = configuration(from: config)
    do {
      try await stream.updateConfiguration(restored)
      self.config = restored
      await onVideoQueue { self.resize = nil }
      return .rejected("ScreenCaptureKit did not deliver the requested video size")
    } catch {
      return .restart
    }
  }

  /// Called after the format reply has been enqueued on the framed pipe.
  func releaseFormatVideo() {
    videoWork.async {
      if let image = self.resize?.firstImage {
        self.lastImage = image
        self.lastFresh = .now()
      }
      self.resize = nil
      self.holdVideo = false
      if !self.videoPaused, let image = self.lastImage { self.encode(image) }
    }
  }

  func setVideoPaused(_ paused: Bool) {
    videoWork.async { [weak self] in
      guard let self, self.videoPaused != paused else { return }
      self.videoPaused = paused
      if paused { self.frameSampler.reset() }
      if !paused, let image = self.lastImage { self.encode(image) }
    }
  }

  func requestKeyframe() {
    videoWork.async { [weak self] in
      guard let self else { return }
      self.encoder?.requestKeyframe()
      // A still screen sends nothing, so answer with the last picture now.
      if !self.videoPaused, let image = self.lastImage, (self.hdrConverter != nil || DispatchTime.now() > self.lastFresh + self.frameInterval) {
        self.encode(image)
      }
    }
  }
  /// What encodes the picture, for the viewer's stats.
  private(set) var encoderName = "H.264 · VideoToolbox"
  func setBitrate(_ bitrate: Int, completion: ((Bool) -> Void)? = nil) {
    videoWork.async { [weak self] in
      let applied = self?.encoder?.setBitrate(bitrate) == true
      if let completion { DispatchQueue.main.async { completion(applied) } }
    }
  }

  private func encode(_ image: CVPixelBuffer, source: SourceFrameStamp? = nil) {
    guard !holdVideo, resize == nil,
          CVPixelBufferGetWidth(image) == videoSize.0, CVPixelBufferGetHeight(image) == videoSize.1 else { return }
    guard let converter = hdrConverter else {
      encoder?.encode(image, source: source)
      return
    }
    guard let converted = converter.convert(image) else {
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.stopped else { return }
        self.onError(self, RemoteMediaError.colorUnavailable)
      }
      return
    }
    encoder?.encode(converted, source: source)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    MainThreadWatchdog.shared.capture("failed", code: (error as NSError).code)
    DispatchQueue.main.async { [weak self] in
      guard let self, self.stream === stream else { return }
      self.onError(self, error)
    }
  }

  private func reportFrameStatsIfDue(_ now: DispatchTime) {
    guard now >= nextFrameStats else { return }
    let expired = now >= nextFrameStats + .seconds(2)
    let windowSecs = Double(now.uptimeNanoseconds - statsWindowStart.uptimeNanoseconds) / 1e9
    let presentFps: Double? = windowSecs >= 0.2 ? Double(completeFrames) / windowSecs : nil
    completeFrames = 0
    statsWindowStart = now
    nextFrameStats = now + .seconds(1)
    let capture = captureTiming.takeAverage(now: mach_absolute_time(), numer: machTimebase.numer, denom: machTimebase.denom)
    let encode = encoder?.takeEncodeStats()
    // Continuous 4K capture can starve a sibling timer on this queue. Report
    // here as new pictures arrive, and discard old samples after a long gap.
    if !expired, capture != nil || encode != nil || presentFps != nil {
      reportFrameAverages?(capture, encode?.average, presentFps, encode?.count ?? 0, encode?.dropped ?? 0)
    }
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    let received = mach_absolute_time()
    guard sample.isValid else { return }
    switch type {
    case .screen:
      videoWork.run()
      let wallUs = Date().timeIntervalSince1970 * 1_000_000
      let afterWall = mach_absolute_time()
      guard
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
          as? [[SCStreamFrameInfo: Any]],
        let raw = attachments.first?[.status] as? Int
      else { return }
      if raw == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer {
        let dimensions = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
        if let pending = resize {
          if dimensions == pending.size { resize?.firstImage = image }
          return
        }
        guard dimensions == videoSize else { return }
        completeFrames += 1
        let shown = attachments.first?[.displayTime] as? UInt64 ?? 0
        captureTiming.add(display: shown, received: received, numer: machTimebase.numer, denom: machTimebase.denom)
        let source = videoPaused ? nil : frameSampler.sample(
          display: shown, received: received, afterWall: afterWall,
          numer: machTimebase.numer, denom: machTimebase.denom, wallUs: Int64(wallUs))
        if RemoteTrace.shared.enabled, let shown = attachments.first?[.displayTime] as? UInt64 {
          RemoteTrace.shared.add("sck", RemoteTrace.since(machTime: shown))
        }
        lastImage = image
        lastFresh = .now()
        settled = 0
        if !videoPaused {
          encode(image, source: source)
          reportFrameStatsIfDue(lastFresh)
        }
      } else if !videoPaused, raw == SCFrameStatus.idle.rawValue, settled < Self.settleFrames, let image = lastImage {
        // strategy: H4
        settled += 1
        if hdrConverter == nil { encode(image) }
      }
    default:
      audio?.consume(sample)
    }
  }
}
