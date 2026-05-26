import Foundation
@preconcurrency import kbeaconlib2
@preconcurrency import CoreBluetooth

/// Production peripheral discovery → KBeacon handoff.
///
/// Composed of three steps:
///
/// 1. `KBeaconRawScanner.findPeripheral(matching:timeoutSec:)` — our
///    own `CBCentralManager`-driven scan with strict System-packet
///    MAC matching. The kbeaconlib2 SDK's built-in scan doesn't
///    reliably surface KBeacon devices on iOS (proven across multiple
///    TestFlight rounds), so we run the scan ourselves and hand the
///    SDK a peripheral + advertisement bytes to work with.
///
/// 2. KBeacon construction with the matched peripheral attached. We
///    call `attach2Device` and `parseAdvPacket` in the same order the
///    SDK's `KBeaconsMgr.didDiscover` would have, so the KBeacon ends
///    up in the same internal state the SDK's connect / read code
///    expects.
///
/// 3. Registration in `KBeaconsMgr.beacons[uuid]` so the SDK's
///    `centralManager(_:didConnect:)` (which `KBeaconRawScanner`
///    forwards from our central's delegate) can look up our KBeacon
///    and advance its state machine.
///
/// The returned `KBeacon` is ready for `KBeaconBridge.connect` —
/// the SDK's connect path then runs through our central (per the
/// `cbBeaconMgr` swap in `KBeaconRawScanner.start()`), satisfying
/// Apple's `CBCentralManager.connect(_:options:)` "must be discovered
/// or retrieved by THIS manager" contract.
@MainActor
final class KBeaconScanner: NSObject {

    enum ScannerError: Error, CustomStringConvertible {
        case discoveryTimeout(seconds: Int)
        case bleStateChangedMidScan(state: String)

        var description: String {
            switch self {
            case .discoveryTimeout(let s):
                return "target device not discovered within \(s)s"
            case .bleStateChangedMidScan(let s):
                return "BLE state changed mid-scan: \(s)"
            }
        }
    }

    /// Per-attempt scan ceiling. `CollectionViewModel`'s `.missing`
    /// display message sources from this constant so the user-facing
    /// "not detected within Ns" text can't drift if this is retuned.
    static let defaultTimeoutSec: TimeInterval = 25

    private let rawScanner: KBeaconRawScanner

    init(rawScanner: KBeaconRawScanner) {
        self.rawScanner = rawScanner
        super.init()
    }

    /// Scan until a peripheral with `mac` is discovered (matched by
    /// strict System-packet parse), then construct + return a
    /// `KBeacon` attached to that peripheral. Throws
    /// `.discoveryTimeout` if no match within `timeoutSec`.
    ///
    /// Caller owns the returned `KBeacon` — disconnect via
    /// `beacon.disconnect()` when finished. The KBeacon is also
    /// registered in `KBeaconsMgr.sharedBeaconManager.beacons` for
    /// the SDK's connect-path delegate lookup.
    func discover(
        mac: String,
        timeoutSec: TimeInterval = KBeaconScanner.defaultTimeoutSec
    ) async throws -> KBeacon {
        let matched: KBeaconRawScanner.MatchedPeripheral
        do {
            matched = try await rawScanner.findPeripheral(
                matching: mac,
                timeoutSec: timeoutSec
            )
        } catch KBeaconRawScanner.FindError.timeout {
            throw ScannerError.discoveryTimeout(seconds: Int(timeoutSec))
        } catch KBeaconRawScanner.FindError.scannerStopped(let reason) {
            throw ScannerError.bleStateChangedMidScan(state: reason)
        }

        // Replay the SDK's own `didDiscover` init sequence on a fresh
        // KBeacon: `attach2Device` sets the peripheral as the
        // KBeacon's delegate and stores the manager reference;
        // `parseAdvPacket` populates name + rssi + the internal
        // mAdvPacketMgr's per-advType packets (including the System
        // packet whose `macAddress` is what `KBeacon.mac` returns via
        // its first fallback path).
        let beacon = KBeacon()
        beacon.attach2Device(
            peripheral: matched.peripheral,
            beaconMgr: KBeaconsMgr.sharedBeaconManager
        )
        let rssiInt8 = Int8(clamping: matched.rssi)
        _ = beacon.parseAdvPacket(
            advData: matched.advertisementData,
            rssi: rssiInt8,
            uuid: matched.peripheral.identifier.uuidString
        )

        // Register so `KBeaconsMgr.centralManager(_:didConnect:)` —
        // forwarded from our central's delegate by
        // `KBeaconRawScanner` — can look the KBeacon up by uuid and
        // call `handleCentralBLEEvent` on it. `@objc public var
        // beacons` is a mutable dict on KBeaconsMgr.
        let uuidString = matched.peripheral.identifier.uuidString
        if KBeaconsMgr.sharedBeaconManager.beacons[uuidString] == nil {
            KBeaconsMgr.sharedBeaconManager.beacons[uuidString] = beacon
        }

        return beacon
    }
}
