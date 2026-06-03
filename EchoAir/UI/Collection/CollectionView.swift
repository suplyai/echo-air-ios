import SwiftUI

/// Phase 5 collection screen. Drives one `CollectionViewModel` against
/// the resolved shipment: serial per-device scan → connect → read →
/// upload, with up to 3 attempts per device. UX prioritises visible
/// liveness during long phases (especially `reading`, which can run
/// 30 s – 2 min per device on longer voyages): a stepped or
/// continuous header progress bar plus per-device rows with
/// state-specific leading indicators, animated where motion helps
/// (pulse for searching, circular spinner for connecting, an
/// indeterminate horizontal bar for reading, fade for uploading).
///
/// What this screen DOESN'T do yet (deferred to Phase 6 / later):
/// • Per-unit MPS grouping per handoff §3.5 — every device renders in
///   one flat list. The DTO carries `units`; revisit when MPS lands.
/// • Proximity hint L1/L2/L3 escalation per §3.9.
/// • Reactive BT / Location gates per §3.8 — only the BT power-on
///   pre-check inside `KBeaconScanner.discover` is wired today; if
///   the radio toggles off mid-collection, only the in-flight scan
///   fails.
/// • Stale-session / finalize logic per §3.7.
/// • Offline upload queue — `failed` status with an upload error
///   means that device's data is lost and must be re-collected.
struct CollectionView: View {
    @StateObject private var vm: CollectionViewModel
    let onFinish: () -> Void

    init(shipment: ShipmentDto, onFinish: @escaping () -> Void) {
        _vm = StateObject(wrappedValue: CollectionViewModel(shipment: shipment))
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(vm.devices.enumerated()), id: \.element.id) { index, state in
                        DeviceRow(
                            state: state,
                            ordinal: index + 1,
                            total: vm.devices.count,
                            isActive: activeDeviceIndex == index
                        )
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .animation(.easeInOut(duration: 0.2), value: vm.devices.map { $0.status })
            }

            // Footer is only the finish CTA on `.finished`. During
            // `.running` the per-device rows + header progress
            // already communicate liveness; no rolling "Collecting…"
            // strip needed.
            if case .finished = vm.phase {
                Divider()
                FinishButton(
                    allCollected: vm.devices.allSatisfy { $0.status == .collected },
                    onTap: onFinish
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
        }
        .navigationTitle("collection_title_fallback")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await vm.start()
        }
        .onDisappear {
            // Stop the BLE scan when leaving the screen so the radio
            // isn't left scanning in the background after the user
            // is done. Any in-flight `findPeripheral` awaiters are
            // failed; the orchestrator surfaces them as `.failed` on
            // the affected device row, but the view's gone by then.
            vm.stopScanner()
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(commodityTitle)
                .font(.title3)
                .fontWeight(.semibold)
            progressBar
            if !progressCaption.isEmpty {
                Text(progressCaption)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
                    .id(progressCaption)    // re-fade when caption text changes
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.25), value: progressCaption)
    }

    private var commodityTitle: String {
        vm.shipment.commodityName
            ?? vm.shipment.cargoProfile?.name
            ?? String(localized: "confirm_fallback_commodity")
    }

    @ViewBuilder
    private var progressBar: some View {
        // ≤ 8 devices: discrete per-device segments (one capsule per
        // device). > 8 devices: a single continuous bar — segments
        // get too narrow to be readable. Threshold per UX approval.
        if vm.devices.count <= 8 {
            SteppedProgressBar(states: vm.devices.map { $0.status })
        } else {
            ContinuousProgressBar(
                collected: vm.devices.filter { $0.status == .collected }.count,
                total: vm.devices.count
            )
        }
    }

    /// Header caption logic per UX approval point 6: during the run
    /// the caption focuses on the active device only (no mid-run
    /// failure count); end-of-run summarises partial success via
    /// `collection_collecting_n_of_m`.
    private var progressCaption: String {
        switch vm.phase {
        case .idle, .running:
            if let activeIdx = activeDeviceIndex {
                return String(
                    format: String(localized: "collection_progress_n_of_m_active"),
                    activeIdx + 1,
                    vm.devices.count
                )
            }
            // Brief gap between gate resolving and first device
            // entering `.searching`. Suppress the caption rather
            // than show a transient "Starting…" string that would
            // flash for a fraction of a second.
            return ""
        case .finished:
            let collected = vm.devices.filter { $0.status == .collected }.count
            if collected == vm.devices.count {
                return String(
                    format: String(localized: "collection_progress_complete"),
                    vm.devices.count
                )
            }
            return String(
                format: String(localized: "collection_collecting_n_of_m"),
                collected,
                vm.devices.count
            )
        }
    }

    /// Index of the device currently being processed by the
    /// orchestrator's serial loop. Used for the active-row border
    /// and the header's "Collecting device N of M" caption.
    private var activeDeviceIndex: Int? {
        vm.devices.firstIndex { state in
            switch state.status {
            case .searching, .connecting, .reading, .uploading:
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - Finish CTA

private struct FinishButton: View {
    let allCollected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(allCollected ? "collection_finish" : "collection_close_partial")
                .font(.body)
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
    }
}

// MARK: - Progress bars

/// One-capsule-per-device segmented bar. Shows which devices have
/// collected (filled accent), which is active (half-tint accent),
/// which terminated in `.missing` / `.failed` (muted fill), and
/// which are still queued (very light fill). Accessibility label
/// summarises numerically — VoiceOver users hear "N of M collected".
private struct SteppedProgressBar: View {
    let states: [DeviceCollectionState.Status]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, status in
                Capsule()
                    .fill(fillColor(for: status))
                    .frame(height: 6)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
    }

    private func fillColor(for status: DeviceCollectionState.Status) -> Color {
        switch status {
        case .collected:
            return .accentColor
        case .searching, .connecting, .reading, .uploading:
            return .accentColor.opacity(0.45)
        case .missing, .failed:
            return Color(.tertiarySystemFill)
        case .idle:
            return Color(.systemFill).opacity(0.4)
        }
    }

    private var accessibilityLabel: String {
        let collected = states.filter { $0 == .collected }.count
        return String(
            format: String(localized: "collection_collecting_n_of_m"),
            collected,
            states.count
        )
    }
}

/// Single continuous bar for shipments with more than 8 devices,
/// where per-device capsules would be too narrow to be useful. The
/// active and per-failure states aren't visualised here; the user
/// reads progress from the header caption ("Collecting device N of M")
/// and the device list below.
private struct ContinuousProgressBar: View {
    let collected: Int
    let total: Int

    var body: some View {
        ProgressView(value: Double(collected), total: Double(max(total, 1)))
            .progressViewStyle(.linear)
            .tint(.accentColor)
            .accessibilityLabel(
                String(format: String(localized: "collection_collecting_n_of_m"), collected, total)
            )
    }
}

// MARK: - DeviceRow

/// One row per device on the shipment. Three-zone layout: a leading
/// state indicator (different shape per state, animated for active
/// states to communicate liveness), a middle text column with the
/// device id and an active-state sub-line, and a trailing badge or
/// ordinal.
///
/// Visual signals are layered for accessibility — no state is
/// conveyed by colour alone. The leading indicator shape changes
/// per state (Circle / pulse / spinner / thermometer / up-arrow /
/// checkmark / question-mark / triangle), the sub-line text describes
/// the state in words, and an accessibility label combines both for
/// VoiceOver.
///
/// Non-interactive surface — no tap handlers wrapping the row. The
/// Collection screen is a status display during the run; a future
/// retry-on-tap or details-on-tap interaction would go here, but
/// only when `vm.phase == .finished` per UX approval point 5.
private struct DeviceRow: View {
    let state: DeviceCollectionState
    let ordinal: Int
    let total: Int
    let isActive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            leadingIndicator
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(String(
                    format: String(localized: "collection_row_device_id"),
                    state.device.deviceId
                ))
                .font(.subheadline)
                .fontWeight(.medium)

                if let subline = sublineText {
                    Text(subline)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .transition(.opacity)
                }

                // The bottom-edge animated bar lives inside the row's
                // VStack so the row's height grows during `.reading`
                // (the long phase) rather than the bar floating over
                // the sub-line. Suppressed under reduce-motion — the
                // sub-line text alone conveys the state.
                if state.status == .reading && !reduceMotion {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            // 2 pt accent left-edge bar marks the device currently
            // being worked on. Inset vertically so the bar doesn't
            // ride into the rounded corners.
            if isActive {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .padding(.vertical, 6)
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch state.status {
        case .idle:       IdleIndicator()
        case .searching:  SearchingIndicator()
        case .connecting: ConnectingIndicator()
        case .reading:    ReadingIndicator()
        case .uploading:  UploadingIndicator()
        case .collected:  CollectedIndicator()
        case .missing:    MissingIndicator()
        case .failed:     FailedIndicator()
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch state.status {
        case .collected:
            Image(systemName: "checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
        case .failed where state.attempt < 3:
            // Mid-retry — the orchestrator will pause 500 ms then
            // try again. Surface the attempt count so the user
            // understands "this is being retried" rather than
            // "this has given up". 3 is hardcoded to match the
            // orchestrator's `maxAttempts` constant.
            Text(String(
                format: String(localized: "collection_row_retry_active"),
                state.attempt,
                3
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
        case .missing, .failed:
            EmptyView()
        case .idle, .searching, .connecting, .reading, .uploading:
            // Ordinal — small, secondary; gives the user
            // positional context within the shipment without
            // needing to count rows above.
            Text(String(format: "%lld / %lld", ordinal, total))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    /// Optional second line under the device id. Active states show
    /// a "currently doing X…" string; `.missing` shows the localised
    /// "Not detected" label; `.failed` shows the raw error from the
    /// bridge / scanner (technical, but the only useful surface when
    /// something goes wrong). `.idle` and `.collected` have no
    /// sub-line — the row stays compact.
    private var sublineText: String? {
        switch state.status {
        case .searching:  return String(localized: "collection_state_searching_active")
        case .connecting: return String(localized: "collection_state_connecting_active")
        case .reading:    return String(localized: "collection_state_reading_active")
        case .uploading:  return String(localized: "collection_state_uploading_active")
        case .missing:    return String(localized: "collection_state_missing_active")
        case .failed:     return state.lastError
        case .idle, .collected: return nil
        }
    }

    private var rowBackground: Color {
        switch state.status {
        case .collected:
            // Subtle green tint per UX approval point Q2 — semantic
            // "good, done, all-clear" signal that matters for a
            // forensic-monitoring product. Keep low alpha so the
            // row doesn't shout.
            return Color(uiColor: .systemGreen).opacity(0.10)
        default:
            return Color(.secondarySystemBackground)
        }
    }

    /// Composite accessibility label that VoiceOver reads out for
    /// the whole row in place of each child element's individual
    /// label (we set `accessibilityElement(children: .combine)`).
    /// Uses the existing `collection_state_*` keys (the older pill
    /// labels) so VoiceOver output stays consistent with whatever a
    /// blind user would have heard before the visual redesign.
    private var accessibilityLabel: String {
        let device = String(
            format: String(localized: "collection_row_device_id"),
            state.device.deviceId
        )
        let stateLabel: String
        switch state.status {
        case .idle, .searching:
            stateLabel = String(localized: "collection_state_searching")
        case .connecting:
            stateLabel = String(localized: "collection_state_connecting")
        case .reading, .uploading:
            stateLabel = String(localized: "collection_state_syncing")
        case .collected:
            stateLabel = String(localized: "collection_state_collected")
        case .missing:
            stateLabel = String(localized: "collection_state_missing")
        case .failed:
            stateLabel = String(localized: "collection_state_error")
        }
        return "\(device), \(stateLabel)"
    }
}

// MARK: - Per-state leading indicators

/// Hollow ring — queued, nothing happening yet.
private struct IdleIndicator: View {
    var body: some View {
        Circle()
            .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1.5)
            .frame(width: 14, height: 14)
    }
}

/// SF Symbol antenna icon with a single concentric pulse ring
/// scaling outward. Reduce-motion: just the icon, no ring.
private struct SearchingIndicator: View {
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .stroke(Color.accentColor, lineWidth: 1.5)
                    .scaleEffect(pulse ? 1.15 : 0.55)
                    .opacity(pulse ? 0 : 0.7)
            }
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 13))
                .foregroundStyle(.tint)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) {
                pulse = true
            }
        }
    }
}

/// Standard iOS small circular ProgressView. Connecting is a brief
/// (~1-2 s) phase; the spinner communicates "in progress" without
/// elaborate motion design.
private struct ConnectingIndicator: View {
    var body: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .controlSize(.small)
            .tint(.accentColor)
    }
}

/// Static thermometer icon. The motion signal for reading lives in
/// the indeterminate progress bar inside the row's VStack — see
/// `DeviceRow.body`. Putting both there and here would be too much
/// motion for the row's small footprint.
private struct ReadingIndicator: View {
    var body: some View {
        Image(systemName: "thermometer.medium")
            .font(.system(size: 18))
            .foregroundStyle(.tint)
    }
}

/// Up-arrow with a slow translating + fading auto-reverse loop —
/// reads as "moving up into the cloud". Uploading is brief
/// (typically < 2 s) so a soft pulse is enough.
private struct UploadingIndicator: View {
    @State private var fly = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "arrow.up.circle.fill")
            .font(.system(size: 18))
            .foregroundStyle(.tint)
            .offset(y: fly ? -3 : 0)
            .opacity(fly ? 0.45 : 1.0)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                    fly = true
                }
            }
    }
}

/// Filled green checkmark circle — the terminal "all done" signal.
/// Shape (filled circle with check) plus green colour plus the row's
/// green background tint plus the trailing checkmark = layered
/// confirmation that this device is done.
private struct CollectedIndicator: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 20))
            .foregroundStyle(.green)
    }
}

/// Outline question-mark — the device wasn't found within the
/// 25 s discovery ceiling.
private struct MissingIndicator: View {
    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: 18))
            .foregroundStyle(.orange)
    }
}

/// Filled triangle — something went wrong on the bridge / connect /
/// upload path. The row's sub-line shows the underlying error.
private struct FailedIndicator: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 18))
            .foregroundStyle(.red)
    }
}
