import AppKit
import SwiftUI

struct ContentView: View {
    private enum PresetSheetMode: Identifiable {
        case saveAs
        case rename(UUID)

        var id: String {
            switch self {
            case .saveAs: "saveAs"
            case .rename(let id): "rename-\(id.uuidString)"
            }
        }
    }

    @ObservedObject var store: EQStore

    @State private var presetSheetMode: PresetSheetMode?
    @State private var presetNameDraft = ""
    @State private var showingSettingsPopover = false

    var body: some View {
        VStack(spacing: 12) {
            topToolbar
            EQGraphView(store: store)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            BandInspectorBar(store: store)
        }
        .padding(16)
        .background(Color(red: 0.055, green: 0.06, blue: 0.08))
        .preferredColorScheme(.dark)
        .sheet(item: $presetSheetMode) { mode in
            presetNameSheet(for: mode)
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 10) {
            // Brand + Live Engine Status Pill
            HStack(spacing: 8) {
                Text("SysEQ")
                    .font(.system(size: 17, weight: .bold, design: .rounded))

                Button {
                    store.toggleAudioEngine()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)
                        Text(store.audioEngine.status.displayText)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: shouldPreventStatusTruncation, vertical: false)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .quickTooltip(store.audioEngine.status.isRunning ? "Click to stop audio engine" : "Click to start audio engine")

                if case .permissionRequired = store.audioEngine.status {
                    Button("Grant Access") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .font(.caption)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            // Presets Menu
            Menu {
                ForEach(store.presets) { preset in
                    Button {
                        store.applyPreset(preset)
                    } label: {
                        if store.activePresetID == preset.id {
                            Label(preset.name, systemImage: "checkmark")
                        } else {
                            Text(preset.name)
                        }
                    }
                }

                Divider()

                if let activePreset = store.activePreset {
                    Button("Save \"\(activePreset.name)\"") {
                        store.saveActivePreset()
                    }
                    .disabled(!store.isActivePresetModified)
                }

                Button("Save As…") {
                    presetNameDraft = ""
                    presetSheetMode = .saveAs
                }

                if let activePreset = store.activePreset {
                    Button("Rename \"\(activePreset.name)\"…") {
                        presetNameDraft = activePreset.name
                        presetSheetMode = .rename(activePreset.id)
                    }

                    Button("Delete \"\(activePreset.name)\"", role: .destructive) {
                        store.deletePreset(id: activePreset.id)
                    }
                }

                Divider()

                Button("Reset to Flat") {
                    store.resetToFlat()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.below.square.filled.and.square")
                        .font(.caption)
                    Text(store.activePresetName ?? "Custom")
                        .font(.caption.weight(.medium))
                }
            }
            .menuStyle(.borderlessButton)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        store.isActivePresetModified
                            ? Color(red: 1.0, green: 0.80, blue: 0.34).opacity(0.45)
                            : Color.clear,
                        lineWidth: 1
                    )
            )
            .overlay(alignment: .topTrailing) {
                if store.isActivePresetModified {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.80, blue: 0.34))
                        .frame(width: 6, height: 6)
                        .offset(x: 2, y: -2)
                        .allowsHitTesting(false)
                }
            }
            .quickTooltip(store.isActivePresetModified ? "EQ Presets (unsaved changes)" : "EQ Presets")

            // Output Device Picker
            Picker("Output", selection: Binding(
                get: { store.audioEngine.selectedOutputDeviceUID ?? "" },
                set: { store.audioEngine.selectedOutputDeviceUID = $0.isEmpty ? nil : $0 }
            )) {
                Text("System Default").tag("")
                if let selectedUID = store.audioEngine.selectedOutputDeviceUID,
                   !store.audioEngine.availableOutputDevices.contains(where: { $0.uid == selectedUID }) {
                    Text("Unavailable Device").tag(selectedUID)
                }
                ForEach(store.audioEngine.availableOutputDevices) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 165)
            .controlSize(.small)
            .quickTooltip("Audio Output Device")

            // dB Scale Range
            Picker("Scale", selection: $store.scaleRange) {
                ForEach(EQScaleRange.allCases) { range in
                    Text(range.displayName).tag(range)
                }
            }
            .labelsHidden()
            .frame(width: 82)
            .controlSize(.small)
            .quickTooltip("Vertical dB display range")

            // Real-Time Analyzer Toggle
            Button {
                store.analyzerEnabled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                    Text("RTA")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    store.analyzerEnabled
                        ? Color(red: 0.30, green: 0.72, blue: 0.96).opacity(0.20)
                        : Color.white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .foregroundStyle(store.analyzerEnabled ? Color(red: 0.45, green: 0.84, blue: 1.0) : .secondary)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .quickTooltip("Toggle Pre/Post Real-Time Spectrum Analyzer")

            // Global Preamp (0.1 dB button steps, 1.0 dB scroll steps)
            PrecisionNumericControl(
                title: "OUT",
                value: store.configuration.preampDb,
                range: EQConstraints.minPreampDb...EQConstraints.maxPreampDb,
                step: 0.1,
                scrollStep: 1.0,
                formatter: EQPalette.formatGain,
                parser: EQPalette.parseDecibelInput
            ) { newPreamp in
                store.setPreampDb(EQCoordinateSpace.roundToTenth(newPreamp))
            }

            // Global Bypass Button
            Button {
                store.isBypassed.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "power")
                    Text(store.isBypassed ? "Bypassed" : "Active")
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    store.isBypassed
                        ? Color.white.opacity(0.08)
                        : Color(red: 0.95, green: 0.72, blue: 0.22).opacity(0.22),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .foregroundStyle(store.isBypassed ? .secondary : Color(red: 1.0, green: 0.80, blue: 0.34))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(
                            store.isBypassed
                                ? Color.white.opacity(0.1)
                                : Color(red: 1.0, green: 0.80, blue: 0.34).opacity(0.45),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .quickTooltip("Toggle Global Bypass")

            // Always on Top Pin Button
            Button {
                store.isAlwaysOnTop.toggle()
            } label: {
                Image(systemName: store.isAlwaysOnTop ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .medium))
                    .padding(6)
                    .background(
                        store.isAlwaysOnTop
                            ? Color(red: 0.95, green: 0.72, blue: 0.22).opacity(0.22)
                            : Color.white.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .foregroundStyle(store.isAlwaysOnTop ? Color(red: 1.0, green: 0.80, blue: 0.34) : .secondary)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(
                                store.isAlwaysOnTop
                                    ? Color(red: 1.0, green: 0.80, blue: 0.34).opacity(0.45)
                                    : Color.clear,
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(.plain)
            .quickTooltip(store.isAlwaysOnTop ? "Always on Top: Enabled" : "Pin Window Always on Top")

            // Settings Popover
            Button {
                store.launchAtLogin.refresh()
                showingSettingsPopover.toggle()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .padding(6)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .quickTooltip("System Settings")
            .popover(isPresented: $showingSettingsPopover, arrowEdge: .bottom) {
                settingsPopover
            }
        }
    }

    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("System Settings")
                .font(.headline)

            Toggle("Start audio engine on app launch", isOn: $store.autoStartEngine)

            Toggle("Launch SysEQ at login", isOn: Binding(
                get: { store.launchAtLogin.isEnabled },
                set: { store.launchAtLogin.setEnabled($0) }
            ))

            if let error = store.launchAtLogin.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Button("Refresh Audio Devices") {
                store.audioEngine.refreshOutputDevices()
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 270)
    }

    private func presetNameSheet(for mode: PresetSheetMode) -> some View {
        let trimmed = presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDuplicateRename: Bool = {
            guard case .rename(let targetID) = mode, !trimmed.isEmpty else { return false }
            return store.presets.contains {
                $0.id != targetID && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
            }
        }()
        let title: String
        let placeholder: String
        let confirmTitle: String
        switch mode {
        case .saveAs:
            title = "Save Preset As"
            placeholder = "Preset name (e.g. Studio Monitors)"
            confirmTitle = "Save"
        case .rename:
            title = "Rename Preset"
            placeholder = "New preset name"
            confirmTitle = "Rename"
        }

        return VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            TextField(placeholder, text: $presetNameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if !trimmed.isEmpty && !isDuplicateRename {
                        commitPresetSheet(mode: mode)
                    }
                }

            if isDuplicateRename {
                Text("A preset with this name already exists.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    presetSheetMode = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(confirmTitle) {
                    commitPresetSheet(mode: mode)
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmed.isEmpty || isDuplicateRename)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func commitPresetSheet(mode: PresetSheetMode) {
        let trimmed = presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch mode {
        case .saveAs:
            store.saveCurrentAsPreset(name: trimmed)
        case .rename(let id):
            store.renamePreset(id: id, newName: trimmed)
        }
        presetSheetMode = nil
    }

    private var shouldPreventStatusTruncation: Bool {
        switch store.audioEngine.status {
        case .running, .stopped, .starting:
            return true
        case .permissionRequired, .error:
            return false
        }
    }

    private var statusColor: Color {
        switch store.audioEngine.status {
        case .running: .green
        case .starting: .yellow
        case .stopped: .gray
        case .permissionRequired, .error: .red
        }
    }
}

#Preview {
    ContentView(store: EQStore(autoStartOnInit: false))
        .frame(width: 1080, height: 600)
}
