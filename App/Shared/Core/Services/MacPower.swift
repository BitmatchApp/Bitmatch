#if os(macOS)
import Foundation
import IOKit.ps

enum MacPower {
    /// True when macOS lists a built-in battery.
    static let isLaptop: Bool = {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return sources.contains { source in
            let facts = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any]
            return facts?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }()
}
#endif
