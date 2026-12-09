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
            Text("Double-click the graph to add a band • Click a node to edit • Scroll wheel adjusts Q • Hold Shift for fine control")
                .font(.caption)
                .foregroundStyle(.secondary)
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
            .help(band.enabled ? "Bypass Band" : "Enable Band")

            // Filter Type
            Picker("Type", selection: bandBinding(band, keyPath: \.type, onUpdate: { updated in
                if !updated.type.supportsGain {
                    updated.gainDb = 0.0
                }
            })) {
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
                step: band.frequencyHz < 100 ? 0.5 : (band.frequencyHz < 1000 ? 1.0 : 10.0),
                formatter: EQPalette.formatFrequency,
                parser: EQPalette.parseFrequencyInput
            ) { newFreq in
                var updated = band
                updated.frequencyHz = newFreq
                store.updateBand(updated)
            }

            // Gain Precision Field (0.1 dB steps)
            if band.type.supportsGain {
                PrecisionNumericControl(
                    title: "GAIN",
                    value: band.gainDb,
                    range: EQConstraints.minGainDb...EQConstraints.maxGainDb,
                    step: 0.1,
                    formatter: EQPalette.formatGain,
                    parser: EQPalette.parseDecibelInput
                ) { newGain in
                    var updated = band
                    updated.gainDb = EQCoordinateSpace.roundToTenth(newGain)
                    store.updateBand(updated)
                }
            }

            // Q Precision Field
            PrecisionNumericControl(
                title: "Q",
                value: band.q,
                range: EQConstraints.minQ...EQConstraints.maxQ,
                step: band.q < 1.0 ? 0.05 : 0.1,
                formatter: EQPalette.formatQ,
                parser: EQPalette.parseDecibelInput
            ) { newQ in
                var updated = band
                updated.q = newQ
                store.updateBand(updated)
            }

            Spacer(minLength: 0)

            Button(role: .destructive) {
                store.removeBand(id: band.id)
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete Band")
        }
    }

    private func bandBinding<Value>(
        _ band: EQBand,
        keyPath: WritableKeyPath<EQBand, Value>,
        onUpdate: ((inout EQBand) -> Void)? = nil
    ) -> Binding<Value> {
        Binding(
            get: { band[keyPath: keyPath] },
            set: { newValue in
                var updated = band
                updated[keyPath: keyPath] = newValue
                onUpdate?(&updated)
                store.updateBand(updated)
            }
        )
    }
}

/// Reusable precision numeric control supporting -/+ fine steps and click-to-type exact numbers.
struct PrecisionNumericControl: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let formatter: (Double) -> String
    let parser: (String) -> Double?
    let onCommit: (Double) -> Void

    @State private var isEditing = false
    @State private var draftText = ""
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
                    .onChange(of: fieldFocused) { _, focused in
                        if !focused { commitDraft() }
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
                    .help("Click to enter an exact number")
            }

            stepButton(systemName: "plus", delta: step)
        }
        .fixedSize()
    }

    private func stepButton(systemName: String, delta: Double) -> some View {
        Button {
            onCommit((value + delta).clamped(to: range))
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 18, height: 22)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    private func commitDraft() {
        defer { isEditing = false }
        if let parsed = parser(draftText) {
            onCommit(parsed.clamped(to: range))
        }
    }
}
