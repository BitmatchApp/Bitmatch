import Foundation

#if os(macOS)
import DiskArbitration
import IOKit
import IOUSBHost
#endif

/// A reported connection fact, not a drive benchmark or a safety verdict.
public enum DriveConnectionInfo: Equatable, Sendable {
    case usb2HighSpeed
    case usbLink(rate: UInt64, devices: Set<UInt64>)
    case sd(mode: String)

    public var bitsPerSecond: UInt64? {
        switch self {
        case .usb2HighSpeed: 480_000_000
        case .usbLink(let rate, _): rate
        case .sd: nil
        }
    }

    public func sharesUSBPath(with other: Self) -> Bool {
        guard case .usbLink(_, let devices) = self, case .usbLink(_, let others) = other else { return false }
        return !devices.isDisjoint(with: others)
    }
}

public protocol DriveConnectionInfoProviding: Sendable {
    func connectionInfo(for url: URL) -> DriveConnectionInfo?
}

/// Reads the selected drive's registry ancestry. It never opens a USB user
/// client, claims the device, or probes transfer speed.
public struct SystemDriveConnectionInfoProvider: DriveConnectionInfoProviding {
    public init() {}

    public func connectionInfo(for url: URL) -> DriveConnectionInfo? {
#if os(macOS)
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let service = Self.mediaService(for: url) else { return nil }
        var initialID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &initialID) == KERN_SUCCESS else {
            IOObjectRelease(service)
            return nil
        }

        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { if root != 0 { IOObjectRelease(root) } }
        let fact = DriveConnectionRegistryWalk.find(
            startingAt: service,
            isCancelled: { Task.isCancelled },
            isUSBDevice: { IOObjectConformsTo($0, "IOUSBHostDevice") != 0 },
            speed: { entry in
                guard let value = IORegistryEntryCreateCFProperty(
                    entry, IOUSBHostMatchingPropertyKey.speed.rawValue as CFString,
                    kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? NSNumber else { return nil }
                // Do not truncate a fractional or unrelated property into a
                // known speed. USBSpeed uses the IOUSBHost enum, not the older
                // USBDeviceSpeed enum, whose high-speed value is different.
                let number = value.doubleValue
                guard number.isFinite, number.rounded() == number,
                      (0...7).contains(number) else { return nil }
                return Int(number)
            },
            link: { entry in
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS, id != 0,
                      let number = IORegistryEntryCreateCFProperty(entry, "UsbLinkSpeed" as CFString,
                          kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber,
                      let rate = UInt64(exactly: number.doubleValue) else { return nil }
                return (id, rate)
            },
            isRoot: { root != 0 && IOObjectIsEqualTo($0, root) != 0 },
            sdMode: { entry in
                guard IOObjectConformsTo(entry, "AppleSDXCSlot") != 0 else { return nil }
                return IORegistryEntryCreateCFProperty(entry, "Speed Mode" as CFString,
                    kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            },
            parent: { entry in
                var parent: io_registry_entry_t = 0
                guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS,
                      parent != 0 else { return nil }
                return parent
            },
            release: { IOObjectRelease($0) }
        )
        guard fact != nil, !Task.isCancelled,
              let current = Self.mediaService(for: url) else { return nil }
        defer { IOObjectRelease(current) }
        var currentID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(current, &currentID) == KERN_SUCCESS,
              currentID == initialID, !Task.isCancelled else { return nil }
        return fact
#else
        return nil
#endif
    }

#if os(macOS)
    /// The returned registry handle is owned by the caller.
    /// The BSD name of the whole disk behind the volume holding `url`
    /// ("disk4" for a partition disk4s2; the container disk for an APFS
    /// volume), or nil when Disk Arbitration cannot resolve it.
    static func wholeDiskName(for url: URL) -> String? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = SelectedVolumeDiskResolver.disk(
                for: url,
                readVolumeRoot: { try? $0.resourceValues(forKeys: [.volumeURLKey]).volume },
                makeDisk: { DADiskCreateFromVolumePath(kCFAllocatorDefault, session, $0 as CFURL) }
              ) else {
            return nil
        }
        let whole = DADiskCopyWholeDisk(disk) ?? disk
        guard let description = DADiskCopyDescription(whole) as? [String: Any] else { return nil }
        return description[kDADiskDescriptionMediaBSDNameKey as String] as? String
    }

    static func mediaService(for url: URL) -> io_service_t? {
        guard let name = wholeDiskName(for: url),
              let matching = name.withCString({ IOBSDNameMatching(kIOMainPortDefault, 0, $0) }) else {
            return nil
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        return service == 0 ? nil : service
    }
#endif
}

/// Consume each acquired handle. A hub can limit a known device rate but
/// never supply a missing one. Only the nearest device gets the USB 2 fallback.
enum DriveConnectionRegistryWalk {
    private static let knownRates: Set<UInt64> = [
        12_000_000, 480_000_000, 5_000_000_000, 10_000_000_000, 20_000_000_000, 40_000_000_000
    ]
    static func find<Handle>(
        startingAt initial: Handle,
        limit: Int = 64,
        isCancelled: () -> Bool,
        isUSBDevice: (Handle) -> Bool,
        speed: (Handle) -> Int?,
        link: (Handle) -> (id: UInt64, rate: UInt64)? = { _ in nil },
        isRoot: (Handle) -> Bool = { _ in false },
        sdMode: (Handle) -> String? = { _ in nil },
        parent: (Handle) -> Handle?,
        release: (Handle) -> Void
    ) -> DriveConnectionInfo? {
        var current = initial
        defer { release(current) }
        guard limit > 0 else { return nil }
        var devices = Set<UInt64>()
        var slowest: UInt64?
        for depth in 0..<limit {
            guard !isCancelled() else { return nil }
            if isRoot(current) {
                guard let slowest, !isCancelled() else { return nil }
                return .usbLink(rate: slowest, devices: devices)
            }
            if devices.isEmpty, let mode = sdMode(current) {
                guard ["UHS: SDR12", "UHS: SDR25", "UHS: SDR50", "UHS: SDR104", "UHS: DDR50"].contains(mode),
                      !isCancelled() else { return nil }
                return .sd(mode: String(mode.dropFirst(5)))
            }
            if isUSBDevice(current) {
                guard let hop = link(current) else {
                    guard devices.isEmpty, !isCancelled(), speed(current) == 3, !isCancelled() else { return nil }
                    return .usb2HighSpeed
                }
                guard knownRates.contains(hop.rate), hop.id != 0, devices.insert(hop.id).inserted else { return nil }
                slowest = min(slowest ?? hop.rate, hop.rate)
            }
            guard depth + 1 < limit, !isCancelled(), let next = parent(current) else { return nil }
            release(current)
            current = next
        }
        return nil
    }
}
