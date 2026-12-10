import Combine
import Foundation

@MainActor
final class EQStore: ObservableObject {
    @Published var configuration: EQConfiguration {
        didSet {
            audioEngine.applyConfiguration(configuration)
            schedulePersist()
        }
    }

    @Published var selectedBandIDs: Set<UUID> = []
    @Published var scaleRange: EQScaleRange {
        didSet { schedulePersist() }
    }
    @Published var autoStartEngine: Bool {
        didSet { schedulePersist() }
    }
    @Published var analyzerEnabled: Bool {
        didSet {
            audioEngine.spectrumAnalyzer.setEnabled(analyzerEnabled)
            schedulePersist()
        }
    }
    @Published var isAlwaysOnTop: Bool {
        didSet {
            WindowCoordinator.shared.setAlwaysOnTop(isAlwaysOnTop)
            schedulePersist()
        }
    }
    @Published private(set) var presets: [EQPreset]
    @Published private(set) var activePresetName: String?

    let audioEngine: SystemAudioEngine
    let launchAtLogin: LaunchAtLoginManager

    private let persistence: EQPersistence
    private var cancellables = Set<AnyCancellable>()
    private var saveWorkItem: DispatchWorkItem?

    init(
        audioEngine: SystemAudioEngine? = nil,
        persistence: EQPersistence? = nil,
        launchAtLogin: LaunchAtLoginManager? = nil,
        autoStartOnInit: Bool = true
    ) {
        let engine = audioEngine ?? SystemAudioEngine()
        let storePersistence = persistence ?? EQPersistence()
        let loginManager = launchAtLogin ?? LaunchAtLoginManager()

        self.audioEngine = engine
        self.persistence = storePersistence
        self.launchAtLogin = loginManager

        let savedState = storePersistence.loadState()
        let loadedPresets = storePersistence.loadPresets()
        self.presets = loadedPresets

        let initialConfig = savedState?.configuration
            ?? loadedPresets.first?.configuration
            ?? EQConfiguration()

        self.configuration = initialConfig
        self.scaleRange = savedState?.scaleRange ?? .db12
        self.autoStartEngine = savedState?.autoStartEngine ?? true
        self.analyzerEnabled = savedState?.analyzerEnabled ?? true
        self.isAlwaysOnTop = savedState?.isAlwaysOnTop ?? false
        self.selectedBandIDs = initialConfig.bands.first.map { [$0.id] } ?? []
        self.activePresetName = loadedPresets.first(where: { $0.configuration == initialConfig })?.name

        engine.spectrumAnalyzer.setEnabled(self.analyzerEnabled)
        WindowCoordinator.shared.setAlwaysOnTop(self.isAlwaysOnTop)

        if let savedDeviceUID = savedState?.selectedOutputDeviceUID {
            engine.selectedOutputDeviceUID = savedDeviceUID
        }

        engine.applyConfiguration(initialConfig)

        engine.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        loginManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        engine.$selectedOutputDeviceUID
            .dropFirst()
            .sink { [weak self] _ in
                self?.schedulePersist()
            }
            .store(in: &cancellables)

        if autoStartOnInit && self.autoStartEngine && !Self.isRunningUnderTests {
            engine.start()
        }
    }

    private static var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var isBypassed: Bool {
        get { configuration.isBypassed }
        set { configuration.isBypassed = newValue }
    }

    var selectedBandID: UUID? {
        get {
            selectedBandIDs.count == 1 ? selectedBandIDs.first : nil
        }
        set {
            selectedBandIDs = newValue.map { [$0] } ?? []
        }
    }

    var selectedBand: EQBand? {
        guard let selectedBandID else { return nil }
        return configuration.bands.first { $0.id == selectedBandID }
    }

    var selectedBandIndex: Int? {
        guard let selectedBandID else { return nil }
        return configuration.bands.firstIndex { $0.id == selectedBandID }
    }

    var selectedBands: [EQBand] {
        configuration.bands.filter { selectedBandIDs.contains($0.id) }
    }

    func selectBand(_ id: UUID) {
        selectedBandIDs = [id]
    }

    func toggleBandSelection(_ id: UUID) {
        if selectedBandIDs.contains(id) {
            selectedBandIDs.remove(id)
        } else {
            selectedBandIDs.insert(id)
        }
    }

    func setSelectedBands(_ ids: Set<UUID>) {
        selectedBandIDs = ids
    }

    func clearSelection() {
        selectedBandIDs.removeAll()
    }

    func toggleAudioEngine() {
        if audioEngine.status.isRunning || audioEngine.status == .starting {
            audioEngine.stop()
        } else {
            audioEngine.start()
        }
    }

    @discardableResult
    func addBand(
        frequencyHz: Double = 1000.0,
        gainDb: Double = 0.0,
        type: EQFilterType = .bell,
        q: Double = 1.0
    ) -> EQBand? {
        guard configuration.bands.count < EQConstraints.maxBands else { return nil }
        let band = EQBand(
            enabled: true,
            type: type,
            frequencyHz: frequencyHz,
            gainDb: type.supportsGain ? EQCoordinateSpace.roundToTenth(gainDb) : 0.0,
            q: q,
            slope: .db12,
            channelMode: .stereo
        )
        configuration.bands.append(band)
        selectedBandID = band.id
        activePresetName = nil
        return band
    }

    func updateBand(_ band: EQBand) {
        guard let index = configuration.bands.firstIndex(where: { $0.id == band.id }) else { return }
        var normalized = band
        normalized.frequencyHz = normalized.frequencyHz.clamped(to: EQConstraints.minFrequencyHz...EQConstraints.maxFrequencyHz)
        normalized.gainDb = EQCoordinateSpace.roundToTenth(normalized.gainDb)
            .clamped(to: EQConstraints.minGainDb...EQConstraints.maxGainDb)
        normalized.q = normalized.q.clamped(to: EQConstraints.minQ...EQConstraints.maxQ)
        configuration.bands[index] = normalized
        activePresetName = nil
    }

    func setPreampDb(_ db: Double) {
        let clamped = EQCoordinateSpace.roundToTenth(db)
            .clamped(to: EQConstraints.minPreampDb...EQConstraints.maxPreampDb)
        guard configuration.preampDb != clamped else { return }
        configuration.preampDb = clamped
        activePresetName = nil
    }

    func toggleBandEnabled(id: UUID) {
        guard let index = configuration.bands.firstIndex(where: { $0.id == id }) else { return }
        configuration.bands[index].enabled.toggle()
        activePresetName = nil
    }

    func removeBand(id: UUID) {
        guard let index = configuration.bands.firstIndex(where: { $0.id == id }) else { return }
        configuration.bands.remove(at: index)
        selectedBandIDs.remove(id)
        if selectedBandIDs.isEmpty {
            if let fallback = configuration.bands.indices.contains(index)
                ? configuration.bands[index].id
                : configuration.bands.last?.id {
                selectedBandIDs = [fallback]
            }
        }
        activePresetName = nil
    }

    func removeBands(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        configuration.bands.removeAll { ids.contains($0.id) }
        selectedBandIDs.subtract(ids)
        activePresetName = nil
    }

    func removeSelectedBands() {
        if selectedBandIDs.count == 1, let singleID = selectedBandIDs.first {
            removeBand(id: singleID)
        } else {
            removeBands(ids: selectedBandIDs)
        }
    }

    func setBandsEnabled(_ enabled: Bool, ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        var updated = configuration.bands
        var changed = false
        for i in updated.indices where ids.contains(updated[i].id) {
            if updated[i].enabled != enabled {
                updated[i].enabled = enabled
                changed = true
            }
        }
        if changed {
            configuration.bands = updated
            activePresetName = nil
        }
    }

    func resetToFlat() {
        configuration = EQConfiguration(bands: [], isBypassed: false, preampDb: 0.0)
        selectedBandID = nil
        activePresetName = "Flat"
    }

    // MARK: - Presets

    func applyPreset(_ preset: EQPreset) {
        configuration = preset.configuration
        selectedBandID = configuration.bands.first?.id
        activePresetName = preset.name
    }

    func saveCurrentAsPreset(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let existingIndex = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            presets[existingIndex].configuration = configuration
            presets[existingIndex].name = trimmed
        } else {
            presets.append(EQPreset(name: trimmed, configuration: configuration))
        }
        activePresetName = trimmed
        persistence.savePresets(presets)
    }

    func deletePreset(id: UUID) {
        if let deleted = presets.first(where: { $0.id == id }),
           activePresetName == deleted.name {
            activePresetName = nil
        }
        presets.removeAll { $0.id == id }
        persistence.savePresets(presets)
    }

    // MARK: - Persistence

    func persistImmediately() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        persistence.saveState(currentPersistedState())
    }

    private func currentPersistedState() -> PersistedAppState {
        PersistedAppState(
            configuration: configuration,
            scaleRange: scaleRange,
            selectedOutputDeviceUID: audioEngine.selectedOutputDeviceUID,
            autoStartEngine: autoStartEngine,
            analyzerEnabled: analyzerEnabled,
            isAlwaysOnTop: isAlwaysOnTop
        )
    }

    private func schedulePersist() {
        saveWorkItem?.cancel()
        let snapshot = currentPersistedState()
        let persistenceRef = persistence
        let work = DispatchWorkItem {
            persistenceRef.saveState(snapshot)
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
}
