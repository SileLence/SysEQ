import SwiftUI

struct BandInspectorBar: View {
    @ObservedObject var store: EQStore

    var body: some View {
        Group {
            if let band = store.selectedBand, let index = store.selectedBandIndex {
                inspectorControls(for: band, index: index)
            } else if store.selectedBandIDs.count > 1 {
                multiSelectionBar(for: store.selectedBands)
            } else {
                emptyHintBar
            }
        }
        .frame(height: 54)
        .padding(.horizontal, 16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var emptyHintBar: some View {
        HStack {
            Image(systemName: "hand.tap")
                .foregroundStyle(.secondary)
            Text("Click graph to add • Drag empty space to select multiple • Right-click empty space to deselect • Scroll node for Q / Slope")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button {
                store.addBand(frequencyHz: 1000.0, gainDb: 0.0)
            } label: {
                Label("Add Band", systemImage: "plus")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .disabled(store.configuration.bands.count >= EQConstraints.maxBands)
        }
    }

    private func multiSelectionBar(for bands: [EQBand]) -> some View {
        let anyEnabled = bands.contains(where: \.enabled)

        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color(red: 1.0, green: 0.80, blue: 0.34))
                Text("\(bands.count) bands selected")
                    .font(.caption.weight(.semibold).monospacedDigit())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))

            Button {
                store.setBandsEnabled(!anyEnabled, ids: store.selectedBandIDs)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "power")
                    Text(anyEnabled ? "Bypass Selected" : "Enable Selected")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .quickTooltip(anyEnabled ? "Bypass all selected bands" : "Enable all selected bands")

            Button {
                store.clearSelection()
            } label: {
                Text("Deselect")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .quickTooltip("Clear selection (or right-click empty graph)")

            Spacer(minLength: 0)

            TrashActionButton(
                label: "Delete \(bands.count)",
                tooltip: "Delete all \(bands.count) selected bands"
            ) {
                store.removeSelectedBands()
            }
        }
    }

    private func inspectorControls(for band: EQBand, index: Int) -> some View {
        let color = EQPalette.color(forBandIndex: index)

        return HStack(spacing: 12) {
            // Enable / Bypass band button
            Button {
                store.toggleBandEnabled(id: band.id)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(band.enabled ? color : Color.gray.opacity(0.5))
                        .frame(width: 10, height: 10)
                    Text("#\(index + 1)")
                        .font(.caption.weight(.bold).monospacedDigit())
                    Image(systemName: "power")
                        .font(.caption)
                        .foregroundStyle(band.enabled ? color : .secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .quickTooltip(band.enabled ? "Bypass Band" : "Enable Band")

            // Filter Type
            Picker("Type", selection: Binding(
                get: { band.type },
                set: { newType in
                    store.updateBand(band.withFilterType(newType))
                }
            )) {
                ForEach(EQFilterType.allCases) { type in
                    Text(type.displayName).tag(type)
                }
            }
            .labelsHidden()
            .frame(width: 112)

            // Slope (when supported)
            if band.type.supportsSlope {
                Picker("Slope", selection: bandBinding(band, keyPath: \.slope)) {
                    ForEach(EQSlope.allCases) { slope in
                        Text(slope.displayName).tag(slope)
                    }
                }
                .labelsHidden()
                .frame(width: 96)
            }

            // Channel Mode
            Picker("Channel", selection: bandBinding(band, keyPath: \.channelMode)) {
                ForEach(EQChannelMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .labelsHidden()
            .frame(width: 78)

            Divider()
                .frame(height: 26)

            // Frequency Precision Field
            PrecisionNumericControl(
                title: "FREQ",
                value: band.frequencyHz,
                range: EQConstraints.minFrequencyHz...EQConstraints.maxFrequencyHz,
                step: 0.1,
                scrollStep: 1.0,
                stepTransform: Self.stepFrequency,
                formatter: EQPalette.formatFrequency,
                parser: EQPalette.parseFrequencyInput
            ) { newFreq in
                var updated = band
                updated.frequencyHz = newFreq
                store.updateBand(updated)
            }

            // Gain Precision Field (0.1 dB buttons, 1.0 dB scroll)
            if band.type.supportsGain {
                PrecisionNumericControl(
                    title: "GAIN",
                    value: band.gainDb,
                    range: EQConstraints.minGainDb...EQConstraints.maxGainDb,
                    step: 0.1,
                    scrollStep: 1.0,
                    formatter: EQPalette.formatGain,
                    parser: EQPalette.parseDecibelInput
                ) { newGain in
                    var updated = band
                    updated.gainDb = EQCoordinateSpace.roundToTenth(newGain)
                    store.updateBand(updated)
                }
            } else if band.type.isPassFilter {
                let minResDb = EQCoordinateSpace.roundToTenth(EQBand.passResonanceDb(for: EQConstraints.minQ))
                let maxResDb = EQCoordinateSpace.roundToTenth(EQBand.passResonanceDb(for: EQConstraints.maxQ))
                PrecisionNumericControl(
                    title: "GAIN",
                    value: band.supportsQ ? EQCoordinateSpace.roundToTenth(band.passResonanceDb) : 0.0,
                    range: minResDb...maxResDb,
                    step: 0.1,
                    scrollStep: 1.0,
                    formatter: EQPalette.formatGain,
                    parser: EQPalette.parseDecibelInput,
                    isDisabled: !band.supportsQ
                ) { newResonanceDb in
                    var updated = band
                    updated.q = EQBand.passQ(forResonanceDb: EQCoordinateSpace.roundToTenth(newResonanceDb))
                    store.updateBand(updated)
                }
            }

            // Q Precision Field (greyed out on 6 dB/oct 1st-order High/Low Pass, preserving last Q)
            PrecisionNumericControl(
                title: "Q",
                value: band.q,
                range: EQConstraints.minQ...EQConstraints.maxQ,
                step: 0.1,
                scrollStep: 0.1,
                stepTransform: Self.stepQ,
                formatter: EQPalette.formatQ,
                parser: EQPalette.parseDecibelInput,
                isDisabled: !band.supportsQ
            ) { newQ in
                var updated = band
                updated.q = newQ
                store.updateBand(updated)
            }

            Spacer(minLength: 0)

            TrashActionButton(label: nil, tooltip: "Delete Band") {
                store.removeBand(id: band.id)
            }
        }
    }

    private func bandBinding<Value>(
        _ band: EQBand,
        keyPath: WritableKeyPath<EQBand, Value>
    ) -> Binding<Value> {
        Binding(
            get: { band[keyPath: keyPath] },
            set: { newValue in
                var updated = band
                updated[keyPath: keyPath] = newValue
                store.updateBand(updated)
            }
        )
    }

    /// Symmetric direction-aware frequency stepping across the 1 kHz boundary.
    private static func stepFrequency(_ current: Double, direction: Int, isScroll: Bool) -> Double {
        let count = abs(direction)
        let sign = direction > 0 ? 1.0 : -1.0
        var v = current
        for _ in 0..<count {
            let useHighStep = sign > 0 ? (v >= 1000.0 - 1e-6) : (v > 1000.0 + 1e-6)
            let unit = useHighStep ? 10.0 : (isScroll ? 1.0 : 0.1)
            let next = v + sign * unit
            // Snap cleanly onto the 1000 Hz boundary when crossing from above.
            if sign < 0 && v > 1000.0 && next < 1000.0 {
                v = 1000.0
            } else {
                v = (next * 10.0).rounded() / 10.0
            }
        }
        return v
    }

    /// Symmetric direction-aware Q stepping so scrolling down from 1.0 steps to 0.9 instead of jumping to 0.025.
    private static func stepQ(_ current: Double, direction: Int, isScroll: Bool) -> Double {
        let count = abs(direction)
        let sign = direction > 0 ? 1.0 : -1.0
        var v = current
        for _ in 0..<count {
            let unit: Double
            if isScroll {
                let useCoarse = sign > 0 ? (v >= 1.0 - 1e-6) : (v > 1.0 + 1e-6)
                unit = useCoarse ? 1.0 : 0.1
            } else {
                let useFine = sign > 0 ? (v < 0.1 - 1e-6) : (v <= 0.1 + 1e-6)
                unit = useFine ? 0.01 : 0.1
            }
            let next = v + sign * unit
            if isScroll && sign < 0 && v > 1.0 && next < 1.0 {
                v = 1.0
            } else if !isScroll && sign < 0 && v > 0.1 && next < 0.1 {
                v = 0.1
            } else {
                v = (next * 1000.0).rounded() / 1000.0
            }
        }
        return v
    }
}

/// Reusable precision numeric control supporting fine -/+ buttons, hover scroll,
/// click-to-type exact numbers, and automatic edit cancellation on external value changes.
struct PrecisionNumericControl: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let scrollStep: Double
    var stepTransform: ((Double, Int, Bool) -> Double)? = nil
    let formatter: (Double) -> String
    let parser: (String) -> Double?
    var isDisabled: Bool = false
    let onCommit: (Double) -> Void

    @State private var isEditing = false
    @State private var draftText = ""
    @State private var initialDraftText = ""
    @State private var scrollAccumulator = DiscreteScrollAccumulator()
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .fixedSize()

            stepButton(systemName: "minus", direction: -1)

            if isEditing && !isDisabled {
                TextField("", text: $draftText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .frame(width: 72)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 5))
                    .focused($fieldFocused)
                    .onSubmit { commitDraft() }
                    .onExitCommand { cancelEditing() }
                    .onChange(of: fieldFocused) { _, focused in
                        if !focused && isEditing {
                            commitDraft()
                        }
                    }
            } else {
                Text(formatter(value))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .frame(width: 72)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    .onTapGesture {
                        guard !isDisabled else { return }
                        let formatted = Self.formatEditableValue(value)
                        draftText = formatted
                        initialDraftText = formatted
                        isEditing = true
                        DispatchQueue.main.async {
                            fieldFocused = true
                        }
                    }
                    .quickTooltip(isDisabled ? "Not available for 6 dB/oct filter" : "Click to type • Scroll wheel to adjust")
            }

            stepButton(systemName: "plus", direction: 1)
        }
        .fixedSize()
        .opacity(isDisabled ? 0.38 : 1.0)
        .onChange(of: isDisabled) { _, disabled in
            if disabled && isEditing {
                cancelEditing()
            }
        }
        .onChange(of: value) { _, _ in
            // If value changed externally (e.g. node dragged/scrolled on graph), cancel text editing immediately.
            if isEditing {
                cancelEditing()
            }
        }
        .onHoverScroll(onHoverChange: { hovering in
            if !hovering {
                scrollAccumulator.reset()
            }
        }) { event in
            guard !isDisabled else { return }
            let ticks = scrollAccumulator.consume(event)
            guard ticks != 0 else { return }
            if isEditing {
                cancelEditing()
            }
            let nextValue = applyStep(direction: ticks, isScroll: true)
            onCommit(nextValue)
        }
    }

    private func stepButton(systemName: String, direction: Int) -> some View {
        Button {
            guard !isDisabled else { return }
            if isEditing {
                cancelEditing()
            }
            onCommit(applyStep(direction: direction, isScroll: false))
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 18, height: 22)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private func applyStep(direction: Int, isScroll: Bool) -> Double {
        let raw: Double
        if let stepTransform {
            raw = stepTransform(value, direction, isScroll)
        } else {
            let unit = isScroll ? scrollStep : step
            raw = value + Double(direction) * unit
        }
        return raw.clamped(to: range)
    }

    private static func formatEditableValue(_ value: Double) -> String {
        if abs(value - value.rounded()) < 0.0005 {
            return String(format: "%.0f", value)
        }
        let rounded2 = (value * 100.0).rounded() / 100.0
        if abs(value - rounded2) < 0.0005 {
            return String(format: "%.2f", value)
        }
        return String(format: "%.3f", value)
    }

    private func cancelEditing() {
        isEditing = false
        fieldFocused = false
    }

    private func commitDraft() {
        let textToParse = draftText
        let unchanged = (textToParse == initialDraftText)
        cancelEditing()
        guard !unchanged else { return }
        if let parsed = parser(textToParse) {
            onCommit(parsed.clamped(to: range))
        }
    }
}

private struct TrashActionButton: View {
    let label: String?
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    private let coralRed = Color(red: 0.94, green: 0.38, blue: 0.40)

    var body: some View {
        Button(role: .destructive, action: action) {
            HStack(spacing: 5) {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                if let label {
                    Text(label)
                        .font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(coralRed.opacity(isHovered || label != nil ? 0.95 : 0.72))
            .padding(.horizontal, label != nil ? 9 : 7)
            .padding(.vertical, 5)
            .background(
                coralRed.opacity(isHovered ? 0.22 : (label != nil ? 0.14 : 0.08)),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(coralRed.opacity(isHovered ? 0.45 : 0.20), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .quickTooltip(tooltip)
    }
}
