// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import Foundation
import ObjectiveC

/// A virtual screen for a Mac with no display (a headless Mac mini, the
/// monitor unplugged): without one there is nothing to capture. Uses the
/// system's private CGVirtualDisplay classes (macOS 11+; what DeskPad and
/// BetterDisplay use); the display exists while this process holds it.
///
/// Main thread.
final class VirtualDisplay {
  static let shared = VirtualDisplay()

  static let capacity = 4
  static let scales = [100, 125, 150, 175, 200]
  static let maximumDimension = 16384

  // Modes to offer WindowServer. Only modes it enumerates for the created
  // display are advertised. A custom request can supply a different tuple.
  private static let candidateSizes = [
    (7680, 4320), (6016, 3384), (5120, 2880), (4096, 2160), (3840, 2160),
    (3440, 1440), (2560, 1600), (2560, 1440), (1920, 1200), (1920, 1080),
    (1600, 900), (1536, 864), (1440, 900), (1280, 800), (1280, 720),
  ]
  // Refresh rates advertised to viewers for managed virtual displays. Each
  // CGVirtualDisplay is registered with only its active refresh rate so
  // WindowServer's compositor VSync clock matches the active mode (mixing
  // 240/180/144 Hz into a 60 Hz virtual display drops 60 Hz capture to ~46 fps);
  // Raising the compositor ceiling requires a new display. A temporary
  // downshift on an existing headless slot can keep its original identity.
  private static let candidateRates = [240, 200, 180, 165, 144, 120, 100, 90, 75, 60, 50, 30, 24]
  static let advertisedRatesMilliHz = candidateRates.map { $0 * 1000 }
  private var entries: [CGDirectDisplayID: Entry] = [:]
  // WindowServer refuses a second display with the same vendor, product and
  // serial, even from another process.
  private static var nextSerial: UInt32 = 1
  private static let vendorID: UInt32 = 0x4F52
  private static let productID: UInt32 = 0x5644

  struct Configuration: Equatable, Codable {
    var width: Int
    var height: Int
    var scale: Int
    var hiDPI = false
    // Zero asks for the default mode, including equivalent system timings.
    var refreshMilliHz = 0

    var backingScale: Int { VirtualDisplayGeometry.backingScale(scale, hiDPI: hiDPI) }
    var effectiveRefreshMilliHz: Int { refreshMilliHz == 0 ? 60_000 : refreshMilliHz }

    // The system can change the backing factor independently of our descriptor.
    func observed(width: Int, height: Int, pixelWidth: Int, rate: Int) -> Self {
      var result = self
      let backing = pixelWidth / max(1, width)
      if backingScale != backing {
        result.hiDPI = backing == 2
        result.scale = 100
      }
      result.width = (width * result.scale + 99) / 100
      result.height = (height * result.scale + 99) / 100
      result.refreshMilliHz = rate
      return result
    }
  }

  private struct Entry {
    let identifier: String
    let object: AnyObject
    let name: String
    var configuration: Configuration
    let maxPixelsWide: Int
    let maxPixelsHigh: Int
    let initialRate: Int
    let fixedMode: Bool
    let createdAt: Date
  }

  private(set) var restoring = false
  private(set) var sessionActive = false
  private static let headlessConfigKey = "openremote.headlessVirtualDisplayConfig"

  private(set) var ids: [CGDirectDisplayID] = [] {
    didSet {
      if ids.count != oldValue.count {
        MainThreadWatchdog.shared.virtualCount(ids.count, created: ids.count > oldValue.count)
      }
    }
  }
  var displayID: CGDirectDisplayID { ids.first ?? 0 }

  static var available: Bool { NSClassFromString("CGVirtualDisplay") != nil }

  static var online: [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count))).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
  }

  static var hasUsablePhysicalDisplay: Bool {
    online.contains { !shared.contains($0) && isUsable($0) }
  }

  static var needed: Bool {
    if ProcessInfo.processInfo.environment["OPENREMOTE_VIRTUAL_DISPLAY"] == "1" { return true }
    return !hasUsablePhysicalDisplay
  }

  static func isUsable(_ id: CGDirectDisplayID) -> Bool {
    // WindowServer advertises its headless placeholder as active and online.
    // Its vendor and model are the FourCCs 'unkn' and 'virt'.
    let placeholder = CGDisplayVendorNumber(id) == 0x756e6b6e && CGDisplayModelNumber(id) == 0x76697274
    return !placeholder && CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
  }

  func contains(_ id: CGDirectDisplayID) -> Bool { entries[id] != nil }
  func configuration(_ id: CGDirectDisplayID) -> Configuration? { entries[id]?.configuration }
  func name(_ id: CGDirectDisplayID) -> String? { entries[id]?.name }
  func identifier(_ id: CGDirectDisplayID) -> String? { entries[id]?.identifier }

  struct Extent {
    let width: Int, height: Int, pixelWidth: Int, pixelHeight: Int
  }

  /// The size of a display. When a recreated virtual display is joined by
  /// another one, running processes lose its mode for good: CoreGraphics
  /// returns nil until the display is replaced. Its bounds and our own
  /// record of the scale stay valid.
  func extent(_ id: CGDirectDisplayID) -> Extent? {
    if let mode = DisplayModes.current(id) {
      return Extent(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight)
    }
    guard let backing = configuration(id)?.backingScale else { return nil }
    let bounds = CGDisplayBounds(id)
    let width = Int(bounds.width), height = Int(bounds.height)
    guard width > 0, height > 0 else { return nil }
    return Extent(width: width, height: height, pixelWidth: width * backing, pixelHeight: height * backing)
  }

  func displayID(for identifier: String) -> CGDirectDisplayID? {
    entries.first { $0.value.identifier == identifier }?.key
  }

  private func isLive(_ id: CGDirectDisplayID) -> Bool {
    guard let entry = entries[id] else { return false }
    if Date().timeIntervalSince(entry.createdAt) < 3.0 { return true }
    return Self.online.contains(id) && Self.isUsable(id)
  }

  private static func savedHeadlessConfiguration() -> Configuration? {
    guard let dict = UserDefaults.standard.dictionary(forKey: headlessConfigKey),
      let width = dict["width"] as? Int, let height = dict["height"] as? Int,
      let scale = dict["scale"] as? Int, let hiDPI = dict["hiDPI"] as? Bool,
      let refreshMilliHz = dict["refreshMilliHz"] as? Int,
      (320...maximumDimension).contains(width), (240...maximumDimension).contains(height),
      scales.contains(scale), refreshMilliHz == 0 || (1000...1_000_000).contains(refreshMilliHz)
    else { return nil }
    return Configuration(width: width, height: height, scale: scale, hiDPI: hiDPI, refreshMilliHz: refreshMilliHz)
  }

  private static func saveHeadlessConfiguration(_ config: Configuration) {
    UserDefaults.standard.set([
      "width": config.width, "height": config.height, "scale": config.scale,
      "hiDPI": config.hiDPI, "refreshMilliHz": config.refreshMilliHz,
    ], forKey: headlessConfigKey)
  }

  /// Ensures a headless host already has its primary virtual display online
  /// before a viewer connects, avoiding per-session display topology churn.
  ///
  /// Changes to the display layout can trigger Universal Control discovery
  /// and off-channel AWDL scans. Keep the display alive across sessions
  /// and restore its saved mode when the host starts.
  func prepareHeadlessIfNeeded() {
    guard Self.available, Self.needed else { return }
    if displayID != 0, isLive(displayID) { return }
    let id = create()
    guard id != 0 else { return }
    Task { @MainActor [weak self] in
      for _ in 0..<10 {
        guard let self, !self.sessionActive, !self.restoring, self.contains(id) else { return }
        if self.selectConfiguredMode(id) { return }
        try? await Task.sleep(nanoseconds: 150_000_000)
      }
    }
  }

  /// Used by the headless fallback and by older viewers.
  @discardableResult func create(width: Int = 1920, height: Int = 1080) -> CGDirectDisplayID {
    if displayID != 0 {
      if isLive(displayID) { return displayID }
      removeAll()
    }
    if Self.needed, let saved = Self.savedHeadlessConfiguration() {
      let id = add(configuration: saved)
      if id != 0 { return id }
    }
    return add(width: width, height: height)
  }

  @discardableResult func add(
    width: Int, height: Int, systemScale: Int = 0, label: String? = nil, fixedMode: Bool = false
  ) -> CGDirectDisplayID {
    let config: Configuration
    if systemScale == 100 || systemScale == 200 {
      guard VirtualDisplayGeometry.canRepresent(width, height, systemScale: systemScale) else { return 0 }
      config = Configuration(width: width, height: height, scale: systemScale, hiDPI: false)
    } else {
      config = Configuration(width: width, height: height, scale: 100, hiDPI: !fixedMode)
    }
    return add(configuration: config, label: label, fixedMode: fixedMode,
               allowNonHiDPIFallback: systemScale == 0)
  }

  @discardableResult private func add(
    configuration initial: Configuration, label: String? = nil, fixedMode: Bool = false,
    allowNonHiDPIFallback: Bool = true, serial: UInt32? = nil, key: String? = nil
  ) -> CGDirectDisplayID {
    guard ids.count < Self.capacity,
      (320...Self.maximumDimension).contains(initial.width),
      (240...Self.maximumDimension).contains(initial.height),
      Self.scales.contains(initial.scale)
    else { return 0 }
    let number = (1...Self.capacity).first { number in
      !entries.values.contains { $0.name == "Open Remote Virtual Display \(number)" }
    } ?? Self.capacity
    let name = label ?? "Open Remote Virtual Display \(number)"
    guard let created = Self.makeDisplay(
      name: name, config: initial, fixedMode: fixedMode, allowNonHiDPIFallback: allowNonHiDPIFallback,
      restoringSerial: serial
    ) else { return 0 }
    if let serial { Self.nextSerial = max(Self.nextSerial, serial &+ 1) }
    let identifier = key ?? "virtual-\(created.serial)"
    entries[created.id] = Entry(
      identifier: identifier, object: created.object, name: name, configuration: created.config,
      maxPixelsWide: created.maxPixelsWide, maxPixelsHigh: created.maxPixelsHigh,
      initialRate: created.config.effectiveRefreshMilliHz,
      fixedMode: fixedMode, createdAt: Date())
    ids.append(created.id)
    return created.id
  }

  private static func isStandardLandscape(_ width: Int, _ height: Int) -> Bool {
    candidateSizes.contains { $0.0 == width && $0.1 == height }
  }

  private static func physicalSizeMillimeters(pixelWidth: Int, pixelHeight: Int, fixedMode: Bool) -> NSSize {
    if fixedMode {
      return NSSize(width: Double(pixelWidth) / 5, height: Double(pixelHeight) / 5)
    }
    let w = Double(max(1, pixelWidth))
    let h = Double(max(1, pixelHeight))
    // Keep the physical aspect ratio faithful to the requested mode so
    // WindowServer does not reject portrait or ultrawide timings.
    let targetLongSide = h > w ? 299.0 : 531.0
    let scale = targetLongSide / max(w, h)
    return NSSize(width: max(60.0, (w * scale).rounded()), height: max(60.0, (h * scale).rounded()))
  }

  private static func makeDisplay(
    name: String, config initial: Configuration, fixedMode: Bool, allowNonHiDPIFallback: Bool,
    restoringSerial: UInt32? = nil
  ) -> (object: AnyObject, id: CGDirectDisplayID, config: Configuration, maxPixelsWide: Int, maxPixelsHigh: Int, serial: UInt32)? {
    guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
      let displayClass = NSClassFromString("CGVirtualDisplay")
    else { return nil }
    let (logicalWidth, logicalHeight, backing) = logicalMode(initial)
    let pixelWidth = logicalWidth * backing
    let pixelHeight = logicalHeight * backing
    let singleMode = fixedMode || logicalHeight > logicalWidth ||
      !isStandardLandscape(pixelWidth, pixelHeight) ||
      min(pixelWidth, pixelHeight) < 1080
    let boundsCandidates: [(Int, Int)] = singleMode
      ? [(pixelWidth, pixelHeight)]
      : [(Self.maximumDimension, Self.maximumDimension), (8192, 8192)]
        .filter { pixelWidth <= $0.0 && pixelHeight <= $0.1 }
    // Another process can claim a serial between the check and the creation.
    for _ in 0..<(restoringSerial == nil ? 4 : 1) {
      let serial = restoringSerial ?? takeSerial()
      var refused = true
      for (maxWide, maxHigh) in boundsCandidates {
        let descriptor = descriptorClass.init()
        descriptor.setValue(DispatchQueue.main, forKey: "queue")
        descriptor.setValue(name, forKey: "name")
        descriptor.setValue(maxWide, forKey: "maxPixelsWide")
        descriptor.setValue(maxHigh, forKey: "maxPixelsHigh")
        let physicalSize = physicalSizeMillimeters(
          pixelWidth: pixelWidth, pixelHeight: pixelHeight, fixedMode: fixedMode)
        descriptor.setValue(NSValue(size: physicalSize), forKey: "sizeInMillimeters")
        descriptor.setValue(vendorID, forKey: "vendorID")
        descriptor.setValue(productID, forKey: "productID")
        descriptor.setValue(serial, forKey: "serialNum")
        guard let object = Self.make(displayClass, "initWithDescriptor:", descriptor) else { continue }
        if (object.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0 != 0 { refused = false }
        var config = initial
        if !Self.apply(config, maxPixelsWide: maxWide, maxPixelsHigh: maxHigh, to: object, singleMode: singleMode) {
          guard allowNonHiDPIFallback, config.hiDPI else { continue }
          config.hiDPI = false
          guard Self.apply(config, maxPixelsWide: maxWide, maxPixelsHigh: maxHigh, to: object, singleMode: singleMode) else { continue }
        }
        guard
          let id = (object.value(forKey: "displayID") as? NSNumber)?.uint32Value, id != 0
        else { continue }
        return (object, id, config, maxWide, maxHigh, serial)
      }
      // A rejected mode would fail again under any other serial.
      if !refused { return nil }
    }
    return nil
  }

  private static func takeSerial() -> UInt32 {
    var count: UInt32 = 0
    var displays = [CGDirectDisplayID](repeating: 0, count: 32)
    if CGGetOnlineDisplayList(32, &displays, &count) != .success { count = 0 }
    let taken = Set(displays.prefix(Int(count)).filter {
      CGDisplayVendorNumber($0) == vendorID && CGDisplayModelNumber($0) == productID
    }.map(CGDisplaySerialNumber))
    let serial = VirtualDisplayGeometry.freeSerial(from: nextSerial, taken: taken)
    nextSerial = serial &+ 1
    return serial
  }

  /// macOS expresses UI scaling as a logical resolution, with a 2× HiDPI backing store.
  private static func apply(
    _ config: Configuration, maxPixelsWide: Int, maxPixelsHigh: Int, to display: AnyObject, singleMode: Bool = false
  ) -> Bool {
    guard let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
      let modeClass = NSClassFromString("CGVirtualDisplayMode"),
      let displayClass = NSClassFromString("CGVirtualDisplay")
    else { return false }
    let (width, height, backing) = logicalMode(config)
    let refresh = config.effectiveRefreshMilliHz
    let rate = Double(refresh) / 1000
    guard width * backing <= maxPixelsWide, height * backing <= maxPixelsHigh,
      let primary = mode(modeClass, width, height, rate)
    else { return false }
    let settings = settingsClass.init()
    settings.setValue(backing == 2 ? 1 : 0, forKey: "hiDPI")
    let selector = NSSelectorFromString("applySettings:")
    guard let impl = class_getMethodImplementation(displayClass, selector) else { return false }
    typealias Apply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
    let applySettings = unsafeBitCast(impl, to: Apply.self)
    let sizes = [(width, height)] + candidateSizes
      .map { config.hiDPI ? $0 : ($0.0 / backing, $0.1 / backing) }
      .filter { $0.0 * backing <= maxPixelsWide && $0.1 * backing <= maxPixelsHigh }
      .filter { $0 != (width, height) }
    func register(allSizes: Bool) -> Bool {
      var modes: [AnyObject] = [primary]
      if allSizes {
        for (w, h) in sizes where (w, h) != (width, height) {
          if let candidate = mode(modeClass, w, h, rate) { modes.append(candidate) }
        }
      }
      settings.setValue(modes, forKey: "modes")
      let applied = applySettings(display, selector, settings)
      return applied
    }
    // WindowServer may pick a landscape default or omit custom/portrait modes
    // when a display advertises a mix of unrelated timings.
    if singleMode { return register(allSizes: false) }
    return register(allSizes: true) || register(allSizes: false)
  }

  private static func logicalMode(_ config: Configuration) -> (Int, Int, Int) {
    let (width, height) = VirtualDisplayGeometry.logicalSize(config.width, config.height, scale: config.scale)
    return (width, height, config.backingScale)
  }

  private static func modeID(_ config: Configuration) -> String {
    let (width, height, backing) = logicalMode(config)
    return "\(width)x\(height)@\(backing)"
  }

  func configuration(_ id: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int,
                     refreshMilliHz: Int) -> Configuration? {
    guard var config = configuration(id) else { return nil }
    let backing = config.backingScale
    guard pixelWidth % backing == 0, pixelHeight % backing == 0 else { return nil }
    // Round up when translating pixel sizes back through the selected scale.
    config.width = (pixelWidth / backing * config.scale + 99) / 100
    config.height = (pixelHeight / backing * config.scale + 99) / 100
    config.refreshMilliHz = refreshMilliHz
    return config
  }

  /// WindowServer may start at a different advertised mode. Select the
  /// requested one after the display or its new mode list is online.
  func selectConfiguredMode(_ id: CGDirectDisplayID) -> Bool {
    guard let config = configuration(id) else { return false }
    let modeID = Self.modeID(config)
    func isSelected() -> Bool {
      DisplayModes.current(id).map { DisplayModes.matches($0, id: modeID, refreshMilliHz: config.refreshMilliHz) } ?? false
    }
    if isSelected() { return true }
    guard let mode = DisplayModes.matching(modeID, refreshMilliHz: config.refreshMilliHz, on: id),
      DisplayModes.apply(mode, on: id)
    else { return false }
    return isSelected()
  }

  // Only change the existing headless slot after beginSession took its snapshot.
  // Never recreate a display beneath an active capture or persist the downshift.
  func alignCaptureRate(_ fps: Int) {
    // strategy: H2
    guard fps == 60, Self.needed, ids.count == 1, let id = ids.first,
      let original = configuration(id), original.effectiveRefreshMilliHz > fps * 1000
    else { return }
    var aligned = original
    aligned.refreshMilliHz = fps * 1000
    guard configure(id, aligned, persistHeadless: false, inPlaceOnly: true) == id else { return }
    if !selectConfiguredMode(id) {
      _ = configure(id, original, persistHeadless: false, inPlaceOnly: true)
      _ = selectConfiguredMode(id)
    }
  }

  func configure(_ id: CGDirectDisplayID, _ config: Configuration,
                 persistHeadless: Bool = true, restoringSerial: UInt32? = nil, inPlaceOnly: Bool = false) -> CGDirectDisplayID? {
    guard var entry = entries[id] else { return nil }
    let available = entry.configuration.backingScale == config.backingScale &&
      DisplayModes.matching(Self.modeID(config), refreshMilliHz: config.refreshMilliHz, on: id) != nil
    // Temporary viewer settings must not replace the headless slot when
    // the compositor can already run at the requested rate. Re-register
    // just one rate. selectConfiguredMode verifies WindowServer's result.
    let temporary = !persistHeadless && id == ids.first && Self.needed &&
      config.backingScale == entry.configuration.backingScale &&
      config.effectiveRefreshMilliHz <= entry.initialRate &&
      config.effectiveRefreshMilliHz != entry.configuration.effectiveRefreshMilliHz
    if restoringSerial == nil && (available || (temporary && Self.apply(config, maxPixelsWide: entry.maxPixelsWide,
                                             maxPixelsHigh: entry.maxPixelsHigh, to: entry.object,
                                             singleMode: entry.fixedMode))) {
      entry.configuration = config
      entries[id] = entry
      if persistHeadless, Self.needed, id == ids.first {
        Self.saveHeadlessConfiguration(config)
      }
      return id
    }
    if inPlaceOnly { return nil }
    // WindowServer fixes a CGVirtualDisplay's compositor VSync clock to its
    // initial single-rate mode list (and a later applySettings: on the same
    // display neither reliably raises the rate nor avoids cadence jitter), so
    // recreate the display at the new refresh rate while keeping its stable
    // wire identifier and slot order.
    guard let created = Self.makeDisplay(
      name: entry.name, config: config, fixedMode: entry.fixedMode, allowNonHiDPIFallback: false,
      restoringSerial: restoringSerial
    ), created.id != id else { return nil }
    entries[created.id] = Entry(
      identifier: entry.identifier, object: created.object, name: entry.name,
      configuration: created.config, maxPixelsWide: created.maxPixelsWide,
      maxPixelsHigh: created.maxPixelsHigh, initialRate: created.config.effectiveRefreshMilliHz,
      fixedMode: entry.fixedMode, createdAt: Date())
    if let index = ids.firstIndex(of: id) {
      ids[index] = created.id
    } else {
      ids.append(created.id)
    }
    entries.removeValue(forKey: id)
    if persistHeadless, Self.needed, created.id == ids.first {
      Self.saveHeadlessConfiguration(created.config)
    }
    return created.id
  }

  func remove(_ id: CGDirectDisplayID) {
    entries.removeValue(forKey: id)
    ids.removeAll { $0 == id }
  }

  func removeAll() {
    entries.removeAll()
    ids.removeAll()
  }

  private static func make(_ cls: AnyClass, _ name: String, _ argument: AnyObject) -> AnyObject? {
    let selector = NSSelectorFromString(name)
    guard let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
      let impl = class_getMethodImplementation(cls, selector)
    else { return nil }
    typealias Init = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?
    return unsafeBitCast(impl, to: Init.self)(allocated, selector, argument)?.takeRetainedValue()
  }

  private static func mode(_ cls: AnyClass, _ width: Int, _ height: Int, _ rate: Double) -> AnyObject? {
    let selector = NSSelectorFromString("initWithWidth:height:refreshRate:")
    guard let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
      let impl = class_getMethodImplementation(cls, selector)
    else { return nil }
    typealias Init = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<AnyObject>?
    return unsafeBitCast(impl, to: Init.self)(allocated, selector, UInt(width), UInt(height), rate)?
      .takeRetainedValue()
  }
}


struct SecondDisplaySettings {
  let target: String
  let profile: String
  let width: Int
  let height: Int

  init?(_ values: [String: Any]) {
    guard let target = values["target"] as? String, !target.isEmpty,
      let profile = values["profile"] as? String,
      let width = values["width"] as? Int, let height = values["height"] as? Int,
      (640...1920).contains(width), (640...1920).contains(height)
    else { return nil }
    self.target = target
    self.profile = profile
    self.width = width
    self.height = height
  }

  /// Attach the new screen to the existing desktop at startup. The system's
  /// Displays settings handle later arrangement changes.
  static func placeOnRight(_ display: CGDirectDisplayID) -> Bool {
    let screens = VirtualDisplay.online.filter { $0 != display && VirtualDisplay.isUsable($0) }
      .map { CGDisplayBounds($0) }
    guard display != CGMainDisplayID(), CGDisplayIsActive(display) != 0,
      let edge = screens.max(by: { $0.maxX < $1.maxX })
    else { return false }
    let point = CGPoint(x: edge.maxX, y: edge.minY)
    var configuration: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
    if CGDisplayMirrorsDisplay(display) != kCGNullDirectDisplay,
      CGConfigureDisplayMirrorOfDisplay(configuration, display, kCGNullDirectDisplay) != .success
    {
      CGCancelDisplayConfiguration(configuration)
      return false
    }
    guard CGConfigureDisplayOrigin(configuration, display, Int32(point.x), Int32(point.y)) == .success else {
      CGCancelDisplayConfiguration(configuration)
      return false
    }
    return CGCompleteDisplayConfiguration(configuration, .forSession) == .success &&
      CGDisplayMirrorsDisplay(display) == kCGNullDirectDisplay && CGDisplayBounds(display).origin == point
  }
}

// A CG display ID only identifies one incarnation. Keep the slot identity
// separate from its current serial, which changes when the clock is rebuilt.
extension VirtualDisplay {
  struct SavedScreen: Codable, Equatable {
    let key: String
    let serial: UInt32
    let config: Configuration?
    let mode: String
    let rate: Int
    let origin: CGPoint
    let primary: Bool

    func matches(_ current: CGDisplayMode) -> Bool {
      DisplayModes.id(current) == mode && (DisplayModes.Timing(current)?.refreshMilliHz ?? 0) == rate
    }
  }

  private static var journal: URL? {
    guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
          let bundle = Bundle.main.bundleIdentifier else { return nil }
    return root.appendingPathComponent(bundle).appendingPathComponent("display-session-v1.json")
  }

  private func identity(_ id: CGDirectDisplayID) -> String? {
    if let key = identifier(id) { return key }
    guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
    return CFUUIDCreateString(nil, uuid) as String
  }

  func beginSession() -> Bool {
    guard !sessionActive, !restoring, let url = Self.journal else { return false }
    // Recovery already ran at host startup or previous disconnect. A missing
    // monitor must not lock out all future sessions. Replace the old journal
    // atomically only once the current desktop has been read successfully.
    if FileManager.default.fileExists(atPath: url.path) {
      NSLog("OpenRemote rebasing stale display snapshot on current desktop")
    }
    if Self.needed && ids.isEmpty { _ = create() }
    var screens = [SavedScreen]()
    for id in ids + Self.online.filter({ !contains($0) && Self.isUsable($0) }) {
      guard let key = identity(id), let extent = extent(id) else { return false }
      let current = DisplayModes.current(id)
      let rate = current.map { DisplayModes.Timing($0)?.refreshMilliHz ?? 0 } ??
        configuration(id)?.refreshMilliHz ?? 0
      let config = configuration(id)?.observed(width: extent.width, height: extent.height,
        pixelWidth: extent.pixelWidth, rate: rate)
      screens.append(SavedScreen(key: key, serial: CGDisplaySerialNumber(id), config: config,
        mode: current.map(DisplayModes.id) ?? "", rate: rate, origin: CGDisplayBounds(id).origin,
        primary: id == CGMainDisplayID()))
    }
    guard screens.contains(where: { $0.primary }) else { return false }
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(screens).write(to: url, options: .atomic)
      sessionActive = true
      return true
    } catch { return false }
  }

  func deferRecovery() { sessionActive = false }

  func recoverOrPrepare() {
    guard !sessionActive, !restoring else { return }
    guard let url = Self.journal, FileManager.default.fileExists(atPath: url.path) else {
      prepareHeadlessIfNeeded()
      return
    }
    restoring = true
    Task { @MainActor in
      if !(await self.restoreSession()) {
        NSLog("OpenRemote pending display recovery failed, preparing current desktop")
        self.prepareHeadlessIfNeeded()
      }
    }
  }

  @MainActor func restoreSession() async -> Bool {
    restoring = true
    defer { restoring = false; sessionActive = false }
    guard let url = Self.journal, let data = try? Data(contentsOf: url),
          let screens = try? JSONDecoder().decode([SavedScreen].self, from: data),
          screens.contains(where: { $0.primary }) else { return false }
    // Only physical monitors need to be restored to their pre-session mode and
    // layout. Headless virtual screens keep the user's latest configuration
    // instead of rolling back to an initial pre-session snapshot.
    let physical = screens.filter { $0.config == nil }
    if physical.isEmpty {
      if Self.needed {
        if ids.isEmpty { _ = create() }
        for extra in ids.dropFirst() { remove(extra) }
        if let first = ids.first, let config = configuration(first) {
          Self.saveHeadlessConfiguration(config)
        }
      } else {
        removeAll()
      }
      do { try FileManager.default.removeItem(at: url); return true } catch { return false }
    }
    let slots = screens.filter { $0.config != nil }
    let extras = ids.filter { id in !slots.contains { $0.key == identifier(id) } }
    for id in extras { remove(id) }
    for _ in 0..<12 {
      if !Self.online.contains(where: extras.contains), restoreLayout(physical) {
        do { try FileManager.default.removeItem(at: url); return true } catch { return false }
      }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return false
  }

  private func restoreLayout(_ screens: [SavedScreen]) -> Bool {
    let online = Self.online
    var moves = [(CGDirectDisplayID, CGPoint)]()
    var settled = true
    for screen in screens {
      guard let id = online.first(where: { identity($0) == screen.key }),
            let current = DisplayModes.current(id) else { return false }
      if !screen.matches(current) {
        if let mode = DisplayModes.all(id).first(where: screen.matches) { DisplayModes.apply(mode, on: id) }
        settled = false
      }
      if CGDisplayBounds(id).origin != screen.origin || (CGMainDisplayID() == id) != screen.primary {
        moves.append((id, screen.origin))
      }
    }
    guard settled else { return false }
    if moves.isEmpty { return true }
    var change: CGDisplayConfigRef?
    guard DisplayModes.canChangePrimary(online),
          CGBeginDisplayConfiguration(&change) == .success, let change else { return false }
    for (id, point) in moves {
      guard let x = Int32(exactly: point.x), let y = Int32(exactly: point.y),
            CGConfigureDisplayOrigin(change, id, x, y) == .success else {
        CGCancelDisplayConfiguration(change)
        return false
      }
    }
    _ = CGCompleteDisplayConfiguration(change, .forSession)
    return false // verify after WindowServer settles
  }
}
