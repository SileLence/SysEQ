import Foundation

/// Thread-safe Swift facade around the real-time 64-bit C DSP engine.
final class EQDSPProcessor {
    private let engine: OpaquePointer

    init(sampleRate: Double = 48_000.0) {
        guard let ptr = syseq_engine_create(sampleRate) else {
            fatalError("Failed to allocate SysEQEngine")
        }
        self.engine = ptr
    }

    deinit {
        syseq_engine_destroy(engine)
    }

    func reset() {
        syseq_engine_reset(engine)
    }

    func setSampleRate(_ sampleRate: Double) {
        syseq_engine_set_sample_rate(engine, sampleRate)
    }

    func apply(_ configuration: EQConfiguration) {
        let cBands = configuration.bands.prefix(EQConstraints.maxBands).map(\.cParams)
        let global = configuration.cGlobalParams
        cBands.withUnsafeBufferPointer { buffer in
            syseq_engine_update_params(
                engine,
                buffer.baseAddress,
                UInt32(buffer.count),
                global
            )
        }
    }

    /// Real-time audio thread processing for non-interleaved stereo buffers.
    func processStereo(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: UInt32) {
        syseq_engine_process_stereo(engine, left, right, frameCount)
    }

    /// Real-time audio thread processing for interleaved stereo buffers (L, R, L, R...).
    func processInterleavedStereo(_ buffer: UnsafeMutablePointer<Float>, frameCount: UInt32) {
        syseq_engine_process_interleaved_stereo(engine, buffer, frameCount)
    }

    static func magnitudeResponse(
        for configuration: EQConfiguration,
        channel: EQChannelMode = .stereo,
        sampleRate: Double,
        frequenciesHz: [Double]
    ) -> [Double] {
        guard !frequenciesHz.isEmpty else { return [] }
        let cBands = configuration.bands.prefix(EQConstraints.maxBands).map(\.cParams)
        let global = configuration.cGlobalParams
        var magnitudes = [Double](repeating: 0.0, count: frequenciesHz.count)

        cBands.withUnsafeBufferPointer { bandPtr in
            frequenciesHz.withUnsafeBufferPointer { freqPtr in
                magnitudes.withUnsafeMutableBufferPointer { magPtr in
                    syseq_compute_channel_magnitude_response(
                        bandPtr.baseAddress,
                        UInt32(bandPtr.count),
                        global,
                        channel.cValue,
                        sampleRate,
                        freqPtr.baseAddress,
                        magPtr.baseAddress,
                        UInt32(frequenciesHz.count)
                    )
                }
            }
        }
        return magnitudes
    }

    static func bandMagnitudeResponse(
        for band: EQBand,
        sampleRate: Double,
        frequenciesHz: [Double]
    ) -> [Double] {
        guard !frequenciesHz.isEmpty else { return [] }
        var magnitudes = [Double](repeating: 0.0, count: frequenciesHz.count)
        let cBand = band.cParams

        frequenciesHz.withUnsafeBufferPointer { freqPtr in
            magnitudes.withUnsafeMutableBufferPointer { magPtr in
                syseq_compute_band_magnitude_response(
                    cBand,
                    sampleRate,
                    freqPtr.baseAddress,
                    magPtr.baseAddress,
                    UInt32(frequenciesHz.count)
                )
            }
        }
        return magnitudes
    }
}
