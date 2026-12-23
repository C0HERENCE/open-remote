// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import Darwin
import Foundation
import Network

struct AWDLSessionPolicy {
  enum Activity { case idle, active, grace }
  static let grace: TimeInterval = 20
  private(set) var sessions = Set<UUID>()
  private(set) var releaseAt: TimeInterval?

  mutating func start(_ id: UUID) {
    sessions.insert(id)
    releaseAt = nil
  }

  mutating func end(_ id: UUID, now: TimeInterval) {
    if sessions.remove(id) != nil && sessions.isEmpty { releaseAt = now + Self.grace }
  }

  func activity(at now: TimeInterval) -> Activity {
    if !sessions.isEmpty { return .active }
    if let releaseAt, now < releaseAt { return .grace }
    return .idle
  }
}

/// One lease per GUI process. Each connected host/viewer contributes a session
/// across Flutter engines. Closing the process also closes the Unix socket.
final class MacAWDL {
  static let shared = MacAWDL()
  static let preference = "openremote.mac.pauseAWDL"
  private static let explainedKey = "openremote.mac.pauseAWDLExplained"

  private let defaults: UserDefaults
  private let work = DispatchQueue(label: "org.openremote.app.awdl", qos: .utility)
  private var policy = AWDLSessionPolicy()
  private var sessions: [UUID: (Bool) -> Void] = [:]
  private var risk = false
  private var timer: Timer?
  private var leaseUpdate: DispatchWorkItem?
  private var network: AWDLNetwork?
  private var stopped = false
  private var adminBusy = false

  // Owned by the serial work queue.
  private var lease: AWDLHelper.Lease?
  private var retryAt: TimeInterval = 0

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }
  var enabled: Bool {
    return defaults.object(forKey: Self.preference) == nil || defaults.bool(forKey: Self.preference)
  }
  var explained: Bool { defaults.bool(forKey: Self.explainedKey) }

  private func setEnabled(_ enabled: Bool) {
    defaults.set(enabled, forKey: Self.preference)
    if enabled { defaults.set(true, forKey: Self.explainedKey) }
  }

  // Session and settings entry points run on the main thread.
  func start(_ id: UUID, riskChanged: @escaping (Bool) -> Void) {
    guard !stopped, sessions[id] == nil else { return }
    sessions[id] = riskChanged
    policy.start(id)
    if network == nil { network = AWDLNetwork { [weak self] in self?.refresh() } }
    if risk { riskChanged(true) }
    refresh()
  }

  func end(_ id: UUID) {
    guard sessions.removeValue(forKey: id) != nil else { return }
    policy.end(id, now: ProcessInfo.processInfo.systemUptime)
    refresh()
  }

  func stop() {
    stopped = true
    sessions.removeAll()
    refresh()
  }

  func configure(enabled desired: Bool, removing: Bool, prompt: String,
    done: @escaping (Result<Void, Error>) -> Void) {
    guard !stopped, !adminBusy else { return done(.failure(AWDLHelper.Failure.unavailable)) }
    if !removing && (!desired || AWDLHelper.installation == .ready) {
      setEnabled(desired)
      refresh()
      return done(.success(()))
    }
    adminBusy = true
    refresh()
    DispatchQueue.global(qos: .userInitiated).async {
      let operation = Result {
        if removing { return try AWDLHelper.uninstall(prompt: prompt) }
        return try AWDLHelper.install(prompt: prompt)
      }
      DispatchQueue.main.async {
        self.adminBusy = false
        switch operation {
        case .success(let authorized):
          if authorized { self.setEnabled(desired) }
          done(.success(()))
        case .failure(let error):
          done(.failure(error))
        }
        self.refresh()
      }
    }
  }

  private func refresh() {
    timer?.invalidate()
    timer = nil
    let now = ProcessInfo.processInfo.systemUptime
    let activity = stopped ? .idle : policy.activity(at: now)
    let wifi = activity != .idle && network?.wifiInUse == true
    let enabledAndReady = wifi && enabled && AWDLHelper.socketAvailable
    let wanted = enabledAndReady && !adminBusy && !AWDLNetwork.hasProtectedDisplay()
    leaseUpdate?.cancel()
    let update = DispatchWorkItem { [weak self] in
      self?.updateLease(wanted: wanted, canAcquire: activity == .active)
    }
    leaseUpdate = update
    work.async(execute: update)

    let nextRisk = activity == .active && wifi && !enabledAndReady && AWDLNetwork.awdlIsUp
    if nextRisk != risk {
      risk = nextRisk
      for notify in Array(sessions.values) { notify(risk) }
    }
    if activity == .idle {
      network = nil
    } else {
      let delay = activity == .grace ? min(3, (policy.releaseAt ?? now) - now) : 3
      let next = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.refresh() }
      RunLoop.main.add(next, forMode: .common)
      timer = next
    }
  }

  private func updateLease(wanted: Bool, canAcquire: Bool) {
    // strategy: S4
    guard wanted else {
      lease = nil
      retryAt = 0
      return
    }
    if lease?.alive == true { return }
    lease = nil
    let now = ProcessInfo.processInfo.systemUptime
    guard canAcquire, now >= retryAt else { return }
    do {
      lease = try AWDLHelper.Lease()
      retryAt = 0
    } catch {
      retryAt = now + 15
      NSLog("AWDL helper could not hold the interface: %@", String(describing: error))
    }
  }
}

private final class AWDLNetwork {
  private let defaultRoute = NWPathMonitor()
  private let wiredRoute = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
  private var displayObserver: NSObjectProtocol?
  private var hasDefaultWiFi = false
  private var hasWiredRoute: Bool?
  var wifiInUse: Bool { hasDefaultWiFi && hasWiredRoute == false }

  init(changed: @escaping () -> Void) {
    defaultRoute.pathUpdateHandler = { [weak self] path in
      self?.hasDefaultWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
      changed()
    }
    wiredRoute.pathUpdateHandler = { [weak self] path in
      self?.hasWiredRoute = path.status == .satisfied
      changed()
    }
    displayObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { _ in changed() }
    defaultRoute.start(queue: .main)
    wiredRoute.start(queue: .main)
  }

  deinit {
    if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
    defaultRoute.cancel()
    wiredRoute.cancel()
  }

  static var awdlIsUp: Bool {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let list else { return false }
    defer { freeifaddrs(list) }
    return sequence(first: list, next: { $0.pointee.ifa_next }).contains {
      String(cString: $0.pointee.ifa_name) == "awdl0" && ($0.pointee.ifa_flags & UInt32(IFF_UP)) != 0
    }
  }

  // CoreGraphics' online list includes mirrored displays. CoreDisplay supplies
  // the AirPlay and virtual flags (there is no public Sidecar display flag).
  // A display without either flag is an ordinary monitor. OpenRemote's own
  // CGVirtualDisplay has a dedicated vendor/product pair.
  private typealias DisplayInfo = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
  private static let displayInfo: DisplayInfo? = {
    guard let library = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
      let symbol = dlsym(library, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
    return unsafeBitCast(symbol, to: DisplayInfo.self)
  }()

  static func hasProtectedDisplay() -> Bool {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return true }
    if count == 0 { return false }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return true }
    return displays.prefix(Int(count)).contains { display in
      let identity = (CGDisplayVendorNumber(display), CGDisplayModelNumber(display))
      if CGDisplayIsBuiltin(display) != 0 || identity == (0x4F52, 0x5644) ||
        identity == (0x756e6b6e, 0x76697274) { return false }
      guard let info = displayInfo?(display)?.takeRetainedValue() as NSDictionary? else { return true }
      return info["kCGDisplayIsAirPlay"] as? Bool == true || info["kCGDisplayIsVirtualDevice"] as? Bool == true
    }
  }
}
