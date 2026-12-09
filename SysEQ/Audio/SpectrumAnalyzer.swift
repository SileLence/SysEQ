import Accelerate
import Foundation

struct SpectrumFrame: Equatable, Sendable {
    let preDb: [Double]
    let postDb: [Double]
    let hasSignal: Bool

    static let empty = SpectrumFrame(preDb: [], postDb: [], hasSignal: false)
}

/// Reusable single-channel vDSP real-time FFT analyzer backed by a lock-free C ring buffer.
private final class ChannelSpectrumFFT {
    let fftSize: Int
    let halfSize: Int
    let log2N: vDSP_Length

    private let ringBuffer: OpaquePointer
    private let fftSetup: FFTSetup
    private var slidingWindow: [Float]
    private var incomingScratch: [Float]
    private var windowedInput: [Float]
    private var hannWindow: [Float]
    private var magnitudesSq: [Float]
    private var smoothedDb: [Double] = []

    private let realPart: UnsafeMutablePointer<Float>
    private let imagPart: UnsafeMutablePointer<Float>

    static let floorDb: Double = -96.0
    private let attackCoeff: Double = 0.55
    private let releaseCoeff: Double = 0.16

    init(fftSize: Int = 8192) {
        self.fftSize = fftSize
        self.halfSize = fftSize / 2
        self.log2N = vDSP_Length(round(log2(Double(fftSize))))

        guard let rb = syseq_ringbuffer_create(UInt32(fftSize * 4)) else {
            fatalError("Failed to allocate SysEQRingBuffer")
        }
        self.ringBuffer = rb

        guard let setup = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) else {
            fatalError("Failed to allocate vDSP FFTSetup")
        }
        self.fftSetup = setup

        self.slidingWindow = [Float](repeating: 0, count: fftSize)
        self.incomingScratch = [Float](repeating: 0, count: fftSize * 2)
        self.windowedInput = [Float](repeating: 0, count: fftSize)
        self.hannWindow = [Float](repeating: 0, count: fftSize)
        self.magnitudesSq = [Float](repeating: 0, count: halfSize)

        self.realPart = UnsafeMutablePointer<Float>.allocate(capacity: halfSize)
        self.imagPart = UnsafeMutablePointer<Float>.allocate(capacity: halfSize)
        self.realPart.initialize(repeating: 0, count: halfSize)
        self.imagPart.initialize(repeating: 0, count: halfSize)

        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        syseq_ringbuffer_destroy(ringBuffer)
        vDSP_destroy_fftsetup(fftSetup)
        realPart.deinitialize(count: halfSize)
        imagPart.deinitialize(count: halfSize)
        realPart.deallocate()
        imagPart.deallocate()
    }

    func setEnabled(_ enabled: Bool) {
        syseq_ringbuffer_set_enabled(ringBuffer, enabled)
        if !enabled {
            reset()
        }
    }

    func reset() {
        syseq_ringbuffer_reset(ringBuffer)
        vDSP_vclr(&slidingWindow, 1, vDSP_Length(fftSize))
        if !smoothedDb.isEmpty {
            for i in smoothedDb.indices {
                smoothedDb[i] = Self.floorDb
            }
        }
    }

    /// Real-time audio thread entry point (lock-free, zero allocations).
    func pushStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: UInt32) {
        syseq_ringbuffer_write_mono_mix(ringBuffer, left, right, frameCount)
    }

    /// UI/main-thread FFT evaluation at the requested log-spaced display frequencies.
    func computeSpectrum(
        sampleRate: Double,
        frequenciesHz: [Double],
        tiltDbPerOctave: Double
    ) -> (magnitudesDb: [Double], hasSignal: Bool) {
        guard !frequenciesHz.isEmpty, sampleRate > 1000 else {
            return ([], false)
        }

        if smoothedDb.count != frequenciesHz.count {
            smoothedDb = [Double](repeating: Self.floorDb, count: frequenciesHz.count)
        }

        let readCount = incomingScratch.withUnsafeMutableBufferPointer { buf in
            Int(syseq_ringbuffer_read(ringBuffer, buf.baseAddress!, UInt32(buf.count)))
        }

        if readCount > 0 {
            if readCount >= fftSize {
                let start = readCount - fftSize
                slidingWindow.replaceSubrange(0..<fftSize, with: incomingScratch[start..<readCount])
            } else {
                let keepCount = fftSize - readCount
                slidingWindow.withUnsafeMutableBufferPointer { buf in
                    _ = memmove(buf.baseAddress!, buf.baseAddress! + readCount, keepCount * MemoryLayout<Float>.size)
                }
                slidingWindow.replaceSubrange(keepCount..<fftSize, with: incomingScratch[0..<readCount])
            }
        }

        // Check quick energy so pure digital silence settles smoothly toward floorDb.
        var rmsValue: Float = 0
        vDSP_rmsqv(slidingWindow, 1, &rmsValue, vDSP_Length(fftSize))
        let hasActiveAudio = rmsValue > 1e-6

        if !hasActiveAudio {
            var anyAboveFloor = false
            for i in smoothedDb.indices {
                smoothedDb[i] += releaseCoeff * (Self.floorDb - smoothedDb[i])
                if smoothedDb[i] > Self.floorDb + 0.5 {
                    anyAboveFloor = true
                } else {
                    smoothedDb[i] = Self.floorDb
                }
            }
            return (smoothedDb, anyAboveFloor)
        }

        // Apply Hann window -> pack split complex -> forward FFT -> squared magnitudes.
        vDSP_vmul(slidingWindow, 1, hannWindow, 1, &windowedInput, 1, vDSP_Length(fftSize))

        var splitComplex = DSPSplitComplex(realp: realPart, imagp: imagPart)
        windowedInput.withUnsafeBufferPointer { inputPtr in
            inputPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfSize))
            }
        }

        vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2N, FFTDirection(FFT_FORWARD))
        // DC and Nyquist share bin 0 in packed format; zero imagp[0] before computing magnitudes.
        imagPart[0] = 0
        vDSP_zvmags(&splitComplex, 1, &magnitudesSq, 1, vDSP_Length(halfSize))

        // Normalization: 0 dBFS sine wave has magSq == (fftSize / 2)^2 after Hann + vDSP_fft_zrip.
        let normFactor = Double(fftSize) * 0.5
        let invNormSq = 1.0 / (normFactor * normFactor)
        let binHz = sampleRate / Double(fftSize)

        var rawDisplayDb = [Double](repeating: Self.floorDb, count: frequenciesHz.count)
        for i in frequenciesHz.indices {
            let f = frequenciesHz[i]
            let prevF = i > 0 ? frequenciesHz[i - 1] : f * 0.98
            let nextF = i + 1 < frequenciesHz.count ? frequenciesHz[i + 1] : f * 1.02

            let lowBin = 0.5 * (prevF + f) / binHz
            let highBin = 0.5 * (f + nextF) / binHz
            let centerBin = f / binHz

            let magSq: Double
            if highBin - lowBin <= 1.2 {
                let idx0 = max(1, min(halfSize - 2, Int(floor(centerBin))))
                let frac = (centerBin - Double(idx0)).clamped(to: 0...1)
                let m0 = Double(magnitudesSq[idx0])
                let m1 = Double(magnitudesSq[idx0 + 1])
                magSq = m0 + frac * (m1 - m0)
            } else {
                let startBin = max(1, Int(floor(lowBin)))
                let endBin = min(halfSize - 1, Int(ceil(highBin)))
                var sumSq = 0.0
                for b in startBin...endBin {
                    sumSq += Double(magnitudesSq[b])
                }
                magSq = sumSq / Double(max(1, endBin - startBin + 1))
            }

            let normalizedSq = max(magSq * invNormSq, 1e-12)
            let tiltDb = tiltDbPerOctave * log2(max(f, 1.0) / 1000.0)
            let db = (10.0 * log10(normalizedSq) + tiltDb).clamped(to: Self.floorDb...6.0)
            rawDisplayDb[i] = db
        }

        // Gentle 3-tap smoothing across neighboring display points for a clean Pro-Q silhouette.
        for i in frequenciesHz.indices {
            let left = i > 0 ? rawDisplayDb[i - 1] : rawDisplayDb[i]
            let center = rawDisplayDb[i]
            let right = i + 1 < frequenciesHz.count ? rawDisplayDb[i + 1] : rawDisplayDb[i]
            let spatial = 0.25 * left + 0.50 * center + 0.25 * right

            let target = spatial
            let coeff = target > smoothedDb[i] ? attackCoeff : releaseCoeff
            smoothedDb[i] += coeff * (target - smoothedDb[i])
        }

        return (smoothedDb, true)
    }
}

/// Dual Pre-EQ / Post-EQ real-time spectrum analyzer.
final class SpectrumAnalyzer: @unchecked Sendable {
    private let preFFT: ChannelSpectrumFFT
    private let postFFT: ChannelSpectrumFFT

    var tiltDbPerOctave: Double = 4.5

    init(fftSize: Int = 8192) {
        self.preFFT = ChannelSpectrumFFT(fftSize: fftSize)
        self.postFFT = ChannelSpectrumFFT(fftSize: fftSize)
    }

    func setEnabled(_ enabled: Bool) {
        preFFT.setEnabled(enabled)
        postFFT.setEnabled(enabled)
    }

    func reset() {
        preFFT.reset()
        postFFT.reset()
    }

    /// Real-time audio thread hook (lock-free).
    func pushPreAudio(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: UInt32) {
        preFFT.pushStereo(left: left, right: right, frameCount: frameCount)
    }

    /// Real-time audio thread hook (lock-free).
    func pushPostAudio(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: UInt32) {
        postFFT.pushStereo(left: left, right: right, frameCount: frameCount)
    }

    /// Main-thread evaluation returning matched Pre and Post curves in dBFS.
    func sampleAndCompute(sampleRate: Double, frequenciesHz: [Double]) -> SpectrumFrame {
        let pre = preFFT.computeSpectrum(
            sampleRate: sampleRate,
            frequenciesHz: frequenciesHz,
            tiltDbPerOctave: tiltDbPerOctave
        )
        let post = postFFT.computeSpectrum(
            sampleRate: sampleRate,
            frequenciesHz: frequenciesHz,
            tiltDbPerOctave: tiltDbPerOctave
        )
        return SpectrumFrame(
            preDb: pre.magnitudesDb,
            postDb: post.magnitudesDb,
            hasSignal: pre.hasSignal || post.hasSignal
        )
    }
}
