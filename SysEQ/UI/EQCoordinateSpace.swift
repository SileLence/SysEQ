import SwiftUI

/// Pure coordinate-mapping helper between EQ domain values (Hz, dB) and view geometry.
struct EQCoordinateSpace: Sendable {
    let size: CGSize
    let scaleRange: EQScaleRange
    let minFreqHz: Double
    let maxFreqHz: Double

    init(
        size: CGSize,
        scaleRange: EQScaleRange,
        minFreqHz: Double = EQConstraints.minFrequencyHz,
        maxFreqHz: Double = EQConstraints.maxFrequencyHz
    ) {
        self.size = size
        self.scaleRange = scaleRange
        self.minFreqHz = minFreqHz
        self.maxFreqHz = maxFreqHz
    }

    /// Symmetric visual overshoot beyond [minFreqHz, maxFreqHz] in decades (~1.8% width per side)
    /// so band nodes and their selection halos at 20 Hz / 20 kHz sit completely inside the graph
    /// while EQ curves and RTA fill seamlessly to the left and right borders (Pro-Q style).
    static let visualFreqEdgeDecades: Double = 0.055

    /// Symmetric visual overshoot beyond ±scaleRange (~4.1% height per side) so band nodes at
    /// ±maxDb stay completely inside the top and bottom borders while curves run edge-to-edge.
    static let visualGainEdgeRatio: Double = 0.09

    var visualMinFreqHz: Double { minFreqHz / pow(10.0, Self.visualFreqEdgeDecades) }
    var visualMaxFreqHz: Double { maxFreqHz * pow(10.0, Self.visualFreqEdgeDecades) }

    private var visualLogMin: Double { log10(visualMinFreqHz) }
    private var visualLogMax: Double { log10(visualMaxFreqHz) }
    private var visualLogSpan: Double { visualLogMax - visualLogMin }
    private var visualMaxDb: Double { scaleRange.rawValue * (1.0 + Self.visualGainEdgeRatio) }

    func x(for frequencyHz: Double) -> CGFloat {
        guard size.width > 0, visualLogSpan > 0 else { return 0 }
        let clamped = frequencyHz.clamped(to: visualMinFreqHz...visualMaxFreqHz)
        let norm = (log10(clamped) - visualLogMin) / visualLogSpan
        return CGFloat(norm) * size.width
    }

    func frequency(forX x: CGFloat) -> Double {
        guard size.width > 0 else { return minFreqHz }
        let norm = Double((x / size.width).clamped(to: 0...1))
        return pow(10.0, visualLogMin + norm * visualLogSpan).clamped(to: minFreqHz...maxFreqHz)
    }

    func y(forGainDb gainDb: Double) -> CGFloat {
        guard size.height > 0 else { return 0 }
        let maxDb = visualMaxDb
        let clamped = gainDb.clamped(to: -maxDb...maxDb)
        let norm = (maxDb - clamped) / (2.0 * maxDb)
        return CGFloat(norm) * size.height
    }

    /// Unclamped vertical mapping for EQ response curves so steep cuts and high-Q peaks exit
    /// cleanly past the top/bottom borders instead of drawing a flat horizontal line along the edge.
    func unclampedY(forGainDb gainDb: Double) -> CGFloat {
        guard size.height > 0 else { return 0 }
        let maxDb = visualMaxDb
        let norm = (maxDb - gainDb) / (2.0 * maxDb)
        let rawY = CGFloat(norm) * size.height
        let offscreenLimit = size.height * 4.0
        return rawY.clamped(to: (-offscreenLimit)...(size.height + offscreenLimit))
    }

    func gainDb(forY y: CGFloat) -> Double {
        guard size.height > 0 else { return 0 }
        let maxVisual = visualMaxDb
        let norm = Double((y / size.height).clamped(to: 0...1))
        let rawDb = maxVisual - norm * (2.0 * maxVisual)
        let lowerBound = max(-scaleRange.rawValue, EQConstraints.minGainDb)
        let upperBound = min(scaleRange.rawValue, EQConstraints.maxGainDb)
        return Self.roundToTenth(rawDb).clamped(to: lowerBound...upperBound)
    }

    func y(forSpectrumDb db: Double, minDb: Double = -90.0, maxDb: Double = 0.0) -> CGFloat {
        guard size.height > 0, maxDb > minDb else { return size.height }
        let clamped = db.clamped(to: minDb...maxDb)
        let norm = (maxDb - clamped) / (maxDb - minDb)
        return CGFloat(norm) * size.height
    }

    func logFrequencies(sampleCount: Int) -> [Double] {
        guard sampleCount > 1 else { return [visualMinFreqHz] }
        return (0..<sampleCount).map { idx in
            let t = Double(idx) / Double(sampleCount - 1)
            return pow(10.0, visualLogMin + t * visualLogSpan)
        }
    }

    /// Generates a high-density log-spaced frequency grid refined around all band centers so narrow high-Q
    /// filters (e.g. Notch) and sharp intersections render smoothly without polygonal kinks.
    func adaptiveCurveFrequencies(baseCount: Int? = nil, bands: [EQBand]) -> [Double] {
        let resolvedBaseCount = baseCount ?? max(1400, Int(ceil(size.width * 1.6)))
        var freqs = logFrequencies(sampleCount: resolvedBaseCount)
        let localFactors: [Double] = [
            0.0,
            -0.006, 0.006,
            -0.018, 0.018,
            -0.04, 0.04,
            -0.08, 0.08,
            -0.15, 0.15,
            -0.26, 0.26,
            -0.45, 0.45,
            -0.75, 0.75,
            -1.2, 1.2
        ]

        let minF = visualMinFreqHz
        let maxF = visualMaxFreqHz
        for band in bands {
            let safeQ = max(band.q, 0.5)
            for factor in localFactors {
                let candidate = band.frequencyHz * pow(2.0, factor / safeQ)
                if candidate >= minF && candidate <= maxF {
                    freqs.append(candidate)
                }
            }
        }

        freqs.sort()
        return freqs
    }

    static func roundToTenth(_ value: Double) -> Double {
        let rounded = (value * 10.0).rounded() / 10.0
        return rounded == 0 ? 0.0 : rounded
    }

    static let gridFrequenciesHz: [(hz: Double, label: String?)] = [
        (20, "20"),
        (30, "30"),
        (40, nil),
        (50, "50"),
        (60, nil),
        (70, nil),
        (80, nil),
        (90, nil),
        (100, "100"),
        (200, "200"),
        (300, "300"),
        (400, nil),
        (500, "500"),
        (600, nil),
        (700, nil),
        (800, nil),
        (900, nil),
        (1000, "1k"),
        (2000, "2k"),
        (3000, "3k"),
        (4000, nil),
        (5000, "5k"),
        (6000, nil),
        (7000, nil),
        (8000, nil),
        (9000, nil),
        (10000, "10k"),
        (20000, "20k")
    ]
}

enum EQPalette {
    static let bandColors: [Color] = [
        Color(red: 1.00, green: 0.72, blue: 0.22), // Amber / Gold (Pro-Q classic)
        Color(red: 0.27, green: 0.78, blue: 0.98), // Cyan
        Color(red: 0.42, green: 0.90, blue: 0.56), // Mint Green
        Color(red: 0.96, green: 0.45, blue: 0.62), // Rose
        Color(red: 0.68, green: 0.54, blue: 1.00), // Violet
        Color(red: 1.00, green: 0.49, blue: 0.28), // Coral
        Color(red: 0.95, green: 0.87, blue: 0.34), // Sun Yellow
        Color(red: 0.34, green: 0.64, blue: 1.00)  // Sky Blue
    ]

    static func color(forBandIndex index: Int) -> Color {
        bandColors[index % bandColors.count]
    }

    static func formatFrequency(_ hz: Double) -> String {
        if hz >= 10_000 {
            return String(format: "%.1f kHz", hz / 1000.0)
        } else if hz >= 1000 {
            return String(format: "%.2f kHz", hz / 1000.0)
        } else {
            return String(format: "%.1f Hz", hz)
        }
    }

    static func formatGain(_ db: Double) -> String {
        let normalized = abs(db) < 0.05 ? 0.0 : db
        return String(format: "%+.1f dB", normalized)
    }

    static func formatQ(_ q: Double) -> String {
        q >= 10.0 ? String(format: "%.1f", q) : String(format: "%.2f", q)
    }

    static func parseDecimalInput(_ raw: String) -> Double? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }

    static func parseDecibelInput(_ raw: String) -> Double? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }

    static func parseFrequencyInput(_ raw: String) -> Double? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
            .lowercased()
        let isKilo = trimmed.contains("k")
        let numericPart = trimmed
            .replacingOccurrences(of: "khz", with: "")
            .replacingOccurrences(of: "hz", with: "")
            .replacingOccurrences(of: "k", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let value = Double(numericPart), value.isFinite else { return nil }
        let scaled = isKilo ? value * 1000.0 : value
        return scaled.isFinite ? scaled : nil
    }
}
