import Foundation

enum EQFilterType: Int32, CaseIterable, Identifiable, Codable, Sendable {
    case bell = 0
    case lowShelf = 1
    case highShelf = 2
    case lowCut = 3
    case highCut = 4
    case notch = 5
    case bandPass = 6
    case tiltShelf = 7

    var id: Int32 { rawValue }

    var displayName: String {
        switch self {
        case .bell: "Bell"
        case .lowShelf: "Low Shelf"
        case .highShelf: "High Shelf"
        case .lowCut: "Low Cut"
        case .highCut: "High Cut"
        case .notch: "Notch"
        case .bandPass: "Band Pass"
        case .tiltShelf: "Tilt Shelf"
        }
    }

    var shortName: String {
        switch self {
        case .bell: "Bell"
        case .lowShelf: "Lo Shelf"
        case .highShelf: "Hi Shelf"
        case .lowCut: "Lo Cut"
        case .highCut: "Hi Cut"
        case .notch: "Notch"
        case .bandPass: "Band Pass"
        case .tiltShelf: "Tilt"
        }
    }

    var supportsGain: Bool {
        switch self {
        case .bell, .lowShelf, .highShelf, .tiltShelf:
            return true
        case .lowCut, .highCut, .notch, .bandPass:
            return false
        }
    }

    var supportsSlope: Bool {
        switch self {
        case .lowCut, .highCut, .lowShelf, .highShelf:
            return true
        case .bell, .notch, .bandPass, .tiltShelf:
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
        self.frequencyHz = frequencyHz.clamped(to: EQConstraints.minFrequencyHz...EQConstraints.maxFrequencyHz)
        self.gainDb = gainDb.clamped(to: EQConstraints.minGainDb...EQConstraints.maxGainDb)
        self.q = q.clamped(to: EQConstraints.minQ...EQConstraints.maxQ)
        self.slope = slope
        self.channelMode = channelMode
    }

    var cParams: SysEQBandParams {
        SysEQBandParams(
            enabled: enabled,
            type: type.cValue,
            frequency_hz: frequencyHz,
            gain_db: gainDb,
            q: q,
            slope: slope.cValue,
            channel_mode: channelMode.cValue
        )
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
        self.preampDb = preampDb.clamped(to: EQConstraints.minPreampDb...EQConstraints.maxPreampDb)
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

    init(
        configuration: EQConfiguration,
        scaleRange: EQScaleRange,
        selectedOutputDeviceUID: String?,
        autoStartEngine: Bool,
        analyzerEnabled: Bool = true
    ) {
        self.configuration = configuration
        self.scaleRange = scaleRange
        self.selectedOutputDeviceUID = selectedOutputDeviceUID
        self.autoStartEngine = autoStartEngine
        self.analyzerEnabled = analyzerEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.configuration = try container.decode(EQConfiguration.self, forKey: .configuration)
        self.scaleRange = try container.decode(EQScaleRange.self, forKey: .scaleRange)
        self.selectedOutputDeviceUID = try container.decodeIfPresent(String.self, forKey: .selectedOutputDeviceUID)
        self.autoStartEngine = try container.decodeIfPresent(Bool.self, forKey: .autoStartEngine) ?? true
        self.analyzerEnabled = try container.decodeIfPresent(Bool.self, forKey: .analyzerEnabled) ?? true
    }
}

enum EQConstraints {
    static let maxBands = Int(SYSEQ_MAX_BANDS)
    static let minFrequencyHz = 20.0
    static let maxFrequencyHz = 20_000.0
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
