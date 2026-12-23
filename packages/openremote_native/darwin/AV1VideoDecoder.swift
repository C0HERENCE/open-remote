// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Media frames use a fixed format prefix from Go followed by a temporal
/// unit of low-overhead AV1 OBUs. A sequence header restarts the decoder.
final class AV1VideoDecoder {
  private var decoder: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var configuration = Data()
  var preferNativeNV12 = false
  private let onImage: (CVPixelBuffer) -> Void

  init(onImage: @escaping (CVPixelBuffer) -> Void) { self.onImage = onImage }

  static var supported: Bool {
    if #available(macOS 14.0, iOS 17.0, *) { return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) }
    return false
  }

  var ready: Bool { decoder != nil }

  func decode(_ frame: Data, onDecoded: (() -> Void)? = nil) {
    guard frame.count > 8, frame[frame.startIndex + 4] == 0x81 else { return }
    let sizeBytes = frame.prefix(4)
    let width = sizeBytes.prefix(2).reduce(0) { $0 * 256 + Int($1) }
    let height = sizeBytes.suffix(2).reduce(0) { $0 * 256 + Int($1) }
    guard (1...8192).contains(width), (1...8192).contains(height) else { return }
    let body = frame.dropFirst(8)
    if let sequence = Self.sequenceHeader(body) {
      var updated = Data(frame.dropFirst(4).prefix(4))
      updated.append(sequence)
      if updated != configuration || decoder == nil {
        reset()
        configure(width: width, height: height, config: updated)
      }
    }
    guard let decoder, let format else { return }
    var block: CMBlockBuffer?
    let count = body.count
    guard CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count, blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil, offsetToData: 0, dataLength: count,
      flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return }
    let stored = body.withUnsafeBytes { bytes in
      CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
    }
    guard stored == noErr else { return }
    var sample: CMSampleBuffer?
    var dataSize = count
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                   decodeTimeStamp: .invalid)
    guard CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
      sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &dataSize,
      sampleBufferOut: &sample) == noErr, let sample else { return }
    let onImage = self.onImage
    let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
      result, _, image, _, _ in
      if result == noErr, let image { onDecoded?(); onImage(image) }
    }
    if status != noErr { reset() }
  }

  private func configure(width: Int, height: Int, config: Data) {
    guard #available(macOS 14.0, iOS 17.0, *) else { return }
    let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: ["av1C": config]]
    var description: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreate(
      allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_AV1, width: Int32(width), height: Int32(height),
      extensions: extensions as CFDictionary, formatDescriptionOut: &description) == noErr,
      let description else { return }
    #if os(macOS)
    let acceleration: CFDictionary? =
      [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true] as CFDictionary
    #else
    let acceleration: CFDictionary? = nil
    #endif
    let attributes: [String: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
      kCVPixelBufferPixelFormatTypeKey as String: preferNativeNV12
        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var session: VTDecompressionSession?
    guard VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: acceleration,
      imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session) == noErr,
      let session else { return }
    VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    decoder = session
    format = description
    configuration = config
  }

  static func sequenceHeader(_ data: Data) -> Data? {
    let base = data.startIndex
    return data.withUnsafeBytes { raw -> Data? in
      let bytes = raw.bindMemory(to: UInt8.self)
      var offset = 0
      while offset < bytes.count {
        let start = offset
        let header = bytes[offset]
        guard header & 0x83 == 2 else { return nil }
        offset += header & 4 != 0 ? 2 : 1
        var length = 0
        var sizeRead = false
        for shift in stride(from: 0, to: 28, by: 7) {
          guard offset < bytes.count else { return nil }
          let byte = bytes[offset]
          offset += 1
          length |= Int(byte & 0x7f) << shift
          if byte & 0x80 == 0 {
            sizeRead = true
            break
          }
        }
        guard sizeRead, offset <= bytes.count, length <= bytes.count - offset else { return nil }
        offset += length
        if (header >> 3) & 15 == 1 { return data[(base + start)..<(base + offset)] }
      }
      return nil
    }
  }

  private func reset() {
    if let decoder { VTDecompressionSessionInvalidate(decoder) }
    decoder = nil
    format = nil
  }

  deinit { reset() }
}
