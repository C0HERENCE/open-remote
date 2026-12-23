// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation
import VideoToolbox

/// Runs on the serial SDR video reader. A render gap alone can also be an
/// idle desktop, so require a continuing stream of access units.
struct DecoderStallRecovery {
  enum Reason: String {
    case decodeErrors = "consecutive-errors"
    case noImage = "no-image"
  }

  private var lastAU: UInt64?
  private var lastPublication: Int?
  private var stalledSince: UInt64 = 0
  private var lastRequest: UInt64?
  private var consecutiveErrors = 0

  mutating func observe(at now: UInt64, publication: Int, failed: Bool?) -> Reason? {
    // strategy: D2
    defer {
      lastAU = now
      lastPublication = publication
    }
    if let failed {
      consecutiveErrors = failed ? min(consecutiveErrors + 1, 3) : 0
    }
    if lastAU.map({ now - $0 > 100_000_000 }) ?? true || publication != lastPublication {
      stalledSince = now
    }
    let reason: Reason
    if consecutiveErrors >= 3 {
      reason = .decodeErrors
    } else if now - stalledSince >= 500_000_000 {
      reason = .noImage
    } else {
      return nil
    }
    if let lastRequest, now - lastRequest < 1_000_000_000 { return nil }
    lastRequest = now
    consecutiveErrors = 0
    return reason
  }

  mutating func interrupt() {
    lastAU = nil
    consecutiveErrors = 0
  }
}

/// Remember the latest VT result for logging and consume at most one error per
/// AU. VT invokes the output callback before a synchronous submit returns.
final class DecoderStallDiagnostics {
  private let lock = NSLock()
  private var submit: (OSStatus, UInt32)?
  private var output: (OSStatus, UInt32, Bool)?
  private var failed: Bool?

  func submitted(_ status: OSStatus, flags: VTDecodeInfoFlags) {
    lock.lock()
    submit = (status, flags.rawValue)
    if failed == nil { output = nil }
    failed = failed == true || status != noErr
    lock.unlock()
  }

  func completed(_ status: OSStatus, flags: VTDecodeInfoFlags, hasImage: Bool) {
    lock.lock()
    output = (status, flags.rawValue, hasImage)
    failed = status != noErr
    lock.unlock()
  }

  func takeFailure() -> Bool? {
    lock.lock()
    defer { lock.unlock() }
    let result = failed
    failed = nil
    return result
  }

  func snapshot() -> String {
    lock.lock()
    defer { lock.unlock() }
    let submitted = submit.map { "\($0.0) flags=\($0.1)" } ?? "none"
    let completed = output.map { "\($0.0) flags=\($0.1) image=\($0.2)" } ?? "none"
    return "submit=\(submitted) output=\(completed)"
  }
}
