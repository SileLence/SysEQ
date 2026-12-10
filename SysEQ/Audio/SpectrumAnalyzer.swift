import Accelerate
import Foundation

struct SpectrumFrame: Equatable, Sendable {
    let preDb: [Double]
    let postDb: [Double]
    let hasSignal: Bool

    static let empty = SpectrumFrame(preDb: [], postDb: [], hasSignal: false)
}

/// Reusable stereo vDSP real-time FFT analyzer backed by a lock-free C stereo ring buffer.
/// Evaluates stereo average power spectrum 0.5 * (|FFT(L)|^2 + |FFT(R)|^2) to avoid mono phase cancellation.
private final class ChannelSpectrumFFT {
    let fftSize: Int
    let halfSize: Int
    let log2N: vDSP_Length

    private let ringBuffer: OpaquePointer
    private let fftSetup: FFTSetup
    private var slidingWindowL: [Float]
    private var slidingWindowR: [Float]
    private var incomingScratchL: [Float]
    private var incomingScratchR: [Float]
    private var windowedInput: [Float]
    private var hannWindow: [Float]
    private var magnitudesSqL: [Float]
    private var magnitudesSqR: [Float]
    private var magnitudesSq: [Float]
    private var smoothedDb: [Double] = []

    private let realPart: UnsafeMutablePointer<Float>
    private let imagPart: UnsafeMutablePointer<Float>

    private var lastAudioTimestamp: Double = 0
    private var lastEvalTimestamp: Double = 0
    private var hasReceivedAudio: Bool = false

    static let floorDb: Double = -96.0
    private let attackCoeff: Double = 0.55
    private let releaseCoeff: Double = 0.16
    private let nominalDt: Double = 0.022
    private let staleAudioTimeoutSec: Double = 0.25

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

        self.slidingWindowL = [Float](repeating: 0, count: fftSize)
        self.slidingWindowR = [Float](repeating: 0, count: fftSize)
        self.incomingScratchL = [Float](repeating: 0, count: fftSize * 2)
        self.incomingScratchR = [Float](repeating: 0, count: fftSize * 2)
        self.windowedInput = [Float](repeating: 0, count: fftSize)
        self.hannWindow = [Float](repeating: 0, count: fftSize)
        self.magnitudesSqL = [Float](repeating: 0, count: halfSize)
        self.magnitudesSqR = [Float](repeating: 0, count: halfSize)
        self.magnitudesSq = [Float](repeating: 0, count: halfSize)

        self.realPart = UnsafeMutablePointer<Float>.allocate(capacity: halfSize)
        self.imagPart = UnsafeMutablePointer<Float>.allocate(capacity: halfSize)
        self.realPart.initialize(repeating: 0, count: halfSize)
        self.imagPart.initialize(repeating: 0, count: halfSize)

        // Use vDSP_HANN_DENORM (peak 1.0, coherent gain 0.5) so a 0 dBFS sine produces
        // magSq == (fftSize / 2)^2 after vDSP_fft_zrip (which includes a 2x scale factor).
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_DENORM))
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
        vDSP_vclr(&slidingWindowL, 1, vDSP_Length(fftSize))
        vDSP_vclr(&slidingWindowR, 1, vDSP_Length(fftSize))
        lastAudioTimestamp = 0
        lastEvalTimestamp = 0
        hasReceivedAudio = false
        if !smoothedDb.isEmpty {
            for i in smoothedDb.indices {
                smoothedDb[i] = Self.floorDb
            }
        }
    }

    /// Real-time audio thread entry point (lock-free, zero allocations).
    func pushStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: UInt32) {
        syseq_ringbuffer_write_stereo(ringBuffer, left, right, frameCount)
    }

    /// Drains newly buffered stereo samples into the sliding FFT windows.
    /// Called back-to-back for Pre and Post before running FFTs so both curves stay aligned.
    func drainRingBuffer(now: Double) {
        let readCount = incomingScratchL.withUnsafeMutableBufferPointer { lBuf in
            incomingScratchR.withUnsafeMutableBufferPointer { rBuf in
                Int(syseq_ringbuffer_read_stereo(
                    ringBuffer,
                    lBuf.baseAddress!,
                    rBuf.baseAddress!,
                    UInt32(lBuf.count)
                ))
            }
        }

        if readCount > 0 {
            lastAudioTimestamp = now
            hasReceivedAudio = true
            appendToSlidingWindow(&slidingWindowL, incoming: incomingScratchL, readCount: readCount)
            appendToSlidingWindow(&slidingWindowR, incoming: incomingScratchR, readCount: readCount)
        }
    }

    private func appendToSlidingWindow(_ window: inout [Float], incoming: [Float], readCount: Int) {
        if readCount >= fftSize {
            let start = readCount - fftSize
            window.replaceSubrange(0..<fftSize, with: incoming[start..<readCount])
        } else {
            let keepCount = fftSize - readCount
            window.withUnsafeMutableBufferPointer { buf in
                _ = memmove(buf.baseAddress!, buf.baseAddress! + readCount, keepCount * MemoryLayout<Float>.size)
            }
            window.replaceSubrange(keepCount..<fftSize, with: incoming[0..<readCount])
        }
    }

    private func computeChannelMagSq(from signal: [Float], into outMagSq: inout [Float]) {
        vDSP_vmul(signal, 1, hannWindow, 1, &windowedInput, 1, vDSP_Length(fftSize))

        var splitComplex = DSPSplitComplex(realp: realPart, imagp: imagPart)
        windowedInput.withUnsafeBufferPointer { inputPtr in
            inputPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfSize))
            }
        }

        vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2N, FFTDirection(FFT_FORWARD))
        // DC and Nyquist share bin 0 in packed format; zero imagp[0] before computing magnitudes.
        imagPart[0] = 0
        vDSP_zvmags(&splitComplex, 1, &outMagSq, 1, vDSP_Length(halfSize))
    }

    /// UI/main-thread FFT evaluation at the requested log-spaced display frequencies.
    func computeSpectrum(
        sampleRate: Double,
        frequenciesHz: [Double],
        tiltDbPerOctave: Double,
        now: Double
    ) -> (magnitudesDb: [Double], hasSignal: Bool) {
        guard !frequenciesHz.isEmpty, sampleRate > 1000 else {
            return ([], false)
        }

        if smoothedDb.count != frequenciesHz.count {
            smoothedDb = [Double](repeating: Self.floorDb, count: frequenciesHz.count)
        }

        let rawDt = lastEvalTimestamp > 0 ? max(0.0, now - lastEvalTimestamp) : nominalDt
        lastEvalTimestamp = now
        let effectiveDt = min(max(rawDt, nominalDt), 0.12)
        let frameRatio = effectiveDt / nominalDt
        let effAttack = 1.0 - pow(1.0 - attackCoeff, frameRatio)
        let effRelease = 1.0 - pow(1.0 - releaseCoeff, frameRatio)

        let isAudioStale = !hasReceivedAudio || ((now - lastAudioTimestamp) > staleAudioTimeoutSec)

        var rmsL: Float = 0
        var rmsR: Float = 0
        if !isAudioStale {
            vDSP_rmsqv(slidingWindowL, 1, &rmsL, vDSP_Length(fftSize))
            vDSP_rmsqv(slidingWindowR, 1, &rmsR, vDSP_Length(fftSize))
        }
        let hasActiveAudio = !isAudioStale && ((rmsL.isFinite && rmsL > 1e-6) || (rmsR.isFinite && rmsR > 1e-6))

        if !hasActiveAudio {
            var anyAboveFloor = false
            for i in smoothedDb.indices {
                smoothedDb[i] += effRelease * (Self.floorDb - smoothedDb[i])
                if smoothedDb[i] > Self.floorDb + 0.5 {
                    anyAboveFloor = true
                } else {
                    smoothedDb[i] = Self.floorDb
                }
            }
            if !anyAboveFloor && isAudioStale {
                vDSP_vclr(&slidingWindowL, 1, vDSP_Length(fftSize))
                vDSP_vclr(&slidingWindowR, 1, vDSP_Length(fftSize))
            }
            return (smoothedDb, anyAboveFloor)
        }

        // Compute stereo power spectrum: 0.5 * (|FFT(L)|^2 + |FFT(R)|^2).
        computeChannelMagSq(from: slidingWindowL, into: &magnitudesSqL)
        computeChannelMagSq(from: slidingWindowR, into: &magnitudesSqR)
        vDSP_vadd(magnitudesSqL, 1, magnitudesSqR, 1, &magnitudesSq, 1, vDSP_Length(halfSize))
        var halfScale: Float = 0.5
        vDSP_vsmul(magnitudesSq, 1, &halfScale, &magnitudesSq, 1, vDSP_Length(halfSize))

        // Normalization: 0 dBFS sine wave has magSq == (fftSize / 2)^2 after HANN_DENORM + vDSP_fft_zrip.
        let normFactor = Double(fftSize) * 0.5
        let invNormSq = 1.0 / (normFactor * normFactor)
        let binHz = sampleRate / Double(fftSize)

        var rawDisplayDb = [Double](repeating: Self.floorDb, count: frequenciesHz.count)
        let nyquistHz = sampleRate * 0.5
        for i in frequenciesHz.indices {
            let f = frequenciesHz[i]
            guard f < nyquistHz else {
                rawDisplayDb[i] = Self.floorDb
                continue
            }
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
                let startBin = max(1, min(halfSize - 1, Int(floor(lowBin))))
                let endBin = max(startBin, min(halfSize - 1, Int(ceil(highBin))))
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
            let coeff = target > smoothedDb[i] ? effAttack : effRelease
            smoothedDb[i] += coeff * (target - smoothedDb[i])
        }

        return (smoothedDb, true)
    }
}

/// Dual Pre-EQ / Post-EQ real-time spectrum analyzer.
final class SpectrumAnalyzer: @unchecked Sendable {
    private let preFFT: ChannelSpectrumFFT
    private let postFFT: ChannelSpectrumFFT
    /// Serializes consumer/control operations (`reset`, `setEnabled`, `sampleAndCompute`)
    /// between `controlQueue` and `@MainActor`. Never acquired on the real-time audio thread.
    private let consumerLock = NSLock()

    var tiltDbPerOctave: Double = 4.5

    init(fftSize: Int = 8192) {
        self.preFFT = ChannelSpectrumFFT(fftSize: fftSize)
        self.postFFT = ChannelSpectrumFFT(fftSize: fftSize)
    }

    func setEnabled(_ enabled: Bool) {
        consumerLock.lock()
        defer { consumerLock.unlock() }
        preFFT.setEnabled(enabled)
        postFFT.setEnabled(enabled)
    }

    func reset() {
        consumerLock.lock()
        defer { consumerLock.unlock() }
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
        consumerLock.lock()
        defer { consumerLock.unlock() }

        let now = ProcessInfo.processInfo.systemUptime
        // Drain both ring buffers back-to-back before running FFTs to minimize Pre/Post skew.
        preFFT.drainRingBuffer(now: now)
        postFFT.drainRingBuffer(now: now)

        let pre = preFFT.computeSpectrum(
            sampleRate: sampleRate,
            frequenciesHz: frequenciesHz,
            tiltDbPerOctave: tiltDbPerOctave,
            now: now
        )
        let post = postFFT.computeSpectrum(
            sampleRate: sampleRate,
            frequenciesHz: frequenciesHz,
            tiltDbPerOctave: tiltDbPerOctave,
            now: now
        )
        return SpectrumFrame(
            preDb: pre.magnitudesDb,
            postDb: post.magnitudesDb,
            hasSignal: pre.hasSignal || post.hasSignal
        )
    }
}
