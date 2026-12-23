// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreImage
import CoreVideo
import Metal
import OSLog
import QuartzCore

/// Scheduling arithmetic shared by the renderer and its offline tests.
struct MacPresentationSchedule {
  enum Mode: Equatable {
    case arrival
    case sustained
    case timed
  }

  static func mode(onArrival: Bool, sustained: Bool, timed: Bool) -> Mode {
    if onArrival { return .arrival }
    if sustained { return .sustained }
    if timed { return .timed }
    return .arrival
  }

  static func takesOnArrival(enabled: Bool, visible: Bool, hdr: Bool, period: Double) -> Bool {
    enabled && visible && !hdr && period > 0 && period <= 0.012
  }

  static func target(now: Double, announced: Double, period: Double, lead: Double, used: Double) -> Double {
    var next = announced + ((now + lead - announced) / period).rounded(.up) * period
    if next < used + period / 2 { next += period }
    return next
  }

  private(set) var outstanding = 0
  private var handedAt = 0.0
  private(set) var epoch: UInt64 = 0

  mutating func reset() {
    outstanding = 0
    epoch &+= 1
  }

  mutating func submit(at now: Double) {
    outstanding += 1
    handedAt = now
  }

  mutating func take(epoch: UInt64) {
    if epoch == self.epoch { outstanding = max(0, outstanding - 1) }
  }

  mutating func busyUntil(now: Double, period: Double) -> Double? {
    guard period > 0, outstanding > 0 else { return nil }
    if now - handedAt < 3 * period { return handedAt + 3 * period }
    reset()  // A hidden layer can stop reporting presentation.
    return nil
  }
}

/// Keep sparse updates on the timed path. Only observe decoder arrivals, so a
/// delayed presentation callback cannot make a still picture look busy.
struct MacArrivalCadence {
  private var recent: [Double] = []
  var sustained: Bool { recent.count == 12 }

  mutating func record(_ now: Double) {
    if let last = recent.last, now <= last || now - last > 0.040 { recent.removeAll(keepingCapacity: true) }
    recent.append(now)
    while recent.count > 12 || now - recent[0] > 0.180 { recent.removeFirst() }
  }
}

/// Frames, SDR and HDR, go from the decoder's IOSurface straight to a
/// CAMetalLayer, without Flutter's texture, raster and layer transaction.
/// Both take the same way; a change only swaps the layer inside the view, once
/// the new one has a picture.
///
/// Timed 60 Hz SDR can retain one preceding frame across a decode burst. On visible high-refresh SDR
/// displays (90 Hz and above), frames are submitted as soon as the slot and
/// layer are ready (`outstanding == 0`), without waiting for a fixed pre-vsync
/// timer whose lead time can fall inside WindowServer's compositor cutoff and
/// lock 120 Hz into a 60 Hz limit cycle. The layer stays display-synced.
/// Lower refresh rates (60/75 Hz), HDR, and occluded windows stay on the timed
/// path.
final class RemoteNativeVideo {
  struct Frame {
    let image: CVPixelBuffer
    let publication: Int
    /// 10-bit BT.2020 PQ instead of BGRA when not 0. Counts up.
    var hdrSerial: UInt32 = 0
    var hdr: Bool { hdrSerial != 0 }
    /// Metal command committed (render thread).
    let submitted: () -> Void
  }

  /// How long before the refresh's target time to take the newest frame.
  /// Drawing and composing take about the same time at any refresh rate. At
  /// 120 Hz a fifth of the interval was too short for up to half of the frames:
  /// shown a refresh late, they also cost the next frame its refresh (see
  /// queuedLocked). Much longer makes every frame older.
  static func lead(_ period: Double) -> Double {
    if shortLead { return 0.2 * period }
    if period > 0.012 {
      // On 60/75 Hz timed displays, Metal draw under VideoToolbox decode load
      // reaches 3.5-6.8 ms; a 3.3 ms (0.2*period) lead misses WindowServer's
      // cutoff and locks into alternating 30 Hz `busy` skips.
      return min(max(0.42 * period, 0.007), 0.45 * period)
    }
    return min(max(0.2 * period, 0.0025), 0.3 * period)
  }
  private static let arrival60 = true
  private static let shortLead = false
  private static let schedulingMode = MacPresentationSchedule.mode(
    onArrival: false,
    sustained: false,
    timed: false
  )
  private static let alwaysOnArrival = schedulingMode == .arrival
  private static let sustainedOnly = schedulingMode == .sustained
  fileprivate static let arrivalScheduling = schedulingMode != .timed
  private var cadence = MacArrivalCadence()
  fileprivate static let sparseSyncEnabled = true
  private var lastArrival = 0.0
  private var continuous = false

  fileprivate var syncingMotion: Bool {
    lock.lock()
    defer { lock.unlock() }
    return continuous
  }

  // One outstanding timer during motion. A dropped frame should not toggle
  // the layer. Switch back before the first picture after a real idle spell.
  private func checkMotion() {
    lock.lock()
    if stopped {
      lock.unlock()
      return
    }
    let remaining = lastArrival + 0.100 - CACurrentMediaTime()
    if remaining <= 0 { continuous = false }
    lock.unlock()
    view?.updatePresentationVisibility()
    if remaining > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in self?.checkMotion() }
    }
  }

  private struct YuvParams {
    var range: SIMD4<Float>
    var coeff: SIMD4<Float>
    var chromaShift: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
  }

  private static func yuvParams(for image: CVPixelBuffer, width: Int, height: Int) -> YuvParams {
    let fullRange = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let range: SIMD4<Float> = fullRange
      ? SIMD4(0, 1.0 / 255.0, 128, 1.0 / 255.0)
      : SIMD4(16, 1.0 / 219.0, 128, 1.0 / 224.0)
    let matrix = CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil) as? String
    let is601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
    let coeff: SIMD4<Float> = is601
      ? SIMD4(1.402, -0.34413629, -0.71413629, 1.772)
      : SIMD4(1.5748, -0.18732427, -0.46812427, 1.8556)
    let chromaLoc = CVBufferCopyAttachment(image, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
    let shift: SIMD2<Float>
    if chromaLoc == (kCVImageBufferChromaLocation_Center as String) {
      shift = .zero
    } else if chromaLoc == (kCVImageBufferChromaLocation_TopLeft as String) {
      shift = SIMD2(0.5 / Float(max(width, 1)), 0.5 / Float(max(height, 1)))
    } else {
      // MPEG-2 / H.265 / H.264 default: chroma_location=left.
      shift = SIMD2(0.5 / Float(max(width, 1)), 0)
    }
    return YuvParams(range: range, coeff: coeff, chromaShift: shift)
  }

  private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex {
      float4 position [[position]];
      float2 uv;
    };
    struct YuvParams {
      float4 range;
      float4 coeff;
      float2 chromaShift;
      float2 pad;
    };
    vertex Vertex videoVertex(uint id [[vertex_id]], constant float2 &scale [[buffer(0)]]) {
      float2 uv = float2((id << 1) & 2, id & 2);
      return { float4((uv * float2(2, -2) + float2(-1, 1)) * scale, 0, 1), uv };
    }
    fragment half4 videoFragment(Vertex in [[stage_in]], texture2d<half> image [[texture(0)]]) {
      if (any(in.uv < 0.0) || any(in.uv > 1.0)) return half4(0, 0, 0, 1);
      constexpr sampler linear(filter::linear, address::clamp_to_edge);
      return half4(image.sample(linear, in.uv).rgb, 1);
    }
    fragment float4 videoFragmentNV12(
      Vertex in [[stage_in]],
      texture2d<float> luma [[texture(0)]],
      texture2d<float> chroma [[texture(1)]],
      constant YuvParams &yuv [[buffer(0)]]
    ) {
      if (any(in.uv < 0.0) || any(in.uv > 1.0)) return float4(0, 0, 0, 1);
      constexpr sampler linear(filter::linear, address::clamp_to_edge);
      float y = (luma.sample(linear, in.uv).r * 255.0 - yuv.range.x) * yuv.range.y;
      float2 uv = (chroma.sample(linear, in.uv + yuv.chromaShift).rg * 255.0 - yuv.range.z) * yuv.range.w;
      float3 rgb = float3(
        y + yuv.coeff.x * uv.y,
        y + yuv.coeff.y * uv.x + yuv.coeff.z * uv.y,
        y + yuv.coeff.w * uv.x
      );
      return float4(saturate(rgb), 1.0);
    }
    """

  private let device: MTLDevice
  private let commands: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let nv12Pipeline: MTLRenderPipelineState
  private let cache: CVMetalTextureCache
  private let worker = DispatchQueue(
    label: "org.openremote.app.viewer.metal", qos: .userInteractive, autoreleaseFrequency: .workItem)

  private let lock = NSLock()
  // Core Animation runs presented handlers while holding the drawable's own
  // lock, and render() holds `lock` while it calls addPresentedHandler. Taking
  // `lock` inside the handler deadlocked the two (and then the main thread),
  // so the handler only hops here and the accounting runs afterwards, in order.
  private let presented = DispatchQueue(label: "org.openremote.app.viewer.presented", qos: .userInteractive)
  private weak var layer: CAMetalLayer?
  private var layerHDR = false
  private var switching = false  // the view has been asked for the other layer
  private var drawableSize = CGSize.zero
  // Two arrivals can straddle the same sampling deadline. Keep the older
  // picture for this tick only, with a hard age bound at drawable acquisition.
  private var preceding: (frame: Frame, expires: Double)?
  private var latestAt = 0.0
  private var latest: Frame?  // kept to redraw after a resize
  private var generation: UInt64 = 0
  private var waiting = false  // `latest` has not been drawn yet
  private var redraw = false
  private var running = false
  private var stopped = false
  private var link: CVDisplayLink?
  private var linkDisplay: CGDirectDisplayID = 0
  private var refresh = (target: 0.0, period: 0.0)  // the latest one announced
  private var usedTarget = 0.0  // of the refresh the last frame was handed over for
  private var presentation = MacPresentationSchedule()
  private var visible = false
  private var presentationRetry: Double?
  // Set before the decoder starts, invoked on main.
  var unavailable: (() -> Void)?
  /// This HDR frame is on an HDR screen.
  var hdrShown: ((UInt32) -> Void)?
  var hdrUnavailable: (() -> Void)?
  private lazy var colors = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])  // render thread

  // Main thread only.
  fileprivate weak var view: NativeVideoSurface?
  private var presentedHDR: UInt32 = 0
  private var headroomCheck: DispatchWorkItem?

  static var supportsHDR: Bool {
    NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }
  }

  // Compiled once: a split session opens several.
  private static let graphics: (device: MTLDevice, pipeline: MTLRenderPipelineState, nv12Pipeline: MTLRenderPipelineState)? = {
    guard let device = MTLCreateSystemDefaultDevice(),
      let library = try? device.makeLibrary(source: shader, options: nil)
    else { return nil }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    descriptor.vertexFunction = library.makeFunction(name: "videoVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "videoFragment")
    guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
    descriptor.fragmentFunction = library.makeFunction(name: "videoFragmentNV12")
    guard let nv12Pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
    return (device, pipeline, nv12Pipeline)
  }()

  private static let conversionLock = NSLock()
  private static let conversionResources: (queue: MTLCommandQueue, cache: CVMetalTextureCache)? = {
    guard let (device, _, _) = graphics, let queue = device.makeCommandQueue() else { return nil }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
    return (queue, cache)
  }()

  /// Exact float32 BT.709/BT.601 NV12->32BGRA conversion via Metal for
  /// Flutter texture fallback and screenshots (avoids VideoToolbox bias and
  /// CoreImage's BT.709 1.96->2.2 transfer curve shift).
  static func convertNV12ToBGRA(_ image: CVPixelBuffer) -> CVPixelBuffer? {
    let format = CVPixelBufferGetPixelFormatType(image)
    guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      let (_, _, nv12Pipeline) = graphics,
      let (queue, cache) = conversionResources
    else { return nil }
    let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
    let chromaW = CVPixelBufferGetWidthOfPlane(image, 1), chromaH = CVPixelBufferGetHeightOfPlane(image, 1)
    guard width > 0, height > 0, chromaW > 0, chromaH > 0 else { return nil }
    let attrs: [String: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var outBuffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &outBuffer) == kCVReturnSuccess,
      let outBuffer
    else { return nil }
    conversionLock.lock()
    defer {
      CVMetalTextureCacheFlush(cache, 0)
      conversionLock.unlock()
    }
    var yMapped: CVMetalTexture?, uvMapped: CVMetalTexture?, dstMapped: CVMetalTexture?
    guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .r8Unorm, width, height, 0, &yMapped) == kCVReturnSuccess,
      CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .rg8Unorm, chromaW, chromaH, 1, &uvMapped) == kCVReturnSuccess,
      CVMetalTextureCacheCreateTextureFromImage(nil, cache, outBuffer, nil, .bgra8Unorm, width, height, 0, &dstMapped) == kCVReturnSuccess,
      let yMapped, let uvMapped, let dstMapped,
      let yTex = CVMetalTextureGetTexture(yMapped),
      let uvTex = CVMetalTextureGetTexture(uvMapped),
      let dstTex = CVMetalTextureGetTexture(dstMapped),
      let command = queue.makeCommandBuffer()
    else { return nil }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = dstTex
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
    var scale = SIMD2<Float>(repeating: 1)
    var params = yuvParams(for: image, width: width, height: height)
    encoder.setRenderPipelineState(nv12Pipeline)
    encoder.setVertexBytes(&scale, length: MemoryLayout.size(ofValue: scale), index: 0)
    encoder.setFragmentTexture(yTex, index: 0)
    encoder.setFragmentTexture(uvTex, index: 1)
    encoder.setFragmentBytes(&params, length: MemoryLayout.size(ofValue: params), index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    guard command.status == .completed else { return nil }
    return outBuffer
  }

  init?() {
    guard let (device, pipeline, nv12Pipeline) = Self.graphics, let commands = device.makeCommandQueue() else { return nil }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
    self.device = device
    self.commands = commands
    self.pipeline = pipeline
    self.nv12Pipeline = nv12Pipeline
    self.cache = cache
  }

  func configure(_ layer: CAMetalLayer, hdr: Bool) {
    layer.device = device
    layer.pixelFormat = hdr ? .rgba16Float : .bgra8Unorm
    layer.colorspace = CGColorSpace(name: hdr ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)
    layer.wantsExtendedDynamicRangeContent = hdr
    layer.framebufferOnly = !hdr  // Core Image writes HDR
    layer.isOpaque = true
    layer.presentsWithTransaction = false
    layer.maximumDrawableCount = 3
    layer.displaySyncEnabled = true
    layer.allowsNextDrawableTimeout = true
  }

  /// Main thread. A zero size detaches the surface.
  func updateSurface(_ surface: CAMetalLayer, hdr: Bool, size: CGSize) {
    lock.lock()
    defer { lock.unlock() }
    if size == .zero, layer !== surface { return }
    guard layer !== surface || drawableSize != size else { return }
    if layer !== surface { presentation.reset() }
    layer = size == .zero ? nil : surface
    layerHDR = hdr
    switching = false
    drawableSize = size
    redraw = latest != nil
    scheduleLocked()
  }

  fileprivate func updateVisibility(_ visible: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard self.visible != visible else { return }
    self.visible = visible
    if !visible { cadence = MacArrivalCadence() }
    scheduleLocked()
  }

  func draws(in view: NativeVideoSurface) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return layer != nil && layer?.superlayer === view.layer
  }

  /// Main thread: the refreshes to follow.
  func follow(_ display: CGDirectDisplayID) {
    lock.lock()
    let known = display == linkDisplay || stopped
    lock.unlock()
    if known { return }
    var link: CVDisplayLink?
    CVDisplayLinkCreateWithCGDisplay(display, &link)
    guard let link else { return }
    CVDisplayLinkSetOutputHandler(link) { [weak self] link, now, output, _, _ in
      guard let self else { return kCVReturnSuccess }
      let target = Double(output.pointee.hostTime) * Self.secondsPerTick
      let period = CVDisplayLinkGetActualOutputVideoRefreshPeriod(link)
      self.lock.lock()
      self.refresh = (target, period)
      self.lock.unlock()
      return kCVReturnSuccess
    }
    lock.lock()
    let old = self.link
    self.link = link
    linkDisplay = display
    refresh = (0, 0)
    usedTarget = 0
    cadence = MacArrivalCadence()
    lock.unlock()
    if let old { CVDisplayLinkStop(old) }
    CVDisplayLinkStart(link)
  }

  private static let secondsPerTick: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1e9
  }()

  /// When to take the frame for the first refresh that has none yet; nil before
  /// the display link has run. The target is extrapolated from its last tick.
  private func nextTakeLocked() -> Double? {
    guard refresh.period > 0 else { return nil }
    let period = refresh.period, before = Self.lead(period)
    usedTarget = MacPresentationSchedule.target(
      now: CACurrentMediaTime(), announced: refresh.target, period: period, lead: before, used: usedTarget)
    return usedTarget - before
  }

  func enqueue(_ frame: Frame, sizeChanged: Bool) {
    lock.lock()
    guard !stopped else {
      lock.unlock()
      return
    }
    let now = CACurrentMediaTime()
    preceding = nil
    if waiting, let previous = latest {
      let period = refresh.period
      if !Self.arrival60, visible, !sizeChanged, !previous.hdr, !frame.hdr,
         period > 0.015, period < 0.018, now - latestAt < period * 1.4 {
        preceding = (previous, latestAt + period * 1.4)
      }
    }
    latestAt = now
    if Self.sustainedOnly || Self.sparseSyncEnabled {
      if sizeChanged || frame.hdr || !visible { cadence = MacArrivalCadence() }
      if visible && !frame.hdr {
        lastArrival = CACurrentMediaTime()
        cadence.record(lastArrival)
        if Self.sparseSyncEnabled && cadence.sustained && !continuous {
          continuous = true
          DispatchQueue.main.async { [weak self] in self?.checkMotion() }
        }
      }
    }
    if sizeChanged { generation &+= 1 }
    latest = frame
    waiting = true
    scheduleLocked()
    lock.unlock()
  }

  /// Drops the picture; [stop] for good.
  func clear(stop: Bool = false) {
    lock.lock()
    let ended = stop ? link : nil
    if stop {
      stopped = true
      link = nil
    }
    generation &+= 1
    latest = nil
    preceding = nil
    cadence = MacArrivalCadence()
    waiting = false
    redraw = false
    lock.unlock()
    // Stopping waits for a callback in progress, and that one takes the lock.
    if let ended { CVDisplayLinkStop(ended) }
  }

  private func scheduleLocked(after delay: Double = 0) {
    guard !running, !stopped, layer != nil, let latest, waiting || redraw else { return }
    guard latest.hdr == layerHDR else {
      if !switching {
        switching = true
        DispatchQueue.main.async { [weak self] in self?.switchLayer() }
      }
      return
    }
    // strategy: M2
    // strategy: M1
    if delay == 0, takesOnArrival {
      let now = CACurrentMediaTime()
      // strategy: M6
      if let deadline = presentation.busyUntil(now: now, period: refresh.period) {
        // Only arm recovery when a frame is waiting. Normally the presentation
        // callback releases this slot well before the timeout.
        if presentationRetry != deadline {
          presentationRetry = deadline
          worker.asyncAfter(deadline: .now() + (deadline - now)) { [weak self] in
            self?.retryPresentation(deadline)
          }
        }
        return
      }
      presentationRetry = nil
      running = true
      worker.async { [weak self] in self?.render(onArrival: true) }
      return
    }
    presentationRetry = nil
    running = true
    // strategy: M4
    if delay == 0, let take = nextTakeLocked() {
      let target = usedTarget
      let timer = DispatchSource.makeTimerSource(flags: .strict, queue: worker)
      timer.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(take * 1e9)), leeway: .nanoseconds(0))
      timer.setEventHandler { [weak self] in
        timer.cancel()
        self?.render(target: target)
      }
      timer.resume()
    } else if delay > 0 {
      worker.asyncAfter(deadline: .now() + delay) { [weak self] in self?.render() }
    } else {
      worker.async { [weak self] in self?.render() }
    }
  }

  // Called with the renderer lock held. HDR, an occluded window, or a display
  // below ~84 Hz (e.g. 60/75 Hz) stay on the timed path.
  private var takesOnArrival: Bool {
    if Self.arrival60, visible, !layerHDR, refresh.period > 0.015, refresh.period < 0.018 {
      return true
    }
    return MacPresentationSchedule.takesOnArrival(
      enabled: Self.alwaysOnArrival || (Self.sustainedOnly && cadence.sustained),
      visible: visible, hdr: layerHDR, period: refresh.period)
  }

  private func retryPresentation(_ deadline: Double) {
    lock.lock()
    defer { lock.unlock() }
    guard presentationRetry == deadline else { return }
    presentationRetry = nil
    scheduleLocked()
  }

  private func finish(retryAfter delay: Double = 0) {
    lock.lock()
    defer { lock.unlock() }
    running = false
    scheduleLocked(after: delay)
  }

  private func fail(_ frame: Frame) {
    if frame.hdr {
      DispatchQueue.main.async { [weak self] in self?.giveUpHDR() }
      return
    }
    clear(stop: true)
    DispatchQueue.main.async { [weak self] in self?.unavailable?() }
  }

  private func taken(from surface: CAMetalLayer?, epoch: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    guard surface === layer else { return }
    // With arrival scheduling, a late callback must not release a newer presentation.
    presentation.take(epoch: Self.arrivalScheduling ? epoch : presentation.epoch)
    if presentationRetry != nil, presentation.outstanding == 0 { scheduleLocked() }
  }

  // MARK: Main thread

  /// The picture now waiting wants the other kind of layer.
  private func switchLayer() {
    lock.lock()
    let hdr = latest?.hdr
    if hdr == nil || hdr == layerHDR { switching = false }
    lock.unlock()
    guard let hdr, let view else { return }
    if hdr, !checkHDR() {
      lock.lock()
      switching = false
      lock.unlock()
      return
    }
    view.use(hdr: hdr)
  }

  /// False when an HDR picture is on a screen without HDR: the host sends SDR
  /// next, and the last picture stays up until then.
  @discardableResult
  func checkHDR() -> Bool {
    lock.lock()
    let hdr = latest?.hdr == true
    lock.unlock()
    guard hdr, let screen = view?.window?.screen else { return true }
    guard screen.maximumPotentialExtendedDynamicRangeColorComponentValue <= 1 else { return true }
    giveUpHDR()
    return false
  }

  private func giveUpHDR() {
    headroomCheck?.cancel()
    headroomCheck = nil
    lock.lock()
    let had = latest?.hdr == true
    if had {
      latest = nil
      waiting = false
      redraw = false
    }
    lock.unlock()
    if had { hdrUnavailable?() }
  }

  /// The screen raises its headroom only once HDR is on it.
  private func presentedHDR(_ serial: UInt32) {
    lock.lock()
    let hdr = latest?.hdr == true
    lock.unlock()
    guard hdr, let screen = view?.window?.screen else { return }
    presentedHDR = serial
    if screen.maximumExtendedDynamicRangeColorComponentValue > 1 {
      headroomCheck?.cancel()
      headroomCheck = nil
      hdrShown?(serial)
    } else if headroomCheck == nil {
      let check = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.headroomCheck = nil
        guard let screen = self.view?.window?.screen else { return }
        if screen.maximumExtendedDynamicRangeColorComponentValue > 1 {
          self.hdrShown?(self.presentedHDR)
        } else {
          self.giveUpHDR()
        }
      }
      headroomCheck = check
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: check)
    }
  }

  private func render(target: Double? = nil, onArrival: Bool = false) {
    lock.lock()
    if onArrival, !takesOnArrival {
      lock.unlock()
      return finish()
    }
    let surface = layer, period = refresh.period
    let busy = presentation.busyUntil(now: CACurrentMediaTime(), period: period) != nil
    lock.unlock()
    guard let surface, !busy else {
      return finish()
    }
    // May wait while the window is hidden, so never on the UI thread. The frame
    // is picked after the wait, not before it.
    let drawable = surface.nextDrawable()
    guard let drawable else {
      return finish(retryAfter: 0.016)
    }
    lock.lock()
    let current = !stopped && surface === layer
      && drawableSize == CGSize(width: drawable.texture.width, height: drawable.texture.height)
    var frame = current && latest?.hdr == layerHDR ? latest : nil
    let isNew = waiting, frameGeneration = generation
    if frame != nil {
      // strategy: M3
      if let older = preceding, visible, target != nil, CACurrentMediaTime() <= older.expires {
        frame = older.frame
      } else {
        waiting = false
      }
      preceding = nil
      redraw = false
    }
    lock.unlock()
    guard let frame else {
      return finish(retryAfter: current ? 0 : 0.004)
    }

    let image = frame.image
    guard let command = commands.makeCommandBuffer(),
      let held = frame.hdr ? drawHDR(image, to: drawable.texture, command) : drawSDR(image, to: drawable.texture, command)
    else {
      fail(frame)
      return finish()
    }
    let serial = frame.hdrSerial
    lock.lock()
    // A resize can arrive while the old image is being mapped on this worker.
    guard frameGeneration == generation, !stopped, surface === layer,
      drawableSize == CGSize(width: drawable.texture.width, height: drawable.texture.height)
    else {
      lock.unlock()
      return finish()
    }
    let epoch = presentation.epoch
    drawable.addPresentedHandler { [weak self, weak surface] drawable in
      self?.presented.async { [weak self, weak surface] in self?.taken(from: surface, epoch: epoch) }
      if let surface { DispatchQueue.main.async { self?.view?.presented(surface) } }
      if serial != 0 { DispatchQueue.main.async { self?.presentedHDR(serial) } }
    }
    command.addCompletedHandler { [weak self] command in
      withExtendedLifetime((image, held)) {}
      if command.status == .error {
        self?.fail(frame)
      }
    }
    let submittedAt = CACurrentMediaTime()
    presentation.submit(at: submittedAt)
    command.present(drawable)
    command.commit()
    lock.unlock()
    if isNew {
      frame.submitted()
    }
    finish()
  }

  /// What the command reads from; nil on failure.
  private func drawHDR(_ image: CVPixelBuffer, to target: MTLTexture, _ command: MTLCommandBuffer) -> AnyObject? {
    guard let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
      let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    else { return nil }
    let picture = CIImage(cvPixelBuffer: image, options: [.colorSpace: pq]).transformed(
      by: CGAffineTransform(
        scaleX: Double(target.width) / Double(CVPixelBufferGetWidth(image)),
        y: Double(target.height) / Double(CVPixelBufferGetHeight(image))))
    colors.render(picture, to: target, commandBuffer: command, bounds: picture.extent, colorSpace: linear)
    return picture
  }

  private func drawSDR(_ image: CVPixelBuffer, to target: MTLTexture, _ command: MTLCommandBuffer) -> AnyObject? {
    let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
    let format = CVPixelBufferGetPixelFormatType(image)
    if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    {
      let chromaW = CVPixelBufferGetWidthOfPlane(image, 1), chromaH = CVPixelBufferGetHeightOfPlane(image, 1)
      var yMapped: CVMetalTexture?, uvMapped: CVMetalTexture?
      guard chromaW > 0, chromaH > 0,
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .r8Unorm, width, height, 0, &yMapped)
          == kCVReturnSuccess,
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .rg8Unorm, chromaW, chromaH, 1, &uvMapped)
          == kCVReturnSuccess,
        let yMapped, let uvMapped,
        let ySource = CVMetalTextureGetTexture(yMapped),
        let uvSource = CVMetalTextureGetTexture(uvMapped)
      else { return nil }
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = target
      pass.colorAttachments[0].loadAction = .dontCare
      pass.colorAttachments[0].storeAction = .store
      guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
      var scale = Self.pictureScale(width: width, height: height, target: CGSize(width: target.width, height: target.height))
      var params = Self.yuvParams(for: image, width: width, height: height)
      encoder.setRenderPipelineState(nv12Pipeline)
      encoder.setVertexBytes(&scale, length: MemoryLayout.size(ofValue: scale), index: 0)
      encoder.setFragmentTexture(ySource, index: 0)
      encoder.setFragmentTexture(uvSource, index: 1)
      encoder.setFragmentBytes(&params, length: MemoryLayout.size(ofValue: params), index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      encoder.endEncoding()
      return [yMapped, uvMapped] as NSArray
    }
    var mapped: CVMetalTexture?
    guard format == kCVPixelFormatType_32BGRA,
      CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, .bgra8Unorm, width, height, 0, &mapped)
        == kCVReturnSuccess,
      let mapped, let source = CVMetalTextureGetTexture(mapped)
    else { return nil }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
    // Dart owns the aspect-fit rect. Fit again inside the drawable while a
    // changed source resolution and Flutter's next layout are in flight.
    var scale = Self.pictureScale(width: width, height: height, target: CGSize(width: target.width, height: target.height))
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBytes(&scale, length: MemoryLayout.size(ofValue: scale), index: 0)
    encoder.setFragmentTexture(source, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    return mapped
  }

  static func pictureScale(width: Int, height: Int, target: CGSize) -> SIMD2<Float> {
    // NativeVideoSurface rounds the short edge to the nearest pixel. Fill it
    // at that size; reserve the second aspect fit for a real resolution change.
    let sourceAspect = CGFloat(width) / CGFloat(height)
    let difference = target.width - target.height * sourceAspect
    if abs(difference) <= max(1, sourceAspect) * 0.5 { return SIMD2(repeating: 1) }
    let aspect = Float(sourceAspect * target.height / target.width)
    return SIMD2(min(1, aspect), min(1, 1 / aspect))
  }
}

/// The view Flutter places under its own overlays, or a split window's. The
/// newest one of a video shows it.
final class NativeVideoSurface: NSView {
  private var drawable = CAMetalLayer()
  private var hdr = false
  private var previous: CAMetalLayer?  // under [drawable] until that has a picture
  private weak var video: RemoteNativeVideo?
  private weak var before: NativeVideoSurface?
  private var drawableUpdatePending = false

  init(video: RemoteNativeVideo?) {
    self.video = video
    super.init(frame: .zero)
    wantsLayer = true
    // The drawable may extend slightly past the fractional AppKit bounds.
    // Clipping it there would leave a fractional edge after pixel alignment.
    layer?.addSublayer(drawable)
    video?.configure(drawable, hdr: hdr)
    before = video?.view
    video?.view = self
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    if Thread.isMainThread {
      resign()
    } else if let video {
      video.updateSurface(drawable, hdr: hdr, size: .zero)
    }
  }

  /// The view that showed the picture before has it again.
  func resign() {
    guard let video, video.view === self else { return }
    video.updateSurface(drawable, hdr: hdr, size: .zero)
    if RemoteNativeVideo.arrivalScheduling { video.updateVisibility(false) }
    video.view = before
    before?.updateDrawable()
  }

  required init?(coder: NSCoder) { nil }

  /// Changing a layer's format would recolour the picture it shows. A new layer
  /// is clear until its first picture, so the old one shows until then.
  func use(hdr: Bool) {
    guard hdr != self.hdr else { return }
    self.hdr = hdr
    previous?.removeFromSuperlayer()
    previous = drawable
    drawable = CAMetalLayer()
    video?.configure(drawable, hdr: hdr)
    drawable.isOpaque = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.addSublayer(drawable)
    CATransaction.commit()
    updateDrawable()
  }

  func presented(_ surface: CAMetalLayer) {
    guard let previous, surface === drawable else { return }
    self.previous = nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    drawable.isOpaque = true
    previous.removeFromSuperlayer()
    CATransaction.commit()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); updateDrawable() }
  override func layout() { super.layout(); updateDrawable() }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let notifications = NotificationCenter.default
    notifications.removeObserver(self)
    if window == nil, before != nil {
      resign()
      return
    }
    if let window {
      notifications.addObserver(
        self, selector: #selector(updateDrawable), name: NSWindow.didChangeScreenNotification, object: window)
      notifications.addObserver(
        self, selector: #selector(updateDrawable), name: NSApplication.didChangeScreenParametersNotification,
        object: nil)
      if RemoteNativeVideo.arrivalScheduling {
        notifications.addObserver(self, selector: #selector(updatePresentationVisibility),
                                  name: NSWindow.didChangeOcclusionStateNotification, object: window)
      }
      var ancestor: NSView? = self
      while let view = ancestor {
        notifications.addObserver(self, selector: #selector(scheduleDrawableUpdate),
                                  name: NSView.frameDidChangeNotification, object: view)
        ancestor = view.superview
      }
    }
    updateDrawable()
  }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateDrawable() }
  override func viewDidHide() { super.viewDidHide(); updatePresentationVisibility() }
  override func viewDidUnhide() { super.viewDidUnhide(); updatePresentationVisibility() }

  @objc fileprivate func updatePresentationVisibility() {
    guard RemoteNativeVideo.arrivalScheduling, let video, video.view === self else { return }
    let visible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
    if RemoteNativeVideo.sparseSyncEnabled {
      let display = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
      let hz = display.flatMap { CGDisplayCopyDisplayMode($0)?.refreshRate } ?? 0
      let sync = !visible || hdr || hz < 84 || (RemoteNativeVideo.sparseSyncEnabled && video.syncingMotion)
      // strategy: M5
      if drawable.displaySyncEnabled != sync {
        drawable.displaySyncEnabled = sync
      }
    }
    video.updateVisibility(visible)
  }

  @objc private func scheduleDrawableUpdate() {
    guard !drawableUpdatePending else { return }
    drawableUpdatePending = true
    // Flutter can finish applying its layer transform after the frame notification.
    DispatchQueue.main.async { [weak self] in
      self?.drawableUpdatePending = false
      self?.updateDrawable()
    }
  }

  @objc private func updateDrawable() {
    guard video?.view === self else { return }
    updatePresentationVisibility()
    guard let window, bounds.width > 0, bounds.height > 0 else {
      video?.updateSurface(drawable, hdr: hdr, size: .zero)
      return
    }
    if let display = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
      video?.follow(display)
    }
    let pixels: CGRect
    let frame: CGRect
    if let container = layer, let content = window.contentView, let root = content.layer {
      // Use the composited location, including Flutter's platform-view mutator.
      pixels = VideoPixelAlignment.rect(content.convertToBacking(container.convert(bounds, to: root)))
      frame = container.convert(content.convertFromBacking(pixels), from: root)
    } else {
      pixels = VideoPixelAlignment.rect(window.convertToBacking(convert(bounds, to: nil)))
      frame = convert(window.convertFromBacking(pixels), from: nil)
    }
    guard !pixels.isEmpty else {
      video?.updateSurface(drawable, hdr: hdr, size: .zero)
      return
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    drawable.frame = frame
    previous?.frame = frame
    drawable.contentsScale = window.backingScaleFactor
    drawable.drawableSize = pixels.size
    CATransaction.commit()
    video?.updateSurface(drawable, hdr: hdr, size: pixels.size)
    video?.checkHDR()
  }
}
