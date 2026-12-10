import SwiftUI

struct BandInspectorBar: View {
    @ObservedObject var store: EQStore

    var body: some View {
        Group {
            if let band = store.selectedBand, let index = store.selectedBandIndex {
                inspectorControls(for: band, index: index)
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
            Text("Double-click to add a band • Hover a node + scroll for Q / Slope • Hover numbers + scroll for whole steps • Shift for fine control")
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
                step: band.frequencyHz < 100 ? 0.1 : (band.frequencyHz < 1000 ? 0.5 : 10.0),
                scrollStep: band.frequencyHz < 1000 ? 1.0 : 10.0,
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
            } else if band.type.isPassFilter && band.supportsQ {
                PrecisionNumericControl(
                    title: "GAIN",
                    value: EQCoordinateSpace.roundToTenth(band.passResonanceDb),
                    range: EQConstraints.minGainDb...EQConstraints.maxGainDb,
                    step: 0.1,
                    scrollStep: 1.0,
                    formatter: EQPalette.formatGain,
                    parser: EQPalette.parseDecibelInput
                ) { newResonanceDb in
                    var updated = band
                    updated.q = EQBand.passQ(forResonanceDb: EQCoordinateSpace.roundToTenth(newResonanceDb))
                    store.updateBand(updated)
                }
            }

            // Q Precision Field (hidden on 6 dB/oct 1st-order High/Low Pass)
            if band.supportsQ {
                PrecisionNumericControl(
                    title: "Q",
                    value: band.q,
                    range: EQConstraints.minQ...EQConstraints.maxQ,
                    step: 0.1,
                    scrollStep: band.q < 1.0 ? 0.1 : 1.0,
                    formatter: EQPalette.formatQ,
                    parser: EQPalette.parseDecibelInput
                ) { newQ in
                    var updated = band
                    updated.q = newQ
                    store.updateBand(updated)
                }
            }

            Spacer(minLength: 0)

            Button(role: .destructive) {
                store.removeBand(id: band.id)
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .quickTooltip("Delete Band")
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
}

/// Reusable precision numeric control supporting fine -/+ buttons, whole-unit hover scroll,
/// click-to-type exact numbers, and automatic edit cancellation on external value changes.
struct PrecisionNumericControl: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let scrollStep: Double
    let formatter: (Double) -> String
    let parser: (String) -> Double?
    let onCommit: (Double) -> Void

    @State private var isEditing = false
    @State private var draftText = ""
    @State private var scrollAccumulator = DiscreteScrollAccumulator()
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .fixedSize()

            stepButton(systemName: "minus", delta: -step)

            if isEditing {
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
                        draftText = abs(value - value.rounded()) < 0.005
                            ? String(format: "%.0f", value)
                            : String(format: "%.2f", value)
                        isEditing = true
                        DispatchQueue.main.async {
                            fieldFocused = true
                        }
                    }
                    .quickTooltip("Click to type • Scroll wheel for whole-unit steps")
            }

            stepButton(systemName: "plus", delta: step)
        }
        .fixedSize()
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
            let ticks = scrollAccumulator.consume(event)
            guard ticks != 0 else { return }
            if isEditing {
                cancelEditing()
            }
            let deltaUnit = event.modifierFlags.contains(.shift) ? step : scrollStep
            let nextValue = (value + Double(ticks) * deltaUnit).clamped(to: range)
            onCommit(nextValue)
        }
    }

    private func stepButton(systemName: String, delta: Double) -> some View {
        Button {
            if isEditing {
                cancelEditing()
            }
            onCommit((value + delta).clamped(to: range))
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 18, height: 22)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    private func cancelEditing() {
        isEditing = false
        fieldFocused = false
    }

    private func commitDraft() {
        let textToParse = draftText
        cancelEditing()
        if let parsed = parser(textToParse) {
            onCommit(parsed.clamped(to: range))
        }
    }
}
