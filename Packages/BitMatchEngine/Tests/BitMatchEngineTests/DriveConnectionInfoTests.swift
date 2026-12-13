import XCTest
@testable import BitMatchEngine

final class DriveConnectionInfoTests: XCTestCase {
    func testUSBPathRateRequiresEveryHopAndStopsAtTheRegistryRoot() {
        func read(_ hops: [UInt64?]) -> DriveConnectionInfo? {
            var releases = [Int]()
            let result = DriveConnectionRegistryWalk.find(
                startingAt: 0, isCancelled: { false }, isUSBDevice: { $0 < hops.count }, speed: { _ in nil },
                link: { index in hops[index].map { (UInt64(index + 1), $0) } },
                isRoot: { $0 == hops.count }, parent: { $0 + 1 }, release: { releases.append($0) })
            XCTAssertEqual(releases, Array(0..<releases.count))
            return result
        }
        let fast: UInt64 = 10_000_000_000
        let limited = read([fast, 480_000_000])
        XCTAssertEqual(limited?.bitsPerSecond, 480_000_000)
        XCTAssertEqual(read([fast])?.bitsPerSecond, fast)
        XCTAssertEqual(limited?.sharesUSBPath(with: .usbLink(rate: fast, devices: [2, 7])), true)
        XCTAssertEqual(limited?.sharesUSBPath(with: .usbLink(rate: fast, devices: [3])), false)
        XCTAssertNil(read([nil, fast]))
        XCTAssertNil(read([fast, nil]))
        XCTAssertNil(read([480_000_001]))
        XCTAssertNil(read([]))
    }

    func testSDModeDoesNotClaimAMeasuredTransferRate() {
        for mode in ["UHS: SDR104", "unknown"] {
            let info = DriveConnectionRegistryWalk.find(startingAt: 0, isCancelled: { false },
                isUSBDevice: { _ in false }, speed: { _ in nil }, sdMode: { _ in mode },
                parent: { _ in nil }, release: { _ in })
            XCTAssertEqual(info, mode == "unknown" ? nil : .sd(mode: "SDR104"))
            XCTAssertNil(info?.bitsPerSecond)
        }
    }

    func testOnlyUSBHostHighSpeedProducesHint() {
        // IOUSBHost high-speed is 3. Legacy USBDeviceSpeed uses 2; it must
        // not accidentally label low/full-speed or unknown links USB 2.
        for speed in [nil, -1, 0, 1, 2, 3, 4, 5, 6, 7, 100] as [Int?] {
            var released: [Int] = []
            let fact = DriveConnectionRegistryWalk.find(
                startingAt: 0, isCancelled: { false },
                isUSBDevice: { _ in true }, speed: { _ in speed },
                parent: { _ in XCTFail("A device's parent must not supply its speed"); return nil },
                release: { released.append($0) }
            )
            XCTAssertEqual(fact, speed == 3 ? .usb2HighSpeed : nil, "speed \(String(describing: speed))")
            XCTAssertEqual(released, [0])
        }
        XCTAssertEqual(DriveConnectionInfo.usb2HighSpeed.bitsPerSecond, 480_000_000)
    }

    func testNearestDeviceWinsOverInterfaceAndUpstreamHub() {
        for deviceSpeed in [3, 5] {
            var released: [Int] = []
            var speedReads: [Int] = []
            let fact = DriveConnectionRegistryWalk.find(
                startingAt: 0, isCancelled: { false },
                isUSBDevice: { $0 == 2 || $0 == 3 },
                speed: { entry in speedReads.append(entry); return entry == 2 ? deviceSpeed : 3 },
                parent: { $0 + 1 }, release: { released.append($0) }
            )
            XCTAssertEqual(fact, deviceSpeed == 3 ? .usb2HighSpeed : nil)
            XCTAssertEqual(speedReads, [2])
            XCTAssertEqual(released, [0, 1, 2])
        }
    }

    func testUnknownDeviceDoesNotUseHubSpeed() {
        var visited: [Int] = []
        let fact = DriveConnectionRegistryWalk.find(
            startingAt: 0, isCancelled: { false },
            isUSBDevice: { _ in true }, speed: { _ in nil },
            parent: { _ in XCTFail("Missing device speed is unknown"); return nil },
            release: { visited.append($0) }
        )
        XCTAssertNil(fact)
        XCTAssertEqual(visited, [0])
    }

    func testWalkBudgetReleasesEveryAcquiredHandle() {
        var acquired = [0]
        var released: [Int] = []
        let fact = DriveConnectionRegistryWalk.find(
            startingAt: 0, isCancelled: { false },
            isUSBDevice: { _ in false }, speed: { _ in XCTFail("Not USB"); return 3 },
            parent: { entry in acquired.append(entry + 1); return entry + 1 },
            release: { released.append($0) }
        )
        XCTAssertNil(fact)
        XCTAssertEqual(acquired, Array(0..<64))
        XCTAssertEqual(released, acquired)
    }

    func testCancellationReleasesInitialOrJustAcquiredParent() {
        for cancelOnParent in [false, true] {
            var cancelled = !cancelOnParent
            var released: [Int] = []
            let fact = DriveConnectionRegistryWalk.find(
                startingAt: 0, isCancelled: { cancelled },
                isUSBDevice: { $0 == 1 }, speed: { _ in XCTFail("Cancelled"); return 3 },
                parent: { _ in cancelled = true; return 1 }, release: { released.append($0) }
            )
            XCTAssertNil(fact)
            XCTAssertEqual(released, cancelOnParent ? [0, 1] : [0])
        }
    }

    func testCancellationDuringSpeedReadDropsFact() {
        var cancelled = false
        var released: [Int] = []
        let fact = DriveConnectionRegistryWalk.find(
            startingAt: 0, isCancelled: { cancelled },
            isUSBDevice: { _ in true }, speed: { _ in cancelled = true; return 3 },
            parent: { _ in XCTFail("Cancelled"); return nil }, release: { released.append($0) }
        )
        XCTAssertNil(fact)
        XCTAssertEqual(released, [0])
    }

    func testMissingParentAndZeroBudgetReleaseInitialHandle() {
        for limit in [0, 64] {
            var released: [Int] = []
            let fact = DriveConnectionRegistryWalk.find(
                startingAt: 0, limit: limit, isCancelled: { false },
                isUSBDevice: { _ in false }, speed: { _ in nil }, parent: { _ in nil },
                release: { released.append($0) }
            )
            XCTAssertNil(fact)
            XCTAssertEqual(released, [0])
        }
    }
}
