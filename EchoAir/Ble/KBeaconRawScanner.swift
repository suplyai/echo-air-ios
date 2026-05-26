import Foundation
@preconcurrency import CoreBluetooth
@preconcurrency import kbeaconlib2

/// Production BLE scan + connect-routing for KBeacon devices.
///
/// **Why this exists** — `kbeaconlib2`'s built-in scan via
/// `KBeaconsMgr.startScanning()` doesn't reliably surface KBeacon
/// devices on iOS (proven across multiple TestFlight rounds: the SDK's
/// scan delivers zero `onBeaconDiscovered` callbacks even with the
/// permission gate granted and the device advertising at strong RSSI
/// to a `nRF Connect` instance on the same phone). The SDK's
/// `CBCentralManager` is also subject to Apple's
/// `CBCentralManager.connect(_:options:)` contract — the peripheral
/// must have been discovered or retrieved by THIS manager — which
/// silently no-ops cross-manager connect calls. Both problems are
/// resolved by:
///
/// 1. Driving the scan ourselves through a `CBCentralManager` we own.
///    We deliver every discovered peripheral to a strict System-packet
///    MAC matcher and surface `(peripheral, advertisementData, rssi)`
///    triples for the connect path to consume.
/// 2. Swapping `KBeaconsMgr.sharedBeaconManager.cbBeaconMgr` to our
///    own central. From then on, when `KBeacon.connectEnhanced` calls
///    `cbCentral.connect(...)`, it runs through the same `CBCentralManager`
///    that scanned the peripheral — Apple's contract is satisfied,
///    iOS dispatches `didConnect` to our delegate, we forward to the
///    SDK's `KBeaconsMgr` so its state machine, auth handshake, and
///    sensor reads proceed normally.
///
/// `cbBeaconMgr` is `@objc public var` on `KBeaconsMgr` and settable
/// — the swap is one assignment. The original SDK-owned central becomes
/// orphaned and is released when `KBeaconsMgr` drops its strong ref.
///
/// **Lifecycle:** instance-owned by `CollectionViewModel`. `start()`
/// is called once after the permission gate resolves; `stop()` is
/// called from the Collection view's `onDisappear`. Pending
/// `findPeripheral` awaiters are failed cleanly with
/// `FindError.scannerStopped` if the view dismisses mid-collection.
///
/// Threading: `@MainActor`. `CBCentralManagerDelegate` methods are
/// `nonisolated` (iOS calls them on the central's queue; we passed
/// `nil` so that's main) and hop to MainActor via `Task` for state
/// mutations, with `@unchecked Sendable` shims for the non-Sendable
/// SDK / CB types — same pattern used throughout the BLE layer.
@MainActor
final class KBeaconRawScanner: NSObject {

    // MARK: - Public types

    /// The result of `findPeripheral(matching:timeoutSec:)`. Carries
    /// the `CBPeripheral` plus the advertisement state captured when
    /// the match fired, so `KBeaconScanner.discover` can feed both to
    /// `KBeacon.attach2Device` and `KBeacon.parseAdvPacket` — the
    /// same init sequence the SDK's own `didDiscover` runs internally
    /// on a successful parse.
    ///
    /// `@unchecked Sendable`: held on `MainActor`; never crosses
    /// actor boundaries beyond the continuation resume that produced
    /// it (same actor, same MainActor caller).
    struct MatchedPeripheral: @unchecked Sendable {
        let peripheral: CBPeripheral
        let advertisementData: [String: Any]
        let rssi: Int
    }

    enum FindError: Error, CustomStringConvertible {
        case timeout(target: String, seconds: Int)
        case scannerStopped(reason: String)

        var description: String {
            switch self {
            case .timeout(let target, let seconds):
                return "no peripheral with System-packet MAC \(target) within \(seconds)s"
            case .scannerStopped(let reason):
                return "scanner stopped before a match was found: \(reason)"
            }
        }
    }

    // MARK: - Public API

    /// Start the scan. Idempotent. Creates the owned
    /// `CBCentralManager` on first call, swaps
    /// `KBeaconsMgr.sharedBeaconManager.cbBeaconMgr` to point at it,
    /// and begins `scanForPeripherals(withServices: nil)` with
    /// `allowDuplicates: true` once the radio is `.poweredOn`. Permission
    /// is assumed to have already been granted (the orchestrator
    /// awaits `BluetoothPermissionGate.shared.waitForReady()` first).
    func start() {
        // Touch the SDK shared manager so its lazy `init()` runs and
        // the original `cbBeaconMgr` is constructed before we
        // overwrite it. Side-effect order matters: if we set
        // `cbBeaconMgr = ourCB` BEFORE the SDK ever lazy-allocated
        // its own, KBeaconsMgr's init might create one anyway and
        // race with our assignment.
        _ = KBeaconsMgr.sharedBeaconManager

        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
        }

        // Hand our CB to the SDK so its connect path uses it. See
        // file-level docstring for why.
        if let ourCB = central {
            KBeaconsMgr.sharedBeaconManager.cbBeaconMgr = ourCB
        }

        if let central, central.state == .poweredOn {
            beginScan(on: central)
        }
    }

    /// Stop the scan. Fails any in-flight `findPeripheral` awaiters
    /// with `.scannerStopped` so callers awaiting them unblock
    /// cleanly when the Collection view disappears mid-collection.
    func stop() {
        central?.stopScan()

        let inflight = pendingMatches
        pendingMatches.removeAll()
        for pending in inflight {
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: FindError.scannerStopped(reason: "view dismissed"))
        }
    }

    /// Await a peripheral whose advertisement carries a KBeacon
    /// System-packet MAC matching `targetMac`. Throws
    /// `.timeout` after `timeoutSec` seconds.
    ///
    /// Match is strict: the advertisement's `kCBAdvDataServiceData`
    /// must contain the Eddystone service (`FEAA`) with byte 0 ==
    /// `0x22` and bytes 3-8 == the target MAC. Same algorithm
    /// `KBAdvPacketSystem.parseAdvPacket` runs internally. MAC
    /// normalisation (`normalizeMac(_:)`) strips colons + hyphens and
    /// uppercases on both sides so format mismatch can't silently
    /// fail the comparison.
    ///
    /// Fast path: returns synchronously if a matching peripheral has
    /// already been cached. Slow path: registers an awaiter that
    /// resolves on the next matching `didDiscover` or fires the
    /// timeout error.
    func findPeripheral(
        matching targetMac: String,
        timeoutSec: TimeInterval
    ) async throws -> MatchedPeripheral {
        let target = Self.normalizeMac(targetMac)

        if let cached = findCachedMatch(targetMacNormalized: target) {
            return cached
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<MatchedPeripheral, Error>) in
            let pending = PendingMatch(targetMacNormalized: target, continuation: cont)
            pendingMatches.append(pending)
            pending.timeoutTask = Task { @MainActor [weak self, weak pending] in
                let nanos = UInt64(timeoutSec * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard let self, let pending else { return }
                guard let idx = self.pendingMatches.firstIndex(where: { $0 === pending }) else {
                    return    // already resolved by a discovery match
                }
                self.pendingMatches.remove(at: idx)
                pending.continuation.resume(throwing: FindError.timeout(
                    target: target,
                    seconds: Int(timeoutSec)
                ))
            }
        }
    }

    /// Canonical MAC form for comparison: strip every colon and
    /// hyphen, uppercase the rest. Collapses every observed-in-the-
    /// wild MAC notation onto one comparable form. Backend currently
    /// sends MACs without colons (`"BC57291CD6AC"`); SDK's
    /// `KBAdvPacketSystem.parseAdvPacket` emits colon-separated
    /// (`"BC:57:29:1C:D6:AC"`). Both sides normalise before equality.
    static func normalizeMac(_ mac: String) -> String {
        mac.replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .uppercased()
    }

    // MARK: - Private state

    private var central: CBCentralManager?
    private var peripherals: [String: PeripheralCacheEntry] = [:]
    private var pendingMatches: [PendingMatch] = []

    private struct PeripheralCacheEntry {
        let peripheral: CBPeripheral
        var advertisementData: [String: Any]
        var rssi: Int
    }

    private final class PendingMatch {
        let targetMacNormalized: String
        let continuation: CheckedContinuation<MatchedPeripheral, Error>
        var timeoutTask: Task<Void, Never>?

        init(targetMacNormalized: String,
             continuation: CheckedContinuation<MatchedPeripheral, Error>) {
            self.targetMacNormalized = targetMacNormalized
            self.continuation = continuation
        }
    }

    // MARK: - Scan internals

    private func beginScan(on central: CBCentralManager) {
        // `allowDuplicates: true` so RSSI keeps refreshing — also
        // needed because devices broadcast different slots
        // (Eddystone-UID vs System packet) in alternation, and we
        // need to catch the System-packet advertisement specifically
        // to extract the MAC. Without duplicate delivery iOS may
        // suppress later slots after the first.
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func ingest(
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: Int
    ) {
        let identifier = peripheral.identifier.uuidString

        // Keep both the peripheral and the most-recent advertisement
        // so we can hand both to the SDK via `attach2Device` +
        // `parseAdvPacket` once the production scanner asks for a
        // matching peripheral.
        peripherals[identifier] = PeripheralCacheEntry(
            peripheral: peripheral,
            advertisementData: advertisementData,
            rssi: rssi
        )

        // If this advertisement carries a System packet with a MAC,
        // fire any awaiters whose target matches.
        if let systemMac = Self.parseSystemMac(fromAdvertisement: advertisementData) {
            dispatchAwaiters(forSystemMac: systemMac, peripheralIdentifier: identifier)
        }
    }

    private func findCachedMatch(targetMacNormalized target: String) -> MatchedPeripheral? {
        for entry in peripherals.values {
            guard let mac = Self.parseSystemMac(fromAdvertisement: entry.advertisementData) else {
                continue
            }
            if Self.normalizeMac(mac) == target {
                return MatchedPeripheral(
                    peripheral: entry.peripheral,
                    advertisementData: entry.advertisementData,
                    rssi: entry.rssi
                )
            }
        }
        return nil
    }

    private func dispatchAwaiters(forSystemMac mac: String, peripheralIdentifier: String) {
        let normalized = Self.normalizeMac(mac)
        guard let entry = peripherals[peripheralIdentifier] else { return }
        let matched = MatchedPeripheral(
            peripheral: entry.peripheral,
            advertisementData: entry.advertisementData,
            rssi: entry.rssi
        )
        let snapshot = pendingMatches
        for pending in snapshot where pending.targetMacNormalized == normalized {
            if let idx = pendingMatches.firstIndex(where: { $0 === pending }) {
                pendingMatches.remove(at: idx)
            }
            pending.timeoutTask?.cancel()
            pending.continuation.resume(returning: matched)
        }
    }

    /// Strict System-packet parser. Same algorithm
    /// `KBAdvPacketSystem.parseAdvPacket` runs on the SDK side:
    ///   • Eddystone service (`FEAA`) data present
    ///   • Length ≥ `KBAdvPacketSystem.MIN_ADV_PACKET_LEN` (11)
    ///   • Byte 0 == 0x22 (System packet via Eddystone framing)
    ///   • MAC at bytes 3-8, formatted `"%02X:..."` uppercase
    private static func parseSystemMac(fromAdvertisement advData: [String: Any]) -> String? {
        guard let svc = advData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] else {
            return nil
        }
        let eddystoneUUID = CBUUID(string: "FEAA")
        guard let data = svc[eddystoneUUID], data.count >= 11, data[0] == 0x22 else {
            return nil
        }
        return String(format: "%02X:%02X:%02X:%02X:%02X:%02X",
                      data[3], data[4], data[5], data[6], data[7], data[8])
    }
}

// MARK: - CBCentralManagerDelegate

extension KBeaconRawScanner: CBCentralManagerDelegate {

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let stateRaw = central.state.rawValue
        struct CentralShim: @unchecked Sendable {
            let central: CBCentralManager
        }
        let shim = CentralShim(central: central)
        Task { @MainActor in
            guard let cb = CBManagerState(rawValue: stateRaw) else { return }
            if cb == .poweredOn {
                self.beginScan(on: shim.central)
            }
            // Other states (.poweredOff, .unauthorized, etc.) leave
            // the scan inactive; the orchestrator surfaces the
            // resulting absence of discoveries as `.discoveryTimeout`
            // after the per-attempt 25s ceiling.
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssi = RSSI.intValue
        struct DiscoveryShim: @unchecked Sendable {
            let peripheral: CBPeripheral
            let dict: [String: Any]
        }
        let shim = DiscoveryShim(peripheral: peripheral, dict: advertisementData)
        Task { @MainActor in
            self.ingest(
                peripheral: shim.peripheral,
                advertisementData: shim.dict,
                rssi: rssi
            )
        }
    }

    // MARK: Connect event forwarding to KBeaconsMgr
    //
    // After `start()` swapped `KBeaconsMgr.cbBeaconMgr` to our
    // central, iOS dispatches these `CBCentralManagerDelegate`
    // callbacks to us (our central's delegate) rather than to
    // `KBeaconsMgr` (whose own original central is orphaned).
    // Forward them so the SDK's state machine advances normally.
    //
    // `KBeaconsMgr.didConnect` looks up the KBeacon in `beacons[uuid]`
    // (populated by `KBeaconScanner.discover`) and calls
    // `handleCentralBLEEvent` on it, which kicks off service
    // discovery → characteristic discovery → KBAuthHandler password
    // handshake → `onConnStateChange(.Connected)`.
    //
    // Shim pattern same as `didDiscover` above: CBPeripheral and
    // CBCentralManager aren't Sendable; capture in an
    // `@unchecked Sendable` struct before the actor hop. SDK's
    // `didDisconnect` ignores its `error:` parameter; we pass `nil`
    // rather than try to ferry a non-Sendable `Error` across.

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didConnect peripheral: CBPeripheral
    ) {
        struct ConnectShim: @unchecked Sendable {
            let central: CBCentralManager
            let peripheral: CBPeripheral
        }
        let shim = ConnectShim(central: central, peripheral: peripheral)
        Task { @MainActor in
            KBeaconsMgr.sharedBeaconManager.centralManager(
                shim.central,
                didConnect: shim.peripheral
            )
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        struct DisconnectShim: @unchecked Sendable {
            let central: CBCentralManager
            let peripheral: CBPeripheral
        }
        let shim = DisconnectShim(central: central, peripheral: peripheral)
        Task { @MainActor in
            KBeaconsMgr.sharedBeaconManager.centralManager(
                shim.central,
                didDisconnectPeripheral: shim.peripheral,
                error: nil    // SDK's handler ignores this param
            )
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        // The SDK doesn't implement `didFailToConnect` — the
        // `KBeacon`'s own `connectingTimer` (firing correctly on
        // `RunLoop.main` per `KBeaconBridge`'s `@MainActor`
        // isolation) surfaces the failure via `closeBeacon` →
        // `onConnStateChange(.Disconnecting, .ConnTimeout)` at the
        // 20s mark.
    }
}
