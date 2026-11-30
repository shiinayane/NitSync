import Foundation
import IOKit

/// DDC/CI on Apple Silicon through IOAVService. The IOAVService calls are private
/// IOKit symbols, so they are looked up at runtime instead of linked.
enum DDC {
    struct Monitor {
        let service: CFTypeRef
        let entryID: UInt64
        let maxValue: Int
        let edid: EDID?

        /// Calibration key: from the EDID, so it survives reconnects and port changes.
        var key: String { edid?.key ?? "unknown" }
        var name: String { edid?.name ?? L("External Display") }
    }

    static let brightnessVCP: UInt8 = 0x10
    static let inputVCP: UInt8 = 0x60

    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias EDIDFn = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

    private static let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
    private static let createFn: CreateFn? = symbol("IOAVServiceCreateWithService")
    private static let writeFn: I2CFn? = symbol("IOAVServiceWriteI2C")
    private static let readFn: I2CFn? = symbol("IOAVServiceReadI2C")
    private static let edidFn: EDIDFn? = symbol("IOAVServiceCopyEDID")

    private static let chipAddress: UInt32 = 0x37
    private static let dataAddress: UInt32 = 0x51

    private static func symbol<T>(_ name: String) -> T? {
        guard let handle, let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    /// External AV services that answer a DDC brightness read.
    static func discover() -> [Monitor] {
        guard let create = createFn else { return [] }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var found: [Monitor] = []
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let location = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard location == "External",
                  let svc = create(kCFAllocatorDefault, s)?.takeRetainedValue(),
                  let reply = read(svc, vcp: brightnessVCP), reply.max > 0 else { continue }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &id)
            found.append(Monitor(service: svc, entryID: id, maxValue: reply.max, edid: edid(svc)))
        }
        return found
    }

    /// The EDID the display pipeline already holds for this service; no DDC traffic.
    static func edid(_ svc: CFTypeRef) -> EDID? {
        guard let copy = edidFn else { return nil }
        var out: Unmanaged<CFData>?
        guard copy(svc, &out) == kIOReturnSuccess, let data = out?.takeRetainedValue() else { return nil }
        return EDID(data as Data)
    }

    static func read(_ svc: CFTypeRef, vcp: UInt8) -> (current: Int, max: Int)? {
        guard let write = writeFn, let read = readFn else { return nil }
        var request: [UInt8] = [0x82, 0x01, vcp, 0]
        request[3] = request[0..<3].reduce(0x6E ^ 0x51, ^)
        for _ in 0..<3 {
            usleep(10_000)
            guard write(svc, chipAddress, dataAddress, &request, UInt32(request.count)) == kIOReturnSuccess else { continue }
            usleep(50_000)
            var buf = [UInt8](repeating: 0, count: 12)
            guard read(svc, chipAddress, dataAddress, &buf, UInt32(buf.count)) == kIOReturnSuccess else { continue }
            // VCP reply: source 0x6E, length 0x88, then 0x02, result, vcp, type, maxH, maxL, curH,
            // curL, and a checksum (XOR of 0x50 and everything before it). Measured on the
            // AW2725Q: 6E 88 02 00 10 00 00 64 00 22 E2. A reply that fails the checksum is a
            // garbled read; trusting it could fix a wrong maximum for the whole session.
            // A reply without that framing (other monitors or adapters may differ) is still
            // taken by its 02 00 <vcp> pattern, as before, so such a monitor isn't lost.
            var framed = false
            for i in 2..<(buf.count - 8) where buf[i - 2] == 0x6E && buf[i - 1] == 0x88
                && buf[i] == 0x02 && buf[i + 1] == 0x00 && buf[i + 2] == vcp {
                framed = true
                if buf[(i - 2)...(i + 7)].reduce(0x50, ^) == buf[i + 8] {
                    return (Int(buf[i + 6]) << 8 | Int(buf[i + 7]), Int(buf[i + 4]) << 8 | Int(buf[i + 5]))
                }
            }
            if framed { continue }
            for i in 0..<(buf.count - 7) where buf[i] == 0x02 && buf[i + 1] == 0x00 && buf[i + 2] == vcp {
                return (Int(buf[i + 6]) << 8 | Int(buf[i + 7]), Int(buf[i + 4]) << 8 | Int(buf[i + 5]))
            }
        }
        return nil
    }

    /// Input select (VCP 0x60). The low byte is the input on screen. The AW2725Q's high byte
    /// looks like the input this link is plugged into (over HDMI 1: 0x1111, and 0x1112 after
    /// switching to HDMI 2), but it was only seen from one port, so it could also be a
    /// constant; the engine trusts it only after seeing it shown. A 0 high byte is no link.
    static func readInput(_ svc: CFTypeRef) -> (shown: Int, link: Int?)? {
        guard let reply = read(svc, vcp: inputVCP) else { return nil }
        let high = reply.current >> 8
        return (reply.current & 0xFF, high == 0 ? nil : high)
    }

    /// The monitor's capabilities string (DDC/CI request 0xF3, read in fragments of up to 32
    /// bytes until an empty one). Slow (AW2725Q: 514 bytes, 18 fragments, 2.7 s), so callers
    /// cache it. A fragment that fails its checksum or echoes the wrong offset is read again:
    /// around input switches the AW2725Q's replies sometimes carry another host's fragments.
    static func capabilities(_ svc: CFTypeRef) -> String? {
        guard let write = writeFn, let read = readFn else { return nil }
        var bytes: [UInt8] = []
        while bytes.count < 4096 {
            let offset = bytes.count
            var fragment: [UInt8]?
            for attempt in 0..<5 where fragment == nil {
                usleep(attempt == 0 ? 60_000 : 120_000)
                var request: [UInt8] = [0x83, 0xF3, UInt8(offset >> 8), UInt8(offset & 0xFF), 0]
                request[4] = request[0..<4].reduce(0x6E ^ 0x51, ^)
                guard write(svc, chipAddress, dataAddress, &request, UInt32(request.count)) == kIOReturnSuccess else { continue }
                usleep(60_000)
                // 6E, 0x80 | length, E3, offset (2 bytes), up to 32 data bytes, checksum.
                var buf = [UInt8](repeating: 0, count: 38)
                guard read(svc, chipAddress, dataAddress, &buf, UInt32(buf.count)) == kIOReturnSuccess else { continue }
                let length = Int(buf[1] & 0x7F)
                guard buf[0] == 0x6E, buf[1] & 0x80 != 0, buf[2] == 0xE3, (3...35).contains(length),
                      Int(buf[3]) << 8 | Int(buf[4]) == offset,
                      buf[0..<(length + 2)].reduce(0x50, ^) == buf[length + 2] else { continue }
                fragment = Array(buf[5..<(length + 2)])
            }
            guard let fragment else { return nil }
            if fragment.isEmpty { break }
            bytes += fragment
        }
        return String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self)
    }

    /// Input values a capabilities string lists for VCP 0x60, e.g. `60( 0F 11 12)` on the
    /// AW2725Q. Only the `vcp(…)` section counts. Some monitors list values they don't take,
    /// or none at all; the list is what the menu offers, nothing more.
    static func inputs(inCapabilities caps: String) -> [Int] {
        guard let start = caps.range(of: "vcp(") else { return [] }
        let section = String(caps[start.upperBound...])
        guard let regex = try? NSRegularExpression(pattern: "(?:^|[\\s()])60\\(([0-9A-Fa-f\\s]*)\\)"),
              let match = regex.firstMatch(in: section, range: NSRange(section.startIndex..., in: section)),
              let range = Range(match.range(at: 1), in: section) else { return [] }
        var seen = Set<Int>()
        return section[range].split(whereSeparator: \.isWhitespace)
            .compactMap { Int($0, radix: 16) }
            .filter { (1...0xFF).contains($0) && seen.insert($0).inserted }
    }

    static func write(_ svc: CFTypeRef, vcp: UInt8, value: Int) -> Bool {
        guard let write = writeFn else { return false }
        let v = UInt16(clamping: value)
        var packet: [UInt8] = [0x84, 0x03, vcp, UInt8(v >> 8), UInt8(v & 0xFF), 0]
        packet[5] = packet[0..<5].reduce(0x6E ^ 0x51, ^)
        for attempt in 0..<2 {
            if attempt > 0 { usleep(20_000) }
            if write(svc, chipAddress, dataAddress, &packet, UInt32(packet.count)) == kIOReturnSuccess { return true }
        }
        return false
    }
}
