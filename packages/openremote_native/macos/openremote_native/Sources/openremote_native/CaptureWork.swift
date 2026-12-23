// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation

/// Commands that share the serial queue ScreenCaptureKit delivers pictures on.
///
/// When encoding is slower than the capture rate, that queue never empties and
/// work queued with a plain `async` may not run until the picture stops moving:
/// keyframe requests then go unanswered and one lost packet freezes the viewer.
/// The picture callback calls `run` first, so a command waits for one frame at
/// most; the queued block covers a still screen.
final class CaptureWork {
  let queue: DispatchQueue
  private let lock = NSLock()
  private var items: [() -> Void] = []

  init(_ queue: DispatchQueue) { self.queue = queue }

  func async(_ work: @escaping () -> Void) {
    // strategy: H5
    lock.lock()
    items.append(work)
    lock.unlock()
    queue.async { self.run() }
  }

  /// On the queue only. Runs waiting commands in order.
  func run() {
    while true {
      lock.lock()
      let next = items.isEmpty ? nil : items.removeFirst()
      lock.unlock()
      guard let next else { return }
      next()
    }
  }
}
