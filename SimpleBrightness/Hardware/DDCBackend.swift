import CoreGraphics
import Foundation
import IOKit
import os

/// DDC/CI wire format (VESA MCCS over I²C), as pure functions (unit-tested).
enum DDCProtocol {
    /// VCP code of the backlight luminance.
    static let brightnessCode: UInt8 = 0x10

    /// Appends the DDC checksum: XOR of the destination (0x6E), the source (0x51)
    /// and every payload byte.
    static func packet(_ payload: [UInt8]) -> [UInt8] {
        payload + [payload.reduce(0x6E ^ 0x51, ^)]
    }

    static func getVCPRequest(_ code: UInt8) -> [UInt8] {
        packet([0x82, 0x01, code])
    }

    static func setVCPRequest(_ code: UInt8, value: Int) -> [UInt8] {
        let value = UInt16(clamping: value)
        return packet([0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    /// Parses a "VCP feature reply": `6E 88 02 <result> <code> <type> maxH maxL curH curL chk`.
    /// Returns nil unless the reply is for `code`, reports success and has a sane maximum.
    static func parseVCPReply(_ bytes: [UInt8], code: UInt8) -> (current: Int, maximum: Int)? {
        guard let start = bytes.firstIndex(of: 0x02), start + 7 < bytes.count,
              bytes[start + 1] == 0x00, bytes[start + 2] == code else { return nil }
        let maximum = Int(bytes[start + 4]) << 8 | Int(bytes[start + 5])
        let current = Int(bytes[start + 6]) << 8 | Int(bytes[start + 7])
        guard maximum > 0, current <= maximum else { return nil }
        return (current, maximum)
    }
}

/// Hardware brightness of third-party monitors through **DDC/CI**, using the
/// **private** IOKit functions `IOAVServiceCreateWithService`, `IOAVServiceReadI2C` and
/// `IOAVServiceWriteI2C` (Apple Silicon; the same ones MonitorControl, m1ddc and
/// BetterDisplay rely on). Resolved with `dlsym`: if any is missing the backend is not
/// created and third-party monitors stay "not supported".
///
/// Measured on macOS 27.3 (2026-12-24), MacBook Pro M4 + Dell U2515H over USB-C:
/// a read takes ~46–49 ms, writes are read back exactly.
///
/// Matching a CoreGraphics display to its I²C service: each external display has an
/// `IOMobileFramebufferShim` (older systems: `AppleCLCD2`) whose `DisplayAttributes`
/// carry the EDID vendor, product and serial; its `DCPAVServiceProxy` ("Location" =
/// "External") is found by port name (see `externalEndpoints`). The pair is then matched to `CGDisplayVendorNumber`/`ModelNumber`/`SerialNumber`. Two monitors
/// that cannot be told apart (same model, no serial) are left unsupported rather than
/// risk writing to the wrong one.
///
/// DDC monitors do not report changes: no notifications, so sync is one-way for them
/// (they follow; a change made with their own buttons is seen at the next read).
final class DDCBackend: @unchecked Sendable {
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let log = Logger(subsystem: Log.subsystem, category: "DDC")
    private static let chipAddress: UInt32 = 0x37
    private static let dataAddress: UInt32 = 0x51
    /// DDC/CI asks for ~40–50 ms between transactions; the monitor ignores faster ones.
    static let transactionInterval: TimeInterval = 0.05
    /// A value read this recently is reused (DisplayManager and the controller both
    /// ask right after one another; each read costs ~50 ms of I²C).
    private static let freshness: TimeInterval = 1.0
    /// A display that did not answer is not probed again for this long.
    private static let negativeCacheDuration: TimeInterval = 5

    /// One monitor's I²C link. `lock` serialises its transactions (reads come from
    /// the main actor, writes from the writer queue).
    private final class Link {
        let service: CFTypeRef
        let registryID: UInt64
        let lock = NSLock()
        var maximum = 100
        var lastValue: Double?
        var lastValueTime: TimeInterval = 0
        var lastTransaction: TimeInterval = 0
        init(service: CFTypeRef, registryID: UInt64) {
            self.service = service
            self.registryID = registryID
        }
    }

    private let create: CreateFn
    private let readI2C: I2CFn
    private let writeI2C: I2CFn
    private let lock = NSLock()   // guards `links` and `unanswered`
    private var links: [CGDirectDisplayID: Link] = [:]
    private var unanswered: [CGDirectDisplayID: TimeInterval] = [:]

    init?() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL),
              let create = dlsym(handle, "IOAVServiceCreateWithService"),
              let read = dlsym(handle, "IOAVServiceReadI2C"),
              let write = dlsym(handle, "IOAVServiceWriteI2C") else {
            Self.log.error("IOAVService symbols not found: DDC disabled")
            return nil
        }
        self.create = unsafeBitCast(create, to: CreateFn.self)
        self.readI2C = unsafeBitCast(read, to: I2CFn.self)
        self.writeI2C = unsafeBitCast(write, to: I2CFn.self)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Backend operations (called by CompositeBackend)

    /// Resolves the display's I²C service and checks that it answers a brightness read.
    func supports(_ display: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(display) == 0 else { return false }
        if let until = lock.withLock({ unanswered[display] }), Self.now < until { return false }
        guard let (service, registryID) = resolveService(for: display) else {
            remember(display, link: nil)
            return false
        }
        // Reuse the link if the service is the same (not replugged), so its cache survives.
        let link = lock.withLock { links[display] }.flatMap { $0.registryID == registryID ? $0 : nil }
            ?? Link(service: service, registryID: registryID)
        guard readBrightness(link, attempts: 2) != nil else {
            remember(display, link: nil)
            return false
        }
        remember(display, link: link)
        return true
    }

    func brightness(of display: CGDirectDisplayID) -> Double? {
        guard let link = lock.withLock({ links[display] }) else { return nil }
        if let value = link.lock.withLock({ link.lastValue }),
           Self.now - link.lock.withLock({ link.lastValueTime }) < Self.freshness {
            return value
        }
        return readBrightness(link, attempts: 3)
    }

    func setBrightness(_ value: Double, of display: CGDirectDisplayID) -> Bool {
        guard value.isFinite, let link = lock.withLock({ links[display] }) else { return false }
        return link.lock.withLock {
            let raw = Int((min(max(value, 0), 1) * Double(link.maximum)).rounded())
            let ok = transact(link, DDCProtocol.setVCPRequest(DDCProtocol.brightnessCode, value: raw), reply: nil)
            if ok {
                link.lastValue = Double(raw) / Double(link.maximum)
                link.lastValueTime = Self.now
            } else {
                Self.log.error("DDC write failed on display \(display)")
            }
            return ok
        }
    }

    // MARK: I²C

    private func remember(_ display: CGDirectDisplayID, link: Link?) {
        lock.withLock {
            links[display] = link
            unanswered[display] = link == nil ? Self.now + Self.negativeCacheDuration : nil
        }
    }

    private func readBrightness(_ link: Link, attempts: Int) -> Double? {
        link.lock.withLock {
            for _ in 0..<attempts {
                var reply = [UInt8](repeating: 0, count: 12)
                guard transact(link, DDCProtocol.getVCPRequest(DDCProtocol.brightnessCode), reply: &reply),
                      let parsed = DDCProtocol.parseVCPReply(reply, code: DDCProtocol.brightnessCode) else { continue }
                link.maximum = parsed.maximum
                let value = Double(parsed.current) / Double(parsed.maximum)
                link.lastValue = value
                link.lastValueTime = Self.now
                return value
            }
            return nil
        }
    }

    /// One write, optionally followed by a read. Caller holds `link.lock`.
    private func transact(_ link: Link, _ request: [UInt8], reply: UnsafeMutablePointer<[UInt8]>?) -> Bool {
        let wait = link.lastTransaction + Self.transactionInterval - Self.now
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        defer { link.lastTransaction = Self.now }
        var request = request
        let written = request.withUnsafeMutableBytes {
            writeI2C(link.service, Self.chipAddress, Self.dataAddress, $0.baseAddress!, UInt32($0.count))
        }
        guard written == kIOReturnSuccess else { return false }
        guard let reply else { return true }
        // The monitor needs ~40 ms to prepare its answer.
        Thread.sleep(forTimeInterval: 0.04)
        let read = reply.pointee.withUnsafeMutableBytes {
            readI2C(link.service, Self.chipAddress, Self.dataAddress, $0.baseAddress!, UInt32($0.count))
        }
        return read == kIOReturnSuccess
    }

    // MARK: IORegistry matching

    private func resolveService(for display: CGDirectDisplayID) -> (CFTypeRef, UInt64)? {
        let vendor = Int(CGDisplayVendorNumber(display))
        let product = Int(CGDisplayModelNumber(display))
        let serial = Int(CGDisplaySerialNumber(display))
        let candidates = externalEndpoints().filter { endpoint in
            endpoint.vendor == vendor && endpoint.product == product
                && (serial == 0 || endpoint.serial == nil || endpoint.serial == serial)
        }
        defer { candidates.forEach { IOObjectRelease($0.proxy) } }
        guard candidates.count == 1, let match = candidates.first else {
            if candidates.count > 1 {
                Self.log.notice("Display \(display): \(candidates.count) identical monitors, DDC skipped")
            }
            return nil
        }
        var registryID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(match.proxy, &registryID)
        guard let service = create(kCFAllocatorDefault, match.proxy)?.takeRetainedValue() else { return nil }
        return (service, registryID)
    }

    private struct Endpoint {
        let vendor: Int
        let product: Int
        let serial: Int?
        let proxy: io_service_t   // retained; released by the caller
    }

    /// Every external framebuffer paired with its `DCPAVServiceProxy`.
    ///
    /// Measured on macOS 27.3 (MacBook Pro M4): the proxy does not live under the
    /// framebuffer's node but under the display coprocessor; the link is the name.
    /// The framebuffer's parent is `dispext0`, the proxy's parent is
    /// `dispext0:dcpav-service-epic:0`. Fallback: one external framebuffer and one
    /// external proxy left unpaired belong together.
    private func externalEndpoints() -> [Endpoint] {
        struct Framebuffer { let port: String; let vendor: Int; let product: Int; let serial: Int? }
        var framebuffers: [Framebuffer] = []
        for className in ["IOMobileFramebufferShim", "AppleCLCD2"] {
            forEachService(className) { framebuffer in
                guard let attributes = property(framebuffer, "DisplayAttributes") as? [String: Any],
                      let product = attributes["ProductAttributes"] as? [String: Any],
                      let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.intValue,
                      let productID = (product["ProductID"] as? NSNumber)?.intValue,
                      let port = parentName(framebuffer) else { return }
                framebuffers.append(Framebuffer(port: port, vendor: vendor, product: productID,
                                                serial: (product["SerialNumber"] as? NSNumber)?.intValue))
            }
        }
        var proxies: [(port: String, proxy: io_service_t)] = []
        forEachService("DCPAVServiceProxy") { proxy in
            guard property(proxy, "Location") as? String == "External" else { return }
            let port = parentName(proxy).map { String($0.split(separator: ":").first ?? "") } ?? ""
            IOObjectRetain(proxy)
            proxies.append((port, proxy))
        }
        var endpoints: [Endpoint] = []
        var unpairedFramebuffers: [Framebuffer] = []
        for framebuffer in framebuffers {
            if let index = proxies.firstIndex(where: { $0.port == framebuffer.port }) {
                let proxy = proxies.remove(at: index).proxy
                endpoints.append(Endpoint(vendor: framebuffer.vendor, product: framebuffer.product,
                                          serial: framebuffer.serial, proxy: proxy))
            } else {
                unpairedFramebuffers.append(framebuffer)
            }
        }
        if unpairedFramebuffers.count == 1, proxies.count == 1, let framebuffer = unpairedFramebuffers.first {
            endpoints.append(Endpoint(vendor: framebuffer.vendor, product: framebuffer.product,
                                      serial: framebuffer.serial, proxy: proxies.removeFirst().proxy))
        }
        proxies.forEach { IOObjectRelease($0.proxy) }
        return endpoints
    }

    private func forEachService(_ className: String, _ body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            body(service)
            IOObjectRelease(service)
        }
    }

    private func parentName(_ entry: io_registry_entry_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        var name = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(parent, &name) == KERN_SUCCESS else { return nil }
        return String(cString: name)
    }

    private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
