import AppKit
import CoreGraphics
import IOKit

// The hardware layer. Listing modes and switching the ones macOS publishes is public
// CoreGraphics. Everything else here is private API, looked up by name at run time so a
// missing symbol turns a feature off instead of stopping the app from launching:
//   - the full mode table, which is the only place HiDPI modes of most external displays appear
//   - HDR and rotation, through the framework System Settings itself uses (MonitorPanel)
//   - brightness of external displays over DDC, and of Apple displays through DisplayServices

// MARK: - Private symbols

enum PrivateSymbols {
    private static let loaded: Void = {
        for path in [
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            "/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel",
        ] {
            dlopen(path, RTLD_NOW)
        }
    }()

    static func load() { _ = loaded }

    static func find<T>(_ name: String, as type: T.Type) -> T? {
        load()
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(address, to: type)
    }
}

// MARK: - Modes

struct DisplayMode: Identifiable, Hashable, Sendable {
    /// The system's number for the mode; what the mode table and `CGDisplayMode.ioDisplayModeID` both use.
    let number: Int32
    /// Size in points, which is what "looks like" means in System Settings.
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refresh: Double
    let flags: UInt32

    var id: Int32 { number }
    var isHiDPI: Bool { pixelWidth > width }
    var isNative: Bool { flags & 0x0200_0000 != 0 }
    var isDefault: Bool { flags & 0x4 != 0 }
    /// macOS marks modes it considers fit for the desktop; the rest are low-resolution duplicates.
    var isUsable: Bool { flags & 0x2 != 0 }
    var resolution: Resolution { Resolution(width: width, height: height, isHiDPI: isHiDPI) }

    var summary: String { "\(resolution.title) at \(Format.hertz(refresh)) Hz" }
}

struct Resolution: Hashable, Sendable {
    let width: Int
    let height: Int
    let isHiDPI: Bool

    var size: String { "\(width) × \(height)" }
    var title: String { isHiDPI ? "\(size) HiDPI" : size }
}

enum ModeTable {
    private typealias CountFunction = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> Void
    private typealias DescribeFunction = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> Void
    private typealias ConfigureFunction = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Int32) -> Void

    private static let count = PrivateSymbols.find("CGSGetNumberOfDisplayModes", as: CountFunction.self)
    private static let describe = PrivateSymbols.find("CGSGetDisplayModeDescriptionOfLength", as: DescribeFunction.self)
    private static let current = PrivateSymbols.find("CGSGetCurrentDisplayMode", as: CountFunction.self)
    private static let configure = PrivateSymbols.find("CGSConfigureDisplayMode", as: ConfigureFunction.self)

    /// False when the private table is missing; then only the modes macOS publishes are offered.
    static var hasFullTable: Bool { count != nil && describe != nil && current != nil && configure != nil }

    static func modes(of display: CGDirectDisplayID) -> [DisplayMode] {
        guard hasFullTable, let count, let describe else { return publicModes(of: display).map(DisplayMode.init) }
        var total: Int32 = 0
        count(display, &total)
        // Each record is 0xD4 bytes; read as 32-bit words the fields used here are:
        // 0 number, 2 and 3 size in points, 9 whole hertz, 47 hertz as 16.16, 48 flags, 50 and 51 size in pixels.
        let recordLength = 0xD4
        var record = [UInt32](repeating: 0, count: 64)
        return (0..<max(0, total)).compactMap { index in
            for word in record.indices { record[word] = 0 }
            describe(display, index, &record, Int32(recordLength))
            guard record[2] > 0, record[3] > 0 else { return nil }
            let exactRate = Double(record[47]) / 65536
            return DisplayMode(
                number: Int32(bitPattern: record[0]),
                width: Int(record[2]), height: Int(record[3]),
                pixelWidth: Int(record[50] > 0 ? record[50] : record[2]),
                pixelHeight: Int(record[51] > 0 ? record[51] : record[3]),
                refresh: exactRate > 0 ? exactRate : Double(record[9]),
                flags: record[48])
        }
    }

    static func currentNumber(of display: CGDirectDisplayID) -> Int32? {
        if hasFullTable, let current {
            var number: Int32 = -1
            current(display, &number)
            if number >= 0 { return number }
        }
        return CGDisplayCopyDisplayMode(display)?.ioDisplayModeID
    }

    /// Switches a display to a mode. A change made `.forAppOnly` lasts only while this
    /// process is alive, which is what makes an unconfirmed change safe to try.
    static func apply(_ number: Int32, to display: CGDirectDisplayID, scope: CGConfigureOption) -> Bool {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        if let mode = publicModes(of: display).first(where: { $0.ioDisplayModeID == number }) {
            guard CGConfigureDisplayWithDisplayMode(configuration, display, mode, nil) == .success else {
                CGCancelDisplayConfiguration(configuration)
                return false
            }
        } else if hasFullTable, let configure {
            configure(configuration, display, number)
        } else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        return CGCompleteDisplayConfiguration(configuration, scope) == .success
    }

    private static func publicModes(of display: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode]) ?? []
    }
}

private extension DisplayMode {
    init(_ mode: CGDisplayMode) {
        self.init(
            number: mode.ioDisplayModeID, width: mode.width, height: mode.height,
            pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight,
            refresh: mode.refreshRate, flags: mode.ioFlags)
    }
}

// MARK: - HDR and rotation

/// System Settings' own display objects. Used for HDR and rotation, which have no public API.
/// Main thread only.
enum MonitorPanel {
    static func displays() -> [CGDirectDisplayID: NSObject] {
        PrivateSymbols.load()
        guard let managerClass = NSClassFromString("MPDisplayMgr") as? NSObject.Type else { return [:] }
        let manager = managerClass.init()
        guard manager.responds(to: NSSelectorFromString("displays")),
              let list = manager.value(forKey: "displays") as? [NSObject] else { return [:] }
        var result: [CGDirectDisplayID: NSObject] = [:]
        for display in list {
            if let id = number("displayID", of: display) { result[CGDirectDisplayID(id.uint32Value)] = display }
        }
        return result
    }

    static func flag(_ key: String, of display: NSObject) -> Bool { number(key, of: display)?.boolValue ?? false }

    static func number(_ key: String, of display: NSObject) -> NSNumber? {
        // Asking for a key the object does not have raises an Objective-C exception, so check first.
        guard display.responds(to: NSSelectorFromString(key)) else { return nil }
        return display.value(forKey: key) as? NSNumber
    }

    static func set(_ key: String, to value: NSNumber, on display: NSObject) -> Bool {
        let setter = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
        guard display.responds(to: NSSelectorFromString(setter)) else { return false }
        display.setValue(value, forKey: key)
        return true
    }
}

// MARK: - Brightness

struct BrightnessReading: Sendable {
    enum Channel: Sendable { case ddc(maximum: Int), system }
    var fraction: Double
    var channel: Channel
}

/// Brightness of Apple's own panels (built-in, Studio Display), through the same calls the brightness keys use.
enum SystemBrightness {
    private typealias CanChange = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let canChange = PrivateSymbols.find("DisplayServicesCanChangeBrightness", as: CanChange.self)
    private static let get = PrivateSymbols.find("DisplayServicesGetBrightness", as: Get.self)
    private static let set = PrivateSymbols.find("DisplayServicesSetBrightness", as: Set.self)

    static func read(_ display: CGDirectDisplayID) -> BrightnessReading? {
        guard let canChange, let get, canChange(display) else { return nil }
        var value: Float = 0
        guard get(display, &value) == 0 else { return nil }
        return BrightnessReading(fraction: Double(value), channel: .system)
    }

    static func write(_ fraction: Double, to display: CGDirectDisplayID) -> Bool {
        guard let set else { return false }
        return set(display, Float(min(max(fraction, 0), 1))) == 0
    }
}

/// Monitor controls over DDC/CI, the I2C channel inside the display cable. On Apple silicon the
/// only way to it is IOKit's private IOAVService. Every call sleeps, so use `queue`.
enum DDC {
    static let queue = DispatchQueue(label: "SadeDisplay.ddc", qos: .userInitiated)
    static let brightnessCode: UInt8 = 0x10

    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let create = PrivateSymbols.find("IOAVServiceCreateWithService", as: Create.self)
    private static let readI2C = PrivateSymbols.find("IOAVServiceReadI2C", as: Transfer.self)
    private static let writeI2C = PrivateSymbols.find("IOAVServiceWriteI2C", as: Transfer.self)

    private static let chip: UInt32 = 0x37
    private static let host: UInt32 = 0x51
    /// DDC/CI asks for 40 to 50 ms of quiet between messages; a monitor ignores what comes sooner.
    private static let pause: UInt32 = 50_000

    static func read(_ code: UInt8, from display: CGDirectDisplayID) -> (current: Int, maximum: Int)? {
        guard let service = service(for: display), let readI2C, let writeI2C else { return nil }
        // Other software may be talking on the same bus, so a garbled reply is normal: try again.
        for _ in 0..<5 {
            var request: [UInt8] = [0x82, 0x01, code, 0]
            request[3] = checksum(of: request.dropLast(), seed: 0x6E ^ 0x51)
            usleep(pause)
            guard writeI2C(service, chip, host, &request, UInt32(request.count)) == kIOReturnSuccess else { continue }
            usleep(pause)
            var reply = [UInt8](repeating: 0, count: 11)
            guard readI2C(service, chip, host, &reply, UInt32(reply.count)) == kIOReturnSuccess else { continue }
            guard checksum(of: reply.dropLast(), seed: 0x50) == reply[10],
                  reply[2] == 0x02, reply[3] == 0, reply[4] == code else { continue }
            let maximum = Int(reply[6]) << 8 | Int(reply[7])
            let current = Int(reply[8]) << 8 | Int(reply[9])
            return (current, maximum)
        }
        return nil
    }

    static func write(_ code: UInt8, value: Int, to display: CGDirectDisplayID) -> Bool {
        guard let service = service(for: display), let writeI2C else { return false }
        var request: [UInt8] = [0x84, 0x03, code, UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF), 0]
        request[5] = checksum(of: request.dropLast(), seed: 0x6E ^ 0x51)
        var succeeded = false
        // Monitors drop the occasional write; sending it twice is the usual cure and is harmless.
        for _ in 0..<2 {
            usleep(pause)
            if writeI2C(service, chip, host, &request, UInt32(request.count)) == kIOReturnSuccess { succeeded = true }
        }
        return succeeded
    }

    static func brightness(of display: CGDirectDisplayID) -> BrightnessReading? {
        guard let value = read(brightnessCode, from: display), value.maximum > 0 else { return nil }
        return BrightnessReading(
            fraction: Double(value.current) / Double(value.maximum), channel: .ddc(maximum: value.maximum))
    }

    private static func checksum(of bytes: ArraySlice<UInt8>, seed: UInt8) -> UInt8 {
        bytes.reduce(seed) { $0 ^ $1 }
    }

    // Finding which I2C service belongs to which display. Each external output is a `dispextN`
    // node in the IO registry: it holds a framebuffer that carries the monitor's EDID identity,
    // and the same name appears in the path of that output's AV service.
    private static var services: [CGDirectDisplayID: CFTypeRef] = [:]

    private static func service(for display: CGDirectDisplayID) -> CFTypeRef? {
        if let known = services[display] { return known }
        guard let create, CGDisplayIsBuiltin(display) == 0 else { return nil }

        let outputs = entries(ofClass: "DCPAVServiceProxy").filter { property("Location", of: $0.entry) as? String == "External" }
        let framebuffers = entries(ofClass: "IOMobileFramebufferShim")
        defer { (outputs + framebuffers).forEach { IOObjectRelease($0.entry) } }

        let wanted = String(format: "%04X%02X%02X", CGDisplayVendorNumber(display), CGDisplayModelNumber(display) & 0xFF, CGDisplayModelNumber(display) >> 8)
        var matching: [io_service_t] = []
        for output in outputs {
            guard let node = output.path.split(separator: "/").last(where: { $0.hasPrefix("dispext") })?.split(separator: ":").first else { continue }
            let framebuffer = framebuffers.first { $0.path.contains("/\(node)@") || $0.path.contains("/\(node)/") }
            let identity = framebuffer.flatMap { property("EDID UUID", of: $0.entry) as? String } ?? ""
            if identity.replacingOccurrences(of: "-", with: "").uppercased().hasPrefix(wanted) { matching.append(output.entry) }
        }
        // Two monitors of the same model cannot be told apart this way; pair them in the order found.
        let twins = onlineDisplays().filter {
            CGDisplayVendorNumber($0) == CGDisplayVendorNumber(display) && CGDisplayModelNumber($0) == CGDisplayModelNumber(display)
        }
        let position = twins.firstIndex(of: display) ?? 0
        let chosen: io_service_t?
        if matching.indices.contains(position) {
            chosen = matching[position]
        } else if outputs.count == 1, onlineDisplays().filter({ CGDisplayIsBuiltin($0) == 0 }).count == 1 {
            chosen = outputs[0].entry
        } else {
            chosen = nil
        }
        guard let chosen, let made = create(kCFAllocatorDefault, chosen)?.takeRetainedValue() else { return nil }
        services[display] = made
        return made
    }

    /// Forget the display-to-service pairing; call on `queue` when displays are plugged or unplugged.
    static func forgetServices() { services.removeAll() }

    private static func entries(ofClass name: String) -> [(entry: io_service_t, path: String)] {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [(io_service_t, String)] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            var path = [CChar](repeating: 0, count: 1024)
            IORegistryEntryGetPath(entry, kIOServicePlane, &path)
            found.append((entry, String(cString: path)))
        }
        return found
    }

    private static func property(_ key: String, of entry: io_service_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

// MARK: - Arrangement

func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

enum Arrangement {
    /// The main display is the one whose corner sits at the origin, so moving every display by
    /// the same amount until the chosen one is there makes it the main display. Public API.
    static func makeMain(_ display: CGDirectDisplayID) -> Bool {
        let offset = CGDisplayBounds(display).origin
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        for other in onlineDisplays() where CGDisplayIsActive(other) != 0 && CGDisplayMirrorsDisplay(other) == kCGNullDirectDisplay {
            let origin = CGDisplayBounds(other).origin
            CGConfigureDisplayOrigin(configuration, other, Int32(origin.x - offset.x), Int32(origin.y - offset.y))
        }
        return CGCompleteDisplayConfiguration(configuration, .permanently) == .success
    }
}

enum Format {
    static func hertz(_ rate: Double) -> String {
        abs(rate - rate.rounded()) < 0.005 ? String(Int(rate.rounded())) : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), rate)
    }
}
