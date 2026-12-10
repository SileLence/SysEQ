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

        // Edge nodes at 20 Hz and 20 kHz sit symmetrically inside the frame while curves span 0...width.
        let leftEdgeX = space.x(for: 20.0)
        let rightEdgeX = space.x(for: 20_000.0)
        XCTAssertGreaterThanOrEqual(leftEdgeX, 14.0)
        XCTAssertLessThanOrEqual(rightEdgeX, space.size.width - 14.0)
        XCTAssertEqual(leftEdgeX, space.size.width - rightEdgeX, accuracy: 0.01)

        let fullFreqs = space.logFrequencies(sampleCount: 360)
        XCTAssertEqual(space.x(for: fullFreqs.first!), 0.0, accuracy: 0.01)
        XCTAssertEqual(space.x(for: fullFreqs.last!), space.size.width, accuracy: 0.01)

        for gain in [-12.0, -4.0, 0.0, 5.3, 12.0] {
            let y = space.y(forGainDb: gain)
            let decoded = space.gainDb(forY: y)
            XCTAssertEqual(decoded, gain, accuracy: 0.1)
        }
        XCTAssertGreaterThanOrEqual(space.y(forGainDb: 12.0), 12.0)
        XCTAssertLessThanOrEqual(space.y(forGainDb: -12.0), space.size.height - 12.0)
        XCTAssertGreaterThan(space.unclampedY(forGainDb: -24.0), space.size.height)
        XCTAssertLessThan(space.unclampedY(forGainDb: 24.0), 0.0)

        XCTAssertEqual(EQPalette.parseFrequencyInput("1.24k"), 1240.0)
        XCTAssertEqual(EQPalette.parseDecibelInput("-4,3 dB"), -4.3)
        XCTAssertEqual(EQCoordinateSpace.roundToTenth(-0.04).sign, .plus)
        XCTAssertEqual(EQPalette.formatGain(-0.04), "+0.0 dB")
        XCTAssertEqual(EQPalette.formatGain(-0.0), "+0.0 dB")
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
        XCTAssertEqual(EQFilterType.lowCut.displayName, "Low Cut")
        XCTAssertEqual(EQFilterType.highCut.displayName, "High Cut")

        // Smart default filter type by frequency zone (20 Hz - 20 kHz symmetric layout)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 25.0), .lowCut)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 30.0), .lowCut)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 45.0), .lowShelf)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 60.0), .lowShelf)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 1000.0), .bell)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 7000.0), .bell)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 10_000.0), .highShelf)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 14_000.0), .highShelf)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 15_000.0), .highCut)
        XCTAssertEqual(EQFilterType.defaultType(forFrequencyHz: 20_000.0), .highCut)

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

    // MARK: - Regression Tests for DSP & Analyzer Fixes

    func testNaNAndInfInputRecovery() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let config = EQConfiguration(bands: [
            EQBand(type: .lowCut, frequencyHz: 40.0, q: EQConstraints.defaultQ, slope: .db24),
            EQBand(type: .bell, frequencyHz: 1000.0, gainDb: 6.0, q: 4.0)
        ])
        processor.apply(config)

        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        left[10] = .nan
        right[10] = .infinity
        left[20] = -.infinity
        right[20] = .nan

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                processor.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 512)
            }
        }

        XCTAssertTrue(left.allSatisfy(\.isFinite), "Left output contained non-finite samples after NaN/Inf input")
        XCTAssertTrue(right.allSatisfy(\.isFinite), "Right output contained non-finite samples after NaN/Inf input")

        // Filter must still work cleanly afterwards without reset
        let gainAt1k = measureSineGainDb(processor: processor, frequencyHz: 1000.0)
        XCTAssertEqual(gainAt1k, 6.0, accuracy: 0.15)
    }

    func testHighQFrequencySweepStaysBounded() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let bandID = UUID()
        let startBand = EQBand(id: bandID, type: .bell, frequencyHz: 4000.0, gainDb: 18.0, q: 40.0)
        let endBand = EQBand(id: bandID, type: .bell, frequencyHz: 40.0, gainDb: 18.0, q: 40.0)

        processor.apply(EQConfiguration(bands: [startBand]))
        processor.reset()

        let phaseInc = 2.0 * Double.pi * 4000.0 / defaultSampleRate
        var sampleIndex = 0
        var warmupL = [Float](repeating: 0, count: 16_384)
        var warmupR = [Float](repeating: 0, count: 16_384)
        for i in 0..<warmupL.count {
            let s = Float(0.5 * sin(phaseInc * Double(sampleIndex)))
            warmupL[i] = s
            warmupR[i] = s
            sampleIndex += 1
        }
        let warmupCount = UInt32(warmupL.count)
        warmupL.withUnsafeMutableBufferPointer { lBuf in
            warmupR.withUnsafeMutableBufferPointer { rBuf in
                processor.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: warmupCount)
            }
        }

        // Trigger downward sweep from 4 kHz to 40 Hz
        processor.apply(EQConfiguration(bands: [endBand]))
        var sweepL = [Float](repeating: 0, count: 4800)
        var sweepR = [Float](repeating: 0, count: 4800)
        for i in 0..<sweepL.count {
            let s = Float(0.5 * sin(phaseInc * Double(sampleIndex)))
            sweepL[i] = s
            sweepR[i] = s
            sampleIndex += 1
        }
        let sweepCount = UInt32(sweepL.count)
        sweepL.withUnsafeMutableBufferPointer { lBuf in
            sweepR.withUnsafeMutableBufferPointer { rBuf in
                processor.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: sweepCount)
            }
        }

        let maxAbs = sweepL.map { abs(Double($0)) }.max() ?? 0.0
        let peakGainDb = 20.0 * log10(max(maxAbs, 1e-12) / 0.5)
        // Expected max steady gain is +18 dB; SVF stays bounded (TDF-II previously spiked > +30 dB).
        XCTAssertLessThan(peakGainDb, 19.5, "Sweep transient exceeded filter nominal boost: \(peakGainDb) dB")
    }

    func testChannelAwareMagnitudeResponse() {
        let config = EQConfiguration(bands: [
            EQBand(type: .bell, frequencyHz: 1000.0, gainDb: 6.0, q: 1.5, channelMode: .left),
            EQBand(type: .bell, frequencyHz: 1000.0, gainDb: -6.0, q: 1.5, channelMode: .right)
        ])

        let leftResp = EQDSPProcessor.magnitudeResponse(
            for: config,
            channel: .left,
            sampleRate: defaultSampleRate,
            frequenciesHz: [1000.0]
        )
        let rightResp = EQDSPProcessor.magnitudeResponse(
            for: config,
            channel: .right,
            sampleRate: defaultSampleRate,
            frequenciesHz: [1000.0]
        )

        XCTAssertEqual(leftResp[0], 6.0, accuracy: 0.05)
        XCTAssertEqual(rightResp[0], -6.0, accuracy: 0.05)
    }

    func test18dBOctShelfButterworthAccuracy() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let shelf = EQBand(
            type: .lowShelf,
            frequencyHz: 1000.0,
            gainDb: 12.0,
            q: EQConstraints.defaultQ,
            slope: .db18
        )
        let config = EQConfiguration(bands: [shelf])
        processor.apply(config)

        let probes = [50.0, 500.0, 1000.0, 2000.0, 10_000.0]
        let predicted = EQDSPProcessor.magnitudeResponse(for: config, sampleRate: defaultSampleRate, frequenciesHz: probes)

        // Exact Butterworth 3rd-order shelf midpoint at f0 is +6.0 dB and strictly monotonic.
        XCTAssertEqual(predicted[2], 6.0, accuracy: 0.05)
        for i in 0..<(predicted.count - 1) {
            XCTAssertGreaterThanOrEqual(predicted[i], predicted[i + 1] - 1e-6)
        }

        for (idx, freq) in probes.enumerated() {
            processor.reset()
            let measured = measureSineGainDb(processor: processor, frequencyHz: freq)
            XCTAssertEqual(measured, predicted[idx], accuracy: 0.15, "18 dB/oct shelf mismatch at \(freq) Hz")
        }
    }

    func testStackedNotchesMagnitudeDoesNotUnderflowToInf() {
        let notches = (0..<16).map { _ in
            EQBand(type: .notch, frequencyHz: 1000.0, q: 10.0)
        }
        let mags = EQDSPProcessor.magnitudeResponse(
            for: EQConfiguration(bands: notches),
            sampleRate: defaultSampleRate,
            frequenciesHz: [1000.0]
        )
        XCTAssertTrue(mags[0].isFinite, "Stacked notches underflowed to non-finite dB: \(mags[0])")
        XCTAssertLessThan(mags[0], -100.0)
    }

    func testBandDeletionByIDDoesNotDisturbRemainingBand() {
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        let bandA = EQBand(type: .bell, frequencyHz: 120.0, gainDb: 10.0, q: 2.0)
        let bandB = EQBand(type: .bell, frequencyHz: 1000.0, gainDb: -6.0, q: 2.0)

        processor.apply(EQConfiguration(bands: [bandA, bandB]))
        processor.reset()

        // Warm up steady state with both bands
        _ = measureSineGainDb(processor: processor, frequencyHz: 1000.0, warmupFrames: 4096, measureFrames: 4096)

        // Delete bandA so bandB shifts from index 1 to index 0
        processor.apply(EQConfiguration(bands: [bandB]))
        let measured = measureSineGainDb(processor: processor, frequencyHz: 1000.0, warmupFrames: 2048, measureFrames: 8192)
        XCTAssertEqual(measured, -6.0, accuracy: 0.1)
    }

    func testSpectrumAnalyzer0dBFSCalibrationAndAntiPhase() {
        let sampleRate = 48_000.0
        let fftSize = 8192
        // Exact FFT bin near 1000 Hz so there is zero spectral scalloping loss.
        let binIndex = round(1000.0 * Double(fftSize) / sampleRate)
        let exactFreq = binIndex * sampleRate / Double(fftSize)

        let analyzer = SpectrumAnalyzer(fftSize: fftSize)
        analyzer.tiltDbPerOctave = 0.0

        var left = [Float](repeating: 0, count: fftSize)
        var right = [Float](repeating: 0, count: fftSize)
        let inc = 2.0 * Double.pi * exactFreq / sampleRate
        for i in 0..<fftSize {
            let s = Float(sin(inc * Double(i)))
            left[i] = s
            right[i] = -s // Anti-phase stereo: mono mix 0.5*(L+R) would cancel to -inf!
        }

        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                analyzer.pushPreAudio(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: UInt32(fftSize))
                analyzer.pushPostAudio(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: UInt32(fftSize))
            }
        }

        let probeFreqs = [exactFreq * 0.5, exactFreq, exactFreq * 2.0]
        var frame = analyzer.sampleAndCompute(sampleRate: sampleRate, frequenciesHz: probeFreqs)
        for _ in 0..<25 {
            frame = analyzer.sampleAndCompute(sampleRate: sampleRate, frequenciesHz: probeFreqs)
        }

        XCTAssertTrue(frame.hasSignal)
        // With 3-tap spatial smoothing (0.25, 0.50, 0.25) across wide probe spacing, wait:
        // use dense spacing around exactFreq so neighbor bins also see the Hann main lobe or check raw calibration!
        // Instead verify closely spaced probes right around exactFreq.
        let analyzerDense = SpectrumAnalyzer(fftSize: fftSize)
        analyzerDense.tiltDbPerOctave = 0.0
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                analyzerDense.pushPreAudio(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: UInt32(fftSize))
                analyzerDense.pushPostAudio(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: UInt32(fftSize))
            }
        }
        // 5 identical probes ensure index 2 and its 3-tap spatial neighbors (1, 3) all evaluate the exact bin.
        let denseProbes = Array(repeating: exactFreq, count: 5)
        var denseFrame = analyzerDense.sampleAndCompute(sampleRate: sampleRate, frequenciesHz: denseProbes)
        for _ in 0..<25 {
            denseFrame = analyzerDense.sampleAndCompute(sampleRate: sampleRate, frequenciesHz: denseProbes)
        }
        // 0 dBFS anti-phase stereo sine must calibrate right at 0.0 dBFS (not +4.26 dBFS, and not cancelled!).
        XCTAssertEqual(denseFrame.preDb[2], 0.0, accuracy: 0.05)
        XCTAssertEqual(denseFrame.postDb[2], 0.0, accuracy: 0.05)
    }

    func testMatchedHighCutAndLowCutSymmetryAt20HzAnd20kHz() {
        let lowCut6 = EQBand(type: .lowCut, frequencyHz: 20.0, q: EQConstraints.defaultQ, slope: .db6)
        let highCut6 = EQBand(type: .highCut, frequencyHz: 20_000.0, q: EQConstraints.defaultQ, slope: .db6)

        let lcMags = EQDSPProcessor.bandMagnitudeResponse(
            for: lowCut6,
            sampleRate: defaultSampleRate,
            frequenciesHz: [20.0, 40.0, 80.0]
        )
        let hcMags = EQDSPProcessor.bandMagnitudeResponse(
            for: highCut6,
            sampleRate: defaultSampleRate,
            frequenciesHz: [20_000.0, 10_000.0, 5_000.0]
        )

        // Both hit exact -3.01 dB at cutoff and match symmetrically 1 & 2 octaves into the passband (2x OS eliminates Nyquist cramping).
        XCTAssertEqual(lcMags[0], -3.01, accuracy: 0.05)
        XCTAssertEqual(hcMags[0], -3.01, accuracy: 0.05)
        XCTAssertEqual(hcMags[1], lcMags[1], accuracy: 0.05)
        XCTAssertEqual(hcMags[2], lcMags[2], accuracy: 0.02)

        // Verify High Cut 12 dB/oct @ 20 kHz keeps falling smoothly past 20 kHz with no Nyquist flattening.
        let highCut12 = EQBand(type: .highCut, frequencyHz: 20_000.0, q: EQConstraints.defaultQ, slope: .db12)
        let hc12Mags = EQDSPProcessor.bandMagnitudeResponse(
            for: highCut12,
            sampleRate: defaultSampleRate,
            frequenciesHz: [20_000.0, 22_000.0, 22_700.0]
        )
        XCTAssertEqual(hc12Mags[0], -3.010, accuracy: 0.02)
        XCTAssertEqual(hc12Mags[1], -3.917, accuracy: 0.05)
        XCTAssertEqual(hc12Mags[2], -4.248, accuracy: 0.05)

        // All Butterworth slopes (6..48 dB/oct) at 20 kHz have exact -3.01 dB cutoff and zero passband bump.
        let passbandProbes = [100.0, 1000.0, 5000.0, 10_000.0, 15_000.0, 18_000.0, 20_000.0]
        for slope in EQSlope.allCases {
            let hc = EQBand(type: .highCut, frequencyHz: 20_000.0, q: EQConstraints.defaultQ, slope: slope)
            let mags = EQDSPProcessor.bandMagnitudeResponse(
                for: hc,
                sampleRate: defaultSampleRate,
                frequenciesHz: passbandProbes
            )
            XCTAssertEqual(mags.last ?? 0.0, -3.01, accuracy: 0.05, "20 kHz cutoff error for \(slope.displayName)")
            for mag in mags {
                XCTAssertLessThanOrEqual(mag, 0.02, "Unexpected passband bump for \(slope.displayName): \(mag) dB")
            }
        }

        // Verify audio-thread 2x oversampled processing matches the predicted curve up to 22 kHz on 48 kHz SR.
        let processor = EQDSPProcessor(sampleRate: defaultSampleRate)
        processor.apply(EQConfiguration(bands: [highCut12]))
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 20_000.0), hc12Mags[0], accuracy: 0.05)
        processor.reset()
        XCTAssertEqual(measureSineGainDb(processor: processor, frequencyHz: 22_000.0), hc12Mags[1], accuracy: 0.05)
    }

    func testOversamplingPassbandFlatnessAndHighSampleRateBypass() {
        // 1. Flat EQ through 2x oversampler must have 0.0 dB passband across 20 Hz .. 20 kHz at 44.1 & 48 kHz.
        for sr in [44_100.0, 48_000.0] {
            let processor = EQDSPProcessor(sampleRate: sr)
            processor.apply(EQConfiguration(bands: []))
            for freq in [20.0, 1000.0, 10_000.0, 20_000.0] {
                processor.reset()
                let gain = measureSineGainDb(processor: processor, frequencyHz: freq, sampleRate: sr)
                XCTAssertEqual(gain, 0.0, accuracy: 0.03, "Oversampler passband ripple at \(freq) Hz (\(sr) Hz SR)")
            }
        }

        // 2. Live switching between 48 kHz (2x OS), 96 kHz (1x), 192 kHz (1x), and back to 48 kHz (2x OS).
        let processor = EQDSPProcessor(sampleRate: 48_000.0)
        let hc12 = EQBand(type: .highCut, frequencyHz: 20_000.0, q: EQConstraints.defaultQ, slope: .db12)
        processor.apply(EQConfiguration(bands: [hc12]))

        for sr in [48_000.0, 96_000.0, 192_000.0, 48_000.0] {
            processor.setSampleRate(sr)
            processor.reset()
            let gainAt20k = measureSineGainDb(
                processor: processor,
                frequencyHz: 20_000.0,
                sampleRate: sr,
                warmupFrames: 16_384,
                measureFrames: 16_384
            )
            XCTAssertEqual(gainAt20k, -3.01, accuracy: 0.08, "High Cut 20 kHz mismatch at \(sr) Hz")
        }
    }

    func testMatchedBellAndHighShelfBoostCutDuality() {
        let probes = [50.0, 500.0, 2000.0, 8000.0, 12_000.0, 16_000.0, 20_000.0]

        // Bell +30 dB and -30 dB at 16 kHz must hit exact ±30 dB and cancel to 0 dB across the spectrum.
        let bellBoost = EQBand(type: .bell, frequencyHz: 16_000.0, gainDb: 30.0, q: 4.0)
        let bellCut = EQBand(type: .bell, frequencyHz: 16_000.0, gainDb: -30.0, q: 4.0)
        let boostAt16k = EQDSPProcessor.bandMagnitudeResponse(for: bellBoost, sampleRate: defaultSampleRate, frequenciesHz: [16_000.0])[0]
        let cutAt16k = EQDSPProcessor.bandMagnitudeResponse(for: bellCut, sampleRate: defaultSampleRate, frequenciesHz: [16_000.0])[0]
        XCTAssertEqual(boostAt16k, 30.0, accuracy: 0.05)
        XCTAssertEqual(cutAt16k, -30.0, accuracy: 0.05)

        let bellSum = EQDSPProcessor.magnitudeResponse(
            for: EQConfiguration(bands: [bellBoost, bellCut]),
            sampleRate: defaultSampleRate,
            frequenciesHz: probes
        )
        for (idx, db) in bellSum.enumerated() {
            XCTAssertEqual(db, 0.0, accuracy: 1e-4, "Bell duality mismatch at \(probes[idx]) Hz")
        }

        // High Shelf +24 dB and -24 dB at 12 kHz (12 & 24 dB/oct) must cancel cleanly and hit exact midpoint.
        for slope in [EQSlope.db12, EQSlope.db24] {
            let hsBoost = EQBand(type: .highShelf, frequencyHz: 12_000.0, gainDb: 24.0, q: EQConstraints.defaultQ, slope: slope)
            let hsCut = EQBand(type: .highShelf, frequencyHz: 12_000.0, gainDb: -24.0, q: EQConstraints.defaultQ, slope: slope)
            let midBoost = EQDSPProcessor.bandMagnitudeResponse(for: hsBoost, sampleRate: defaultSampleRate, frequenciesHz: [12_000.0])[0]
            let midCut = EQDSPProcessor.bandMagnitudeResponse(for: hsCut, sampleRate: defaultSampleRate, frequenciesHz: [12_000.0])[0]
            XCTAssertEqual(midBoost, 12.0, accuracy: 0.05)
            XCTAssertEqual(midCut, -12.0, accuracy: 0.05)

            let hsSum = EQDSPProcessor.magnitudeResponse(
                for: EQConfiguration(bands: [hsBoost, hsCut]),
                sampleRate: defaultSampleRate,
                frequenciesHz: probes
            )
            for (idx, db) in hsSum.enumerated() {
                XCTAssertEqual(db, 0.0, accuracy: 1e-4, "High Shelf \(slope.displayName) duality mismatch at \(probes[idx]) Hz")
            }
        }
    }
}
