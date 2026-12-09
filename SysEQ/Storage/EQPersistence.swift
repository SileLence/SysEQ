import Foundation
import os

private let storageLog = Logger(subsystem: "com.syseq.app", category: "Persistence")

final class EQPersistence: @unchecked Sendable {
    private let baseDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.baseDirectory = appSupport.appendingPathComponent("SysEQ", isDirectory: true)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    private var stateURL: URL {
        baseDirectory.appendingPathComponent("state.json", isDirectory: false)
    }

    private var presetsURL: URL {
        baseDirectory.appendingPathComponent("presets.json", isDirectory: false)
    }

    func loadState() -> PersistedAppState? {
        load(PersistedAppState.self, from: stateURL)
    }

    func saveState(_ state: PersistedAppState) {
        save(state, to: stateURL)
    }

    func loadPresets() -> [EQPreset] {
        load([EQPreset].self, from: presetsURL) ?? Self.builtInStarterPresets
    }

    func savePresets(_ presets: [EQPreset]) {
        save(presets, to: presetsURL)
    }

    static var builtInStarterPresets: [EQPreset] {
        [
            EQPreset(
                name: "Room 124 Hz Cut",
                configuration: EQConfiguration(
                    bands: [
                        EQBand(
                            enabled: true,
                            type: .bell,
                            frequencyHz: 124.0,
                            gainDb: -4.0,
                            q: 4.0,
                            slope: .db12,
                            channelMode: .stereo
                        )
                    ],
                    isBypassed: false,
                    preampDb: 0.0
                )
            ),
            EQPreset(
                name: "Flat",
                configuration: EQConfiguration(bands: [], isBypassed: false, preampDb: 0.0)
            )
        ]
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode(type, from: data)
        } catch {
            storageLog.error("Failed to load \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func save<T: Encodable>(_ value: T, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
            let data = try encoder.encode(value)
            try data.write(to: url, options: [.atomic])
        } catch {
            storageLog.error("Failed to save \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
