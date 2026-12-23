// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Video codecs both ends may negotiate (hostio.CompatibleVideoCodecs), best first.
enum RemoteCodecs {
  static let canEncodeHEVC = canEncode(kCMVideoCodecType_HEVC)
  static let canEncodeH264 = canEncode(kCMVideoCodecType_H264)
  static let canEncodeHDR: Bool = {
    #if arch(arm64)
    if #available(macOS 15, *) {
      return (try? VideoEncoder(codec: "h265-hdr", width: 640, height: 480, fps: 30,
                               bitrate: 2_000_000, output: { _ in true })) != nil
    }
    #endif
    return false
  }()

  /// Probe each hardware encoder once with a small session.
  private static func canEncode(_ codec: CMVideoCodecType) -> Bool {
    let specification =
      [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: nil, width: 640, height: 480, codecType: codec, encoderSpecification: specification,
      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
      compressionSessionOut: &session)
    if let session { VTCompressionSessionInvalidate(session) }
    return status == noErr && session != nil
  }
  static var canDecodeHEVC: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

  static func argument(hevc: Bool) -> String {
    hevc ? "h265,h264" : "h264"
  }
}

/// Low-latency H.264 / H.265 with explicit refresh on startup and recovery.
final class VideoEncoder {
  // Limit bursts to 125% of the average over 100 ms. VideoToolbox
  // accepts bytes and seconds. Some encoder profiles reject this option.
  private static func limitBurst(_ session: VTCompressionSession, bitrate: Int) {
    let bytes = max(1, bitrate / 64)
    let limit: [NSNumber] = [NSNumber(value: bytes), NSNumber(value: 0.1)]
    // strategy: H7
    let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                      value: limit as CFArray)
    if status != noErr {
      RemoteTrace.shared.add("encode-limit-rejected", 1)
    }
  }

  private var session: VTCompressionSession?
  private let output: (Data) -> Bool
  private let lock = NSLock()
  private var needsKeyframe = true
  private var awaitingSync = true
  private var nextPTS: Int64 = 0
  private var fps: Int32
  private let width: Int
  private let height: Int
  private var currentBitrate: Int
  // Encode time (submit to output) since the last takeEncodeStats, ms.
  private var encodeTotal = 0.0
  private var encodeCount = 0
  private var encodeDrops = 0
  /// For the viewer's stats, e.g. "H.264 High · VideoToolbox".
  let name: String

  let hevc: Bool

  /// [codec] is the exact profile negotiated for the session.
  init(codec: String, width: Int, height: Int, fps: Int, bitrate: Int, requireHardware: Bool = false, output: @escaping (Data) -> Bool) throws {
    self.output = output
    self.fps = Int32(fps)
    self.width = width
    self.height = height
    self.currentBitrate = bitrate
    let hdr = codec == "h265-hdr"
    hevc = codec == "h265" || hdr
    // Normal rate control reduces frame drops at high resolutions.
    let normalAt4K60 = codec == "h265" && width == 3840 && height == 2160 && fps == 60
    let highRateUHD = hevc && width * height >= 3840 * 2160 && fps >= 120
    var attempts: [(lowLatency: Bool, profile: CFString, label: String)] =
      hdr
      ? [(false, kVTProfileLevel_HEVC_Main10_AutoLevel, "H.265 Main 10 · VideoToolbox (GPU)")]
      : hevc
      ? [
        (true, kVTProfileLevel_HEVC_Main_AutoLevel, "H.265 Main · VideoToolbox LL"),
        (false, kVTProfileLevel_HEVC_Main_AutoLevel, "H.265 Main · VideoToolbox"),
      ]
      : [
        (true, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel, "H.264 High · VideoToolbox LL"),
        (false, kVTProfileLevel_H264_High_AutoLevel, "H.264 High · VideoToolbox"),
        (false, kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel, "H.264 · VideoToolbox"),
      ]
    if normalAt4K60 || (highRateUHD && !hdr) { attempts.reverse() }
    var lastStatus: OSStatus = -1
    for attempt in attempts {
      guard let made = Self.makeSession(
        codec: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
        width: width, height: height, fps: fps, bitrate: bitrate, lowLatency: attempt.lowLatency,
        profile: attempt.profile, hdr: hdr, requireHardware: requireHardware || hdr || highRateUHD,
        status: &lastStatus)
      else { continue }
      session = made
      name = attempt.label + (requireHardware ? " (GPU)" : "")
      return
    }
    throw RemoteMediaError.encoder(lastStatus)
  }

  private static func makeSession(
    codec: CMVideoCodecType, width: Int, height: Int, fps: Int, bitrate: Int, lowLatency: Bool, profile: CFString,
    hdr: Bool, requireHardware: Bool, status failure: inout OSStatus
  ) -> VTCompressionSession? {
    var specification: [String: Any] = [
      kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
    ]
    if requireHardware { specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] = true }
    // strategy: H6
    if lowLatency {
      guard #available(macOS 11.3, *) else { return nil }
      specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String] = true
    }
    var encoder: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
      encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &encoder)
    guard status == noErr, let encoder else {
      failure = status
      return nil
    }
    var properties: [String: Any] =
      [
        kVTCompressionPropertyKey_RealTime as String: true as CFBoolean,
        kVTCompressionPropertyKey_AllowFrameReordering as String: false as CFBoolean,
        kVTCompressionPropertyKey_ProfileLevel as String: profile,
        kVTCompressionPropertyKey_ExpectedFrameRate as String: NSNumber(value: fps),
        kVTCompressionPropertyKey_MaxKeyFrameInterval as String: NSNumber(value: 0),
        kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration as String: NSNumber(value: 0),
        kVTCompressionPropertyKey_AverageBitRate as String: NSNumber(value: bitrate),
      ]
    if hdr {
      properties[kVTCompressionPropertyKey_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
      properties[kVTCompressionPropertyKey_TransferFunction as String] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
      properties[kVTCompressionPropertyKey_YCbCrMatrix as String] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
    }
    var result = VTSessionSetProperties(encoder, propertyDictionary: properties as CFDictionary)
    if result == noErr, codec == kCMVideoCodecType_H264, profile != kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel {
      // CABAC: ~10% fewer bits than Baseline's CAVLC. Optional.
      VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
    }
    if result == noErr {
      limitBurst(encoder, bitrate: bitrate)
      result = VTCompressionSessionPrepareToEncodeFrames(encoder)
    }
    if result == noErr, requireHardware {
      var hardware: Unmanaged<CFBoolean>?
      result = VTSessionCopyProperty(encoder, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                     allocator: nil, valueOut: &hardware)
      if result == noErr, !(hardware.map { CFBooleanGetValue($0.takeRetainedValue()) } ?? false) {
        result = kVTCouldNotCreateInstanceErr
      }
    }
    guard result == noErr else {
      VTCompressionSessionInvalidate(encoder)
      failure = result
      return nil
    }
    return encoder
  }

  func encode(_ pixel: CVPixelBuffer, source: SourceFrameStamp? = nil) {
    guard let session else { return }
    lock.lock()
    let force = needsKeyframe
    needsKeyframe = false
    let awaitingInitialSync = awaitingSync
    lock.unlock()
    let options = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
    let retryForcedFrame = force && awaitingInitialSync
    // Keep the timeline monotonic when a live update changes frame duration.
    let duration = CMTime(value: 1, timescale: fps)
    let timestamp = CMTime(value: nextPTS, timescale: 1_000_000_000)
    nextPTS += CMTimeConvertScale(duration, timescale: timestamp.timescale, method: .roundHalfAwayFromZero).value
    let submitted = mach_absolute_time()
    var infoFlags: VTEncodeInfoFlags = []
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: pixel, presentationTimeStamp: timestamp, duration: duration,
      frameProperties: options, infoFlagsOut: &infoFlags
    ) { [weak self] status, flags, sample in
      guard let self else { return }
      let took = RemoteTrace.since(machTime: submitted)
      RemoteTrace.shared.add("encode", took)
      self.lock.lock()
      self.encodeTotal += took
      self.encodeCount += 1
      if status == noErr && sample == nil && flags.contains(.frameDropped) { self.encodeDrops += 1 }
      self.lock.unlock()
      if status == noErr, let sample {
        self.deliver(sample, source: source, forced: force, retryForcedFrame: retryForcedFrame)
      } else if status == noErr && flags.contains(.frameDropped) {
        // Later frames do not refer to a rate-control drop. Retry if the
        // dropped frame was itself a requested refresh.
        RemoteTrace.shared.add("encode-drop", 1)
        if force { self.requestKeyframe() }
      } else {
        self.requestKeyframe()
      }
    }
    if status != noErr || (force && infoFlags.contains(.frameDropped)) { requestKeyframe() }
  }

  /// Called on the submission queue. Success leaves the reference chain intact.
  func setExpectedFrameRate(_ fps: Int) -> Bool {
    guard let session else { return false }
    if Int32(fps) == self.fps { return true }
    let key = kVTCompressionPropertyKey_ExpectedFrameRate
    var configured: Unmanaged<CFNumber>?
    guard VTSessionSetProperty(session, key: key, value: NSNumber(value: fps)) == noErr,
          VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &configured) == noErr,
          let configured, (configured.takeRetainedValue() as NSNumber).intValue == fps
    else {
      VTSessionSetProperty(session, key: key, value: NSNumber(value: self.fps))
      return false
    }
    self.fps = Int32(fps)
    return true
  }

  @discardableResult func setBitrate(_ bitrate: Int) -> Bool {
    guard let session else { return false }
    let key = kVTCompressionPropertyKey_AverageBitRate
    let ok = VTSessionSetProperty(session, key: key, value: NSNumber(value: bitrate)) == noErr
    if ok {
      Self.limitBurst(session, bitrate: bitrate)
      lock.lock()
      currentBitrate = bitrate
      lock.unlock()
    }
    return ok
  }

  func requestKeyframe() {
    lock.lock()
    needsKeyframe = true
    lock.unlock()
  }

  /// Mean encode time since the last call (nil: nothing encoded).
  func takeEncodeStats() -> (average: Double, count: Int, dropped: Int)? {
    lock.lock()
    defer { lock.unlock() }
    guard encodeCount > 0 else { return nil }
    let average = encodeTotal / Double(encodeCount)
    encodeTotal = 0
    let result = (average, encodeCount, encodeDrops)
    encodeCount = 0
    encodeDrops = 0
    return result
  }

  func drain() {
    if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
  }

  private func deliver(
    _ sample: CMSampleBuffer, source: SourceFrameStamp?, forced: Bool, retryForcedFrame: Bool
  ) {
    lock.lock()
    defer { lock.unlock() }
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
    let sync = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
    if retryForcedFrame && !sync { needsKeyframe = true }
    if awaitingSync && !sync { return }
    guard let data = Self.annexB(sample, hevc: hevc, includeParameterSets: sync) else {
      awaitingSync = true
      needsKeyframe = true
      return
    }
    let rawSize = data.count
    guard output(FrameLatencyAnchor.marker(data, hevc: hevc, source: source)) else {
      awaitingSync = true
      needsKeyframe = true
      return
    }
    awaitingSync = false
    if sync { RemoteTrace.shared.add(forced ? "vt-forced-sync-bytes" : "vt-unforced-sync-bytes", Double(rawSize)) }
  }

  /// VideoToolbox gives length-prefixed NAL units; the helper takes Annex B.
  /// For H.265 the parameter sets are VPS, SPS and PPS; the VPS is how the
  /// helper and the viewer tell an H.265 keyframe (hostio.IsHEVC).
  private static func annexB(_ sample: CMSampleBuffer, hevc: Bool, includeParameterSets: Bool) -> Data? {
    guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else {
      return nil
    }
    let parameterSet = { (index: Int, pointer: UnsafeMutablePointer<UnsafePointer<UInt8>?>?, size: UnsafeMutablePointer<Int>?, count: UnsafeMutablePointer<Int>?, header: UnsafeMutablePointer<Int32>?) -> OSStatus in
      hevc
        ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
          format, parameterSetIndex: index, parameterSetPointerOut: pointer, parameterSetSizeOut: size,
          parameterSetCountOut: count, nalUnitHeaderLengthOut: header)
        : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          format, parameterSetIndex: index, parameterSetPointerOut: pointer, parameterSetSizeOut: size,
          parameterSetCountOut: count, nalUnitHeaderLengthOut: header)
    }
    var count = 0
    var headerLength: Int32 = 0
    guard parameterSet(0, nil, nil, &count, &headerLength) == noErr, [1, 2, 4].contains(headerLength) else { return nil }
    let startCode: [UInt8] = [0, 0, 0, 1]
    var result = Data()
    if includeParameterSets {
      for index in 0..<count {
        var pointer: UnsafePointer<UInt8>?
        var bytes = 0
        if parameterSet(index, &pointer, &bytes, nil, nil) == noErr, let pointer {
          result.append(contentsOf: startCode)
          result.append(pointer, count: bytes)
        }
      }
    }
    let length = CMBlockBufferGetDataLength(block)
    guard length > 0 && length < 4_000_000 else { return nil }
    return try? block.withContiguousStorage { units -> Data? in
      result.reserveCapacity(result.count + length)
      let header = Int(headerLength)
      var offset = 0
      while offset + header <= length {
        let size = units[offset..<offset + header].reduce(0) { ($0 << 8) | Int($1) }
        offset += header
        guard size > 0, size <= length - offset else { return nil }
        result.append(contentsOf: startCode)
        result.append(contentsOf: units[offset..<offset + size])
        offset += size
      }
      return offset == length && !result.isEmpty ? result : nil
    }
  }

  deinit { if let session { VTCompressionSessionInvalidate(session) } }
}
