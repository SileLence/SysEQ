import XCTest
@testable import SysEQ

final class SysEQDSPTests: XCTestCase {
    private let defaultSampleRate = 48_000.0

    // MARK: - Shared Signal Helpers

    private func measureSineGainDb(
        processor: EQDSPProcessor,
        frequencyHz: Double,
        sampleRate: Double = 48_000.0,
        warmupFrames: Int = 16_384,
        measureFrames: Int = 16_384,
        channel: EQChannelMode = .left
    ) -> Double {
        let totalFrames = warmupFrames + measureFrames
        var left = [Float](repeating: 0, count: totalFrames)
        var right = [Float](repeating: 0, count: totalFrames)
        let phaseInc = 2.0 * Double.pi * frequencyHz / sampleRate

        for i in 0..<totalFrames {
            let sample = Float(0.5 * sin(phaseInc * Double(i)))
            left[i] = sample
            right[i] = sample
        }

        let inputRMS = rms(of: left, range: warmupFrames..<totalFrames)

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                processor.processStereo(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: UInt32(totalFrames)
                )
            }
        }

        let targetBuffer = (channel == .right) ? right : left
        let outputRMS = rms(of: targetBuffer, range: warmupFrames..<totalFrames)
        return 20.0 * log10(max(outputRMS, 1e-12) / max(inputRMS, 1e-12))
    }

    private func rms(of samples: [Float], range: Range<Int>) -> Double {
        var sumSq = 0.0
        for idx in range {
            let v = Double(samples[idx])
            sumSq += v * v
        }
        return sqrt(sumSq / Double(range.count))
    }

    // MARK: - Filter Accuracy Tests

    func testBellCutAt124HzMatchesTargetGain() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let band = EQBand(
            type: .bell,
            frequencyHz: 124.0,
            gainDb: -4.0,
            q: 4.0
        )
        processor.apply(EQConfiguration(bands: [band]))

        let gainAt124 = measureSineGainDb(processor: processor, frequencyHz: 124.0)
        XCTAssertEqual(gainAt124, -4.0, accuracy: 0.05)

        processor.reset()
        let gainAt1000 = measureSineGainDb(processor: processor, frequencyHz: 1000.0)
        XCTAssertEqual(gainAt1000, 0.0, accuracy: 0.05)
    }

    func testBellBoost01dBPrecision() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let band = EQBand(
            type: .bell,
            frequencyHz: 1000.0,
            gainDb: 5.3,
            q: 1.4
        )
        processor.apply(EQConfiguration(bands: [band]))

        let gainAt1000 = measureSineGainDb(processor: processor, frequencyHz: 1000.0)
        XCTAssertEqual(gainAt1000, 5.3, accuracy: 0.05)
    }

    func testLowAndHighShelves() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let lowShelf = EQBand(
            type: .lowShelf,
            frequencyHz: 120.0,
            gainDb: 6.0,
            q: EQConstraints.defaultQ,
            slope: .db12
        )
        processor.apply(EQConfiguration(bands: [lowShelf]))

        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 25.0), 6.0, accuracy: 0.2)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 120.0), 3.0, accuracy: 0.15)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 4000.0), 0.0, accuracy: 0.05)

        let lowShelf6dB = EQBand(
            type: .lowShelf,
            frequencyHz: 120.0,
            gainDb: -6.0,
            q: EQConstraints.defaultQ,
            slope: .db6
        )
        processor.apply(EQConfiguration(bands: [lowShelf6dB]))
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 120.0), -3.0, accuracy: 0.15)

        let highShelf = EQBand(
            type: .highShelf,
            frequencyHz: 6000.0,
            gainDb: -4.5,
            q: EQConstraints.defaultQ,
            slope: .db12
        )
        processor.apply(EQConfiguration(bands: [highShelf]))
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 16_000.0), -4.5, accuracy: 0.35)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 200.0), 0.0, accuracy: 0.05)
    }

    func testLowCutAndHighCutSlopes() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let cases: [(EQSlope, Double)] = [
            (.db6, -7.0),
            (.db12, -12.3),
            (.db18, -18.1),
            (.db24, -24.1),
            (.db36, -36.1),
            (.db48, -48.1)
        ]

        for (slope, expectedAt50Hz) in cases {
            let lowCut = EQBand(
                type: .lowCut,
                frequencyHz: 100.0,
                q: EQConstraints.defaultQ,
                slope: slope
            )
            processor.apply(EQConfiguration(bands: [lowCut]))
            processor.reset()

            let gainAtCutoff = measureSineGainDb(processor: processor, frequencyHz: 100.0)
            XCTAssertEqual(gainAtCutoff, -3.01, accuracy: 0.2, "Cutoff mismatch for \(slope.displayName)")

            processor.reset()
            let gainOneOctaveBelow = measureSineGainDb(processor: processor, frequencyHz: 50.0)
            XCTAssertEqual(gainOneOctaveBelow, expectedAt50Hz, accuracy: 0.8, "Slope mismatch for \(slope.displayName)")

            // Passband well above cutoff should remain flat 0.0 dB (no unintended resonance bump)
            processor.reset()
            let passbandGain = measureSineGainDb(processor: processor, frequencyHz: 1000.0)
            XCTAssertEqual(passbandGain, 0.0, accuracy: 0.15, "Passband mismatch for \(slope.displayName)")
        }

        let highCut = EQBand(
            type: .highCut,
            frequencyHz: 2000.0,
            q: EQConstraints.defaultQ,
            slope: .db24
        )
        processor.apply(EQConfiguration(bands: [highCut]))
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 2000.0), -3.01, accuracy: 0.2)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 4000.0), -24.1, accuracy: 1.0)
    }

    func testNotchAndTiltShelf() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)

        let notch = EQBand(type: .notch, frequencyHz: 124.0, q: 10.0)
        processor.apply(EQConfiguration(bands: [notch]))
        XCTAssertLessThan(measureSineGainDb(processor: processor, frequencyHz: 124.0), -35.0)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 1000.0), 0.0, accuracy: 0.1)

        let tilt = EQBand(type: .tiltShelf, frequencyHz: 1000.0, gainDb: 6.0, q: EQConstraints.defaultQ)
        processor.apply(EQConfiguration(bands: [tilt]))
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 50.0), -3.0, accuracy: 0.2)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 1000.0), 0.0, accuracy: 0.1)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 16_000.0), 3.0, accuracy: 0.35)
    }

    // MARK: - Curve & Routing Tests

    func testMagnitudeResponseMatchesMeasuredSineGain() {
        let config = EQConfiguration(
            bands: [
                EQBand(type: .lowCut, frequencyHz: 30.0, q: EQConstraints.defaultQ, slope: .db18),
                EQBand(type: .bell, frequencyHz: 124.0, gainDb: -4.0, q: 4.0),
                EQBand(type: .highShelf, frequencyHz: 8000.0, gainDb: 2.5, q: EQConstraints.defaultQ, slope: .db12)
            ],
            isBypassed: false,
            preampDb: -1.5
        )
        let probeFrequencies = [60.0, 124.0, 500.0, 1000.0, 8000.0, 12_000.0]
        let predicted = EQDSPProcessor.magnitudeResponse(
            for: config,
            sampleRate: defaultSampleRate,
            frequenciesHz: probeFrequencies
        )

        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        processor.apply(config)

        for (index, freq) in probeFrequencies.enumerated() {
            processor.reset()
            let measured = measureSineGainDb(processor: processor, frequencyHz: freq)
            XCTAssertEqual(measured, predicted[index], accuracy: 0.15, "Mismatch at \(freq) Hz")
        }
    }

    func testChannelRoutingAndInterleavedProcessing() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let leftOnlyBand = EQBand(
            type: .bell,
            frequencyHz: 1000.0,
            gainDb: -12.0,
            q: 2.0,
            channelMode: .left
        )
        processor.apply(EQConfiguration(bands: [leftOnlyBand]))

        let leftGain = measureSineGainDb(processor: processor, frequencyHz: 1000.0, channel: .left)
        processor.reset()
        let rightGain = measureSineGainDb(processor: processor, frequencyHz: 1000.0, channel: .right)

        XCTAssertEqual(leftGain, -12.0, accuracy: 0.1)
        XCTAssertEqual(rightGain, 0.0, accuracy: 0.05)

        // Verify interleaved stereo processing path
        processor.reset()
        let frames = 24_000
        var interleaved = [Float](repeating: 0, count: frames * 2)
        let phaseInc = 2.0 * Double.pi * 1000.0 / defaultSampleRate
        for i in 0..<frames {
            let s = Float(0.5 * sin(phaseInc * Double(i)))
            interleaved[i * 2] = s
            interleaved[i * 2 + 1] = s
        }

        interleaved.withUnsafeMutableBufferPointer { buf in
            processor.processInterleavedStereo(buf.baseAddress!, frameCount: UInt32(frames))
        }

        let leftSlice = stride(from: 16_000 * 2, to: frames * 2, by: 2).map { interleaved[$0] }
        let rightSlice = stride(from: 16_000 * 2 + 1, to: frames * 2, by: 2).map { interleaved[$0] }
        let leftRms = rms(of: leftSlice, range: 0..<leftSlice.count)
        let rightRms = rms(of: rightSlice, range: 0..<rightSlice.count)
        let deltaDb = 20.0 * log10(leftRms / rightRms)
        XCTAssertEqual(deltaDb, -12.0, accuracy: 0.1)
    }

    func testPreampAndBypass() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let band = EQBand(type: .bell, frequencyHz: 1000.0, gainDb: -12.0, q: 1.5)

        processor.apply(EQConfiguration(bands: [band], isBypassed: false, preampDb: -3.5))
        let attenuated = measureSineGainDb(processor: processor, frequencyHz: 1000.0)
        XCTAssertEqual(attenuated, -15.5, accuracy: 0.1)

        processor.apply(EQConfiguration(bands: [band], isBypassed: true, preampDb: -3.5))
        // Process enough frames for bypass crossfade to settle cleanly
        _ = measureSineGainDb(processor: processor, frequencyHz: 1000.0, warmupFrames: 8_192, measureFrames: 8_192)
        let bypassedGain = measureSineGainDb(processor: processor, frequencyHz: 1000.0)
        XCTAssertEqual(bypassedGain, 0.0, accuracy: 0.05)
    }

    func testSampleRateChangeMaintainsTargetCenterFrequency() {
        let processor = EQDSPProcessor(sampleRate: 48_000.0)
        let band = EQBand(type: .bell, frequencyHz: 124.0, gainDb: -4.0, q: 4.0)
        processor.apply(EQConfiguration(bands: [band]))

        processor.setSampleRate(96_000.0)
        let gainAt96k = measureSineGainDb(
            processor: processor,
            frequencyHz: 124.0,
            sampleRate: 96_000.0,
            warmupFrames: 32_768,
            measureFrames: 32_768
        )
        XCTAssertEqual(gainAt96k, -4.0, accuracy: 0.1)
    }

    // MARK: - Coordinate Space & Persistence Tests

    func testCoordinateSpaceRoundTripAndPrecision() {
        let space = EQCoordinateSpace(size: CGSize(width: 1000, height: 400), scaleRange: .db12)

        for freq in [20.0, 124.0, 1000.0, 8500.0, 20_000.0] {
            let x = space.x(for: freq)
            let decoded = space.frequency(forX: x)
            XCTAssertEqual(decoded, freq, accuracy: 0.05)
        }

        for gain in [-12.0, -4.0, 0.0, 5.3, 12.0] {
            let y = space.y(forGainDb: gain)
            let decoded = space.gainDb(forY: y)
            XCTAssertEqual(decoded, gain, accuracy: 0.1)
        }

        XCTAssertEqual(EQPalette.parseFrequencyInput("1.24k"), 1240.0)
        XCTAssertEqual(EQPalette.parseDecibelInput("-4,3 dB"), -4.3)
    }

    func testPersistenceRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = EQPersistence(baseDirectory: tempDir)
        let config = EQConfiguration(
            bands: [EQBand(type: .bell, frequencyHz: 124.0, gainDb: -4.2, q: 4.5)],
            isBypassed: false,
            preampDb: -1.2
        )
        let state = PersistedAppState(
            configuration: config,
            scaleRange: .db18,
            selectedOutputDeviceUID: "test-uid",
            autoStartEngine: false
        )
        persistence.saveState(state)
        XCTAssertEqual(persistence.loadState(), state)

        let customPresets = [EQPreset(name: "Studio", configuration: config)]
        persistence.savePresets(customPresets)
        XCTAssertEqual(persistence.loadPresets(), customPresets)
    }

    func testSpectrumAnalyzerDetectsPrePostDifference() {
        let sampleRate = 48_000.0
        let analyzer = SpectrumAnalyzer(fftSize: 8192)
        let processor = EQDSPProcessor(sampleRate: sampleRate)
        processor.apply(EQConfiguration(bands: [
            EQBand(type: .bell, frequencyHz: 124.0, gainDb: -4.0, q: 4.0)
        ]))

        let totalFrames = 16_384
        var left = [Float](repeating: 0, count: totalFrames)
        var right = [Float](repeating: 0, count: totalFrames)
        let inc124 = 2.0 * Double.pi * 124.0 / sampleRate
        let inc1000 = 2.0 * Double.pi * 1000.0 / sampleRate

        for i in 0..<totalFrames {
            let sample = Float(0.35 * sin(inc124 * Double(i)) + 0.35 * sin(inc1000 * Double(i)))
            left[i] = sample
            right[i] = sample
        }

        // Feed steady-state tail into Pre, process EQ, and feed Post.
        let tailOffset = 8192
        let tailFrames = UInt32(totalFrames - tailOffset)
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                analyzer.pushPreAudio(left: lBuf.baseAddress! + tailOffset, right: rBuf.baseAddress! + tailOffset, frameCount: tailFrames)
                processor.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: UInt32(totalFrames))
                analyzer.pushPostAudio(left: lBuf.baseAddress! + tailOffset, right: rBuf.baseAddress! + tailOffset, frameCount: tailFrames)
            }
        }

        let space = EQCoordinateSpace(size: CGSize(width: 1000, height: 500), scaleRange: .db12)
        let probeFreqs = space.logFrequencies(sampleCount: 360)
        let idx124 = probeFreqs.enumerated().min(by: { abs($0.element - 124.0) < abs($1.element - 124.0) })!.offset
        let idx1000 = probeFreqs.enumerated().min(by: { abs($0.element - 1000.0) < abs($1.element - 1000.0) })!.offset

        var settled = analyzer.sampleAndCompute(sampleRate: sampleRate, frequenciesHz: probeFreqs)
        XCTAssertTrue(settled.hasSignal)
        XCTAssertEqual(settled.preDb.count, probeFreqs.count)
        XCTAssertEqual(settled.postDb.count, probeFreqs.count)

        for _ in 0..<25 {
            settled = analyzer.sampleAndCompute(sampleRate: sampleRate, frequenciesHz: probeFreqs)
        }

        let delta124 = settled.postDb[idx124] - settled.preDb[idx124]
        let delta1000 = settled.postDb[idx1000] - settled.preDb[idx1000]
        XCTAssertEqual(delta124, -4.0, accuracy: 0.4)
        XCTAssertEqual(delta1000, 0.0, accuracy: 0.2)
    }

    func testAdaptiveCurveFrequenciesCapturesHighQNotchDepth() {
        let space = EQCoordinateSpace(size: CGSize(width: 1000, height: 500), scaleRange: .db12)
        for testFreq in [193.8, 203.2, 124.7] {
            let notch = EQBand(type: .notch, frequencyHz: testFreq, q: 40.0)
            let freqs = space.adaptiveCurveFrequencies(bands: [notch])
            let mags = EQDSPProcessor.bandMagnitudeResponse(
                for: notch,
                sampleRate: defaultSampleRate,
                frequenciesHz: freqs
            )
            let minDb = mags.min() ?? 0.0
            XCTAssertLessThan(minDb, -40.0, "Notch depth should remain consistent at \(testFreq) Hz")
        }
    }

    func testSlopeSteppingAndBandTypeNormalization() {
        XCTAssertEqual(EQSlope.db6.stepped(by: 1), .db12)
        XCTAssertEqual(EQSlope.db12.stepped(by: 1), .db18)
        XCTAssertEqual(EQSlope.db48.stepped(by: 1), .db48)
        XCTAssertEqual(EQSlope.db6.stepped(by: -1), .db6)

        let bell = EQBand(type: .bell, frequencyHz: 124.0, gainDb: -4.0, q: 4.0)
        let converted = bell.withFilterType(.lowCut)
        XCTAssertEqual(converted.type, .lowCut)
        XCTAssertEqual(converted.gainDb, 0.0)
        XCTAssertEqual(converted.q, EQConstraints.defaultQ, accuracy: 1e-6)
        XCTAssertEqual(EQFilterType.lowCut.displayName, "High Pass")
        XCTAssertEqual(EQFilterType.highCut.displayName, "Low Pass")

        // Pass filter resonance dB <-> Q round-trip
        XCTAssertEqual(EQBand.passResonanceDb(for: EQConstraints.defaultQ), 0.0, accuracy: 1e-6)
        for targetDb in [-6.0, 0.0, 3.0, 6.5] {
            let q = EQBand.passQ(forResonanceDb: targetDb)
            XCTAssertEqual(EQBand.passResonanceDb(for: q), targetDb, accuracy: 1e-4)
        }

        // Legacy removed Band Pass rawValue (6) decodes safely to .bell
        let legacyData = Data("6".utf8)
        let decoded = try? JSONDecoder().decode(EQFilterType.self, from: legacyData)
        XCTAssertEqual(decoded, .bell)
    }
}
