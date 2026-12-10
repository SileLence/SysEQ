import Foundation

enum EQFilterType: Int32, CaseIterable, Identifiable, Codable, Sendable {
    case bell = 0
    case lowShelf = 1
    case highShelf = 2
    case lowCut = 3
    case highCut = 4
    case notch = 5
    case tiltShelf = 7

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(Int32.self)
        self = EQFilterType(rawValue: raw) ?? .bell
    }

    var id: Int32 { rawValue }

    var displayName: String {
        switch self {
        case .bell: "Bell"
        case .lowShelf: "Low Shelf"
        case .highShelf: "High Shelf"
        case .lowCut: "Low Cut"
        case .highCut: "High Cut"
        case .notch: "Notch"
        case .tiltShelf: "Tilt Shelf"
        }
    }

    var shortName: String {
        switch self {
        case .bell: "Bell"
        case .lowShelf: "Lo Shelf"
        case .highShelf: "Hi Shelf"
        case .lowCut: "Low Cut"
        case .highCut: "High Cut"
        case .notch: "Notch"
        case .tiltShelf: "Tilt"
        }
    }

    static func defaultType(forFrequencyHz frequencyHz: Double) -> EQFilterType {
        switch frequencyHz {
        case ...30.0:
            return .lowCut
        case ...50.0:
            return .lowShelf
        case ...10_000.0:
            return .bell
        case ...20_000.0:
            return .highShelf
        default:
            return .highCut
        }
    }

    var isPassFilter: Bool {
        self == .lowCut || self == .highCut
    }

    var supportsGain: Bool {
        switch self {
        case .bell, .lowShelf, .highShelf, .tiltShelf:
            return true
        case .lowCut, .highCut, .notch:
            return false
        }
    }

    var supportsSlope: Bool {
        switch self {
        case .lowCut, .highCut, .lowShelf, .highShelf:
            return true
        case .bell, .notch, .tiltShelf:
            return false
        }
    }

    var cValue: SysEQFilterType {
        SysEQFilterType(rawValue: UInt32(rawValue))
    }
}

enum EQSlope: Int32, CaseIterable, Identifiable, Codable, Sendable {
    case db6 = 1
    case db12 = 2
    case db18 = 3
    case db24 = 4
    case db36 = 6
    case db48 = 8

    var id: Int32 { rawValue }

    var displayName: String {
        "\(rawValue * 6) dB/oct"
    }

    var cValue: SysEQSlope {
        SysEQSlope(rawValue: UInt32(rawValue))
    }

    func stepped(by delta: Int) -> EQSlope {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return self }
        let nextIndex = (index + delta).clamped(to: 0...(all.count - 1))
        return all[nextIndex]
    }
}

enum EQChannelMode: Int32, CaseIterable, Identifiable, Codable, Sendable {
    case stereo = 0
    case left = 1
    case right = 2

    var id: Int32 { rawValue }

    var displayName: String {
        switch self {
        case .stereo: "Stereo"
        case .left: "Left"
        case .right: "Right"
        }
    }

    var cValue: SysEQChannelMode {
        SysEQChannelMode(rawValue: UInt32(rawValue))
    }
}

struct EQBand: Identifiable, Equatable, Codable, Sendable {
    var id: UUID
    var enabled: Bool
    var type: EQFilterType
    var frequencyHz: Double
    var gainDb: Double
    var q: Double
    var slope: EQSlope
    var channelMode: EQChannelMode

    init(
        id: UUID = UUID(),
        enabled: Bool = true,
        type: EQFilterType = .bell,
        frequencyHz: Double = 1000.0,
        gainDb: Double = 0.0,
        q: Double = 1.0,
        slope: EQSlope = .db12,
        channelMode: EQChannelMode = .stereo
    ) {
        self.id = id
        self.enabled = enabled
        self.type = type
        self.frequencyHz = (frequencyHz.isFinite ? frequencyHz : 1000.0)
            .clamped(to: EQConstraints.minFrequencyHz...EQConstraints.maxFrequencyHz)
        self.gainDb = (gainDb.isFinite ? gainDb : 0.0)
            .clamped(to: EQConstraints.minGainDb...EQConstraints.maxGainDb)
        self.q = (q.isFinite ? q : 1.0)
            .clamped(to: EQConstraints.minQ...EQConstraints.maxQ)
        self.slope = slope
        self.channelMode = channelMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let enabled = try container.decode(Bool.self, forKey: .enabled)
        let type = try container.decode(EQFilterType.self, forKey: .type)
        let frequencyHz = try container.decode(Double.self, forKey: .frequencyHz)
        let gainDb = try container.decode(Double.self, forKey: .gainDb)
        let q = try container.decode(Double.self, forKey: .q)
        let slope = try container.decode(EQSlope.self, forKey: .slope)
        let channelMode = try container.decode(EQChannelMode.self, forKey: .channelMode)
        self.init(
            id: id,
            enabled: enabled,
            type: type,
            frequencyHz: frequencyHz,
            gainDb: gainDb,
            q: q,
            slope: slope,
            channelMode: channelMode
        )
    }

    /// Stable non-zero 63-bit identifier derived from `UUID` so DSP tracks bands across array edits.
    var dspBandID: UInt64 {
        let u = id.uuid
        let hi = UInt64(u.0) << 56 | UInt64(u.1) << 48 | UInt64(u.2) << 40 | UInt64(u.3) << 32
               | UInt64(u.4) << 24 | UInt64(u.5) << 16 | UInt64(u.6) << 8  | UInt64(u.7)
        let lo = UInt64(u.8) << 56 | UInt64(u.9) << 48 | UInt64(u.10) << 40 | UInt64(u.11) << 32
               | UInt64(u.12) << 24 | UInt64(u.13) << 16 | UInt64(u.14) << 8  | UInt64(u.15)
        let mixed = (hi ^ lo) & 0x7FFF_FFFF_FFFF_FFFF
        return mixed == 0 ? 1 : mixed
    }

    var cParams: SysEQBandParams {
        SysEQBandParams(
            enabled: enabled,
            type: type.cValue,
            frequency_hz: frequencyHz,
            gain_db: gainDb,
            q: q,
            slope: slope.cValue,
            channel_mode: channelMode.cValue,
            band_id: dspBandID
        )
    }

    var supportsQ: Bool {
        !(type.isPassFilter && slope == .db6)
    }

    /// Cutoff resonance expressed in dB relative to flat Butterworth Q (0 dB = defaultQ).
    var passResonanceDb: Double {
        Self.passResonanceDb(for: q)
    }

    static func passResonanceDb(for q: Double) -> Double {
        20.0 * log10(max(q, EQConstraints.minQ) / EQConstraints.defaultQ)
    }

    static func passQ(forResonanceDb db: Double, range: ClosedRange<Double> = EQConstraints.minQ...EQConstraints.maxQ) -> Double {
        (EQConstraints.defaultQ * pow(10.0, db / 20.0)).clamped(to: range)
    }

    /// Returns a copy configured for the target filter type, normalizing gain and Butterworth Q cleanly.
    func withFilterType(_ newType: EQFilterType) -> EQBand {
        var copy = self
        let wasPass = copy.type.isPassFilter
        copy.type = newType
        if !newType.supportsGain {
            copy.gainDb = 0.0
        }
        if newType.isPassFilter && !wasPass {
            copy.q = EQConstraints.defaultQ
        }
        return copy
    }
}

struct EQConfiguration: Equatable, Codable, Sendable {
    var bands: [EQBand]
    var isBypassed: Bool
    var preampDb: Double

    init(
        bands: [EQBand] = [],
        isBypassed: Bool = false,
        preampDb: Double = 0.0
    ) {
        self.bands = Array(bands.prefix(EQConstraints.maxBands))
        self.isBypassed = isBypassed
        self.preampDb = (preampDb.isFinite ? preampDb : 0.0)
            .clamped(to: EQConstraints.minPreampDb...EQConstraints.maxPreampDb)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let bands = try container.decode([EQBand].self, forKey: .bands)
        let isBypassed = try container.decode(Bool.self, forKey: .isBypassed)
        let preampDb = try container.decode(Double.self, forKey: .preampDb)
        self.init(bands: bands, isBypassed: isBypassed, preampDb: preampDb)
    }

    var cGlobalParams: SysEQGlobalParams {
        SysEQGlobalParams(bypassed: isBypassed, preamp_db: preampDb)
    }
}

enum EQScaleRange: Double, CaseIterable, Identifiable, Codable, Sendable {
    case db6 = 6.0
    case db12 = 12.0
    case db18 = 18.0
    case db30 = 30.0

    var id: Double { rawValue }

    var displayName: String {
        "±\(Int(rawValue)) dB"
    }

    var gridStepsDb: [Double] {
        switch self {
        case .db6: [-4, -2, 0, 2, 4]
        case .db12: [-9, -6, -3, 0, 3, 6, 9]
        case .db18: [-12, -6, 0, 6, 12]
        case .db30: [-24, -18, -12, -6, 0, 6, 12, 18, 24]
        }
    }
}

struct EQPreset: Identifiable, Equatable, Codable, Sendable {
    var id: UUID
    var name: String
    var configuration: EQConfiguration

    init(id: UUID = UUID(), name: String, configuration: EQConfiguration) {
        self.id = id
        self.name = name
        self.configuration = configuration
    }
}

struct PersistedAppState: Codable, Equatable, Sendable {
    var configuration: EQConfiguration
    var scaleRange: EQScaleRange
    var selectedOutputDeviceUID: String?
    var autoStartEngine: Bool
    var analyzerEnabled: Bool
    var isAlwaysOnTop: Bool

    init(
        configuration: EQConfiguration,
        scaleRange: EQScaleRange,
        selectedOutputDeviceUID: String?,
        autoStartEngine: Bool,
        analyzerEnabled: Bool = true,
        isAlwaysOnTop: Bool = false
    ) {
        self.configuration = configuration
        self.scaleRange = scaleRange
        self.selectedOutputDeviceUID = selectedOutputDeviceUID
        self.autoStartEngine = autoStartEngine
        self.analyzerEnabled = analyzerEnabled
        self.isAlwaysOnTop = isAlwaysOnTop
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.configuration = try container.decode(EQConfiguration.self, forKey: .configuration)
        self.scaleRange = try container.decode(EQScaleRange.self, forKey: .scaleRange)
        self.selectedOutputDeviceUID = try container.decodeIfPresent(String.self, forKey: .selectedOutputDeviceUID)
        self.autoStartEngine = try container.decodeIfPresent(Bool.self, forKey: .autoStartEngine) ?? true
        self.analyzerEnabled = try container.decodeIfPresent(Bool.self, forKey: .analyzerEnabled) ?? true
        self.isAlwaysOnTop = try container.decodeIfPresent(Bool.self, forKey: .isAlwaysOnTop) ?? false
    }
}

enum EQConstraints {
    static let maxBands = Int(SYSEQ_MAX_BANDS)
    static let minFrequencyHz = 20.0
    static let maxFrequencyHz = 30_000.0
    static let minGainDb = -30.0
    static let maxGainDb = 30.0
    static let minPreampDb = -24.0
    static let maxPreampDb = 24.0
    static let minQ = 0.025
    static let maxQ = 40.0
    static let defaultQ = 0.7071067811865476
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
