import AppKit
import Combine
import CoreAudio
import Foundation
import os

private let audioLog = Logger(subsystem: "com.syseq.app", category: "SystemAudioEngine")

enum AudioEngineStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(deviceName: String, sampleRate: Double)
    case permissionRequired(String)
    case error(String)

    var displayText: String {
        switch self {
        case .stopped:
            return "Stopped"
        case .starting:
            return "Starting…"
        case .running(let deviceName, let sampleRate):
            return "\(deviceName) • \(Int(sampleRate)) Hz"
        case .permissionRequired(let message):
            return message
        case .error(let message):
            return message
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Real-time audio callback context (pure pre-allocated memory; no ARC or Swift allocations during I/O).
private final class AudioRenderContext {
    let processor: EQDSPProcessor
    let spectrumAnalyzer: SpectrumAnalyzer
    let tapStartBufferIndex: Int
    let tapBufferCount: Int
    let scratchCapacity: Int
    let scratchLeft: UnsafeMutablePointer<Float>
    let scratchRight: UnsafeMutablePointer<Float>

    init(
        processor: EQDSPProcessor,
        spectrumAnalyzer: SpectrumAnalyzer,
        tapStartBufferIndex: Int,
        tapBufferCount: Int,
        scratchCapacity: Int = 8192
    ) {
        self.processor = processor
        self.spectrumAnalyzer = spectrumAnalyzer
        self.tapStartBufferIndex = tapStartBufferIndex
        self.tapBufferCount = tapBufferCount
        self.scratchCapacity = scratchCapacity
        self.scratchLeft = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
        self.scratchRight = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
        self.scratchLeft.initialize(repeating: 0, count: scratchCapacity)
        self.scratchRight.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        scratchLeft.deinitialize(count: scratchCapacity)
        scratchRight.deinitialize(count: scratchCapacity)
        scratchLeft.deallocate()
        scratchRight.deallocate()
    }

    func handleIO(
        inInputData: UnsafePointer<AudioBufferList>?,
        outOutputData: UnsafeMutablePointer<AudioBufferList>?
    ) -> OSStatus {
        guard let outOutputData else { return noErr }
        let outBuffers = UnsafeMutableAudioBufferListPointer(outOutputData)
        guard !outBuffers.isEmpty else { return noErr }

        for index in 0..<outBuffers.count {
            if let data = outBuffers[index].mData {
                memset(data, 0, Int(outBuffers[index].mDataByteSize))
            }
        }

        guard let inInputData else { return noErr }
        let inBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard tapStartBufferIndex < inBuffers.count else { return noErr }

        let availableTapBuffers = min(tapBufferCount, inBuffers.count - tapStartBufferIndex)
        guard availableTapBuffers > 0 else { return noErr }

        let frameCount = computeFrameCount(
            inBuffers: inBuffers,
            availableTapBuffers: availableTapBuffers,
            outBuffers: outBuffers
        )
        guard frameCount > 0 else { return noErr }

        var frameOffset = 0
        while frameOffset < frameCount {
            let chunk = min(frameCount - frameOffset, scratchCapacity)
            extractTapStereoInput(
                from: inBuffers,
                startIndex: tapStartBufferIndex,
                bufferCount: availableTapBuffers,
                frameOffset: frameOffset,
                left: scratchLeft,
                right: scratchRight,
                frameCount: chunk
            )

            spectrumAnalyzer.pushPreAudio(
                left: scratchLeft,
                right: scratchRight,
                frameCount: UInt32(chunk)
            )

            processor.processStereo(
                left: scratchLeft,
                right: scratchRight,
                frameCount: UInt32(chunk)
            )

            spectrumAnalyzer.pushPostAudio(
                left: scratchLeft,
                right: scratchRight,
                frameCount: UInt32(chunk)
            )

            writeStereoOutput(
                left: scratchLeft,
                right: scratchRight,
                frameOffset: frameOffset,
                frameCount: chunk,
                to: outBuffers
            )

            frameOffset += chunk
        }

        return noErr
    }

    private func computeFrameCount(
        inBuffers: UnsafeMutableAudioBufferListPointer,
        availableTapBuffers: Int,
        outBuffers: UnsafeMutableAudioBufferListPointer
    ) -> Int {
        let tapFirst = inBuffers[tapStartBufferIndex]
        guard let firstOut = outBuffers.first,
              tapFirst.mNumberChannels > 0,
              firstOut.mNumberChannels > 0 else {
            return 0
        }

        let floatSize = MemoryLayout<Float>.size
        var inFrames = Int(tapFirst.mDataByteSize) / (floatSize * Int(tapFirst.mNumberChannels))
        if tapFirst.mNumberChannels == 1 && availableTapBuffers >= 2 {
            let tapSecond = inBuffers[tapStartBufferIndex + 1]
            if tapSecond.mNumberChannels == 1 {
                let secondInFrames = Int(tapSecond.mDataByteSize) / floatSize
                inFrames = min(inFrames, secondInFrames)
            }
        }

        var outFrames = Int(firstOut.mDataByteSize) / (floatSize * Int(firstOut.mNumberChannels))
        if firstOut.mNumberChannels == 1 && outBuffers.count >= 2 {
            let secondOut = outBuffers[1]
            if secondOut.mNumberChannels == 1 {
                let secondOutFrames = Int(secondOut.mDataByteSize) / floatSize
                outFrames = min(outFrames, secondOutFrames)
            }
        }

        return min(inFrames, outFrames)
    }

    private func extractTapStereoInput(
        from inBuffers: UnsafeMutableAudioBufferListPointer,
        startIndex: Int,
        bufferCount: Int,
        frameOffset: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        let first = inBuffers[startIndex]
        guard let firstData = first.mData?.assumingMemoryBound(to: Float.self) else {
            memset(left, 0, frameCount * MemoryLayout<Float>.size)
            memset(right, 0, frameCount * MemoryLayout<Float>.size)
            return
        }

        if first.mNumberChannels >= 2 {
            let channels = Int(first.mNumberChannels)
            let baseOffset = frameOffset * channels
            for i in 0..<frameCount {
                let base = baseOffset + i * channels
                left[i] = firstData[base]
                right[i] = firstData[base + 1]
            }
        } else if bufferCount >= 2,
                  inBuffers[startIndex + 1].mNumberChannels == 1,
                  let rightData = inBuffers[startIndex + 1].mData?.assumingMemoryBound(to: Float.self) {
            memcpy(left, firstData + frameOffset, frameCount * MemoryLayout<Float>.size)
            memcpy(right, rightData + frameOffset, frameCount * MemoryLayout<Float>.size)
        } else {
            memcpy(left, firstData + frameOffset, frameCount * MemoryLayout<Float>.size)
            memcpy(right, firstData + frameOffset, frameCount * MemoryLayout<Float>.size)
        }
    }

    private func writeStereoOutput(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameOffset: Int,
        frameCount: Int,
        to outBuffers: UnsafeMutableAudioBufferListPointer
    ) {
        let first = outBuffers[0]
        guard let firstData = first.mData?.assumingMemoryBound(to: Float.self) else { return }

        if first.mNumberChannels >= 2 {
            let channels = Int(first.mNumberChannels)
            let baseOffset = frameOffset * channels
            for i in 0..<frameCount {
                let base = baseOffset + i * channels
                firstData[base] = left[i]
                firstData[base + 1] = right[i]
            }
        } else if outBuffers.count >= 2,
                  outBuffers[1].mNumberChannels == 1,
                  let rightData = outBuffers[1].mData?.assumingMemoryBound(to: Float.self) {
            memcpy(firstData + frameOffset, left, frameCount * MemoryLayout<Float>.size)
            memcpy(rightData + frameOffset, right, frameCount * MemoryLayout<Float>.size)
        } else if first.mNumberChannels == 1 {
            for i in 0..<frameCount {
                firstData[frameOffset + i] = 0.5 * (left[i] + right[i])
            }
        }
    }
}

/// Serial-queue-isolated controller for Core Audio Process Tap + Aggregate Device resources.
private final class CoreAudioTapPipeline: @unchecked Sendable {
    private let dspProcessor: EQDSPProcessor
    private let spectrumAnalyzer: SpectrumAnalyzer
    private let controlQueue = DispatchQueue(label: "com.syseq.audio.control", qos: .userInitiated)
    private let onStatusChange: @Sendable (AudioEngineStatus) -> Void
    private let onDevicesChanged: @Sendable () -> Void

    private var active = false
    private var waitingForPermission = false
    private var preferredOutputUID: String?

    private var tapID: AudioObjectID = .unknown
    private var aggregateDeviceID: AudioObjectID = .unknown
    private var ioProcID: AudioDeviceIOProcID?
    private var activeOutputDeviceID: AudioObjectID = .unknown
    private var renderContext: AudioRenderContext?

    private var systemDefaultListener: AudioObjectPropertyListenerBlock?
    private var systemDevicesListener: AudioObjectPropertyListenerBlock?
    private var deviceSampleRateListener: AudioObjectPropertyListenerBlock?
    private var deviceAliveListener: AudioObjectPropertyListenerBlock?
    private var pendingRebuildWorkItem: DispatchWorkItem?

    init(
        dspProcessor: EQDSPProcessor,
        spectrumAnalyzer: SpectrumAnalyzer,
        onStatusChange: @escaping @Sendable (AudioEngineStatus) -> Void,
        onDevicesChanged: @escaping @Sendable () -> Void
    ) {
        self.dspProcessor = dspProcessor
        self.spectrumAnalyzer = spectrumAnalyzer
        self.onStatusChange = onStatusChange
        self.onDevicesChanged = onDevicesChanged
    }

    func start(preferredOutputUID: String?) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.preferredOutputUID = preferredOutputUID
            // If already running normally, avoid tearing down the live pipeline.
            // If a previous start failed (aggregateDeviceID == .unknown), retry cleanly.
            if self.active && self.aggregateDeviceID != .unknown {
                return
            }
            self.active = true
            self.waitingForPermission = false
            self.installSystemListeners()
            self.teardownPipeline()
            self.startPipeline()
        }
    }

    func updatePreferredOutputUID(_ uid: String?) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.preferredOutputUID = uid
            if self.active {
                self.scheduleRebuildLocked()
            }
        }
    }

    func stop(synchronously: Bool = false) {
        let block: () -> Void = { [weak self] in
            guard let self else { return }
            self.active = false
            self.waitingForPermission = false
            self.pendingRebuildWorkItem?.cancel()
            self.pendingRebuildWorkItem = nil
            self.removeSystemListeners()
            self.teardownPipeline()
            self.onStatusChange(.stopped)
        }
        if synchronously {
            controlQueue.sync(execute: block)
        } else {
            controlQueue.async(execute: block)
        }
    }

    private func scheduleRebuildLocked() {
        pendingRebuildWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            self.teardownPipeline()
            self.startPipeline()
        }
        pendingRebuildWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func startPipeline() {
        do {
            let outputID = try resolveTargetOutputDeviceID()
            guard outputID.readIsAlive() else {
                throw CoreAudioError.noOutputDevice
            }

            let outputUID = try outputID.readCFStringProperty(selector: kAudioDevicePropertyDeviceUID)
            let outputName = (try? outputID.readCFStringProperty(selector: kAudioObjectPropertyName)) ?? "Audio Output"
            let hwInputBuffers = outputID.readStreamBufferChannels(scope: kAudioDevicePropertyScopeInput)

            // 1. Create global stereo process tap (excluding SysEQ itself if registered).
            var excludedProcesses: [AudioObjectID] = []
            if let selfProcessID = CoreAudioDeviceDiscovery.currentProcessAudioObjectID() {
                excludedProcesses.append(selfProcessID)
            }
            let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
            tapDescription.name = "SysEQ Global Tap"
            tapDescription.uuid = UUID()
            tapDescription.isPrivate = true
            tapDescription.muteBehavior = .mutedWhenTapped

            var createdTapID: AudioObjectID = .unknown
            let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
            guard tapStatus == noErr, createdTapID != .unknown else {
                throw CoreAudioError.osStatus(tapStatus, "AudioHardwareCreateProcessTap failed")
            }
            self.tapID = createdTapID

            let tapUID = try createdTapID.readCFStringProperty(selector: kAudioTapPropertyUID)
            let tapFormat = try createdTapID.readProperty(
                selector: kAudioTapPropertyFormat,
                as: AudioStreamBasicDescription.self
            )
            guard Self.isFloat32LinearPCM(tapFormat) else {
                throw CoreAudioError.unsupportedFormat(
                    "Tap format id=\(tapFormat.mFormatID) flags=\(tapFormat.mFormatFlags) bits=\(tapFormat.mBitsPerChannel)"
                )
            }
            let tapIsNonInterleaved = (tapFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            let expectedTapBuffers = tapIsNonInterleaved ? max(Int(tapFormat.mChannelsPerFrame), 1) : 1

            // 2. Create private aggregate device combining the tap + target hardware output.
            let aggregateUID = "com.syseq.aggregate.\(UUID().uuidString)"
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "SysEQ Aggregate",
                kAudioAggregateDeviceUIDKey: aggregateUID,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceClockDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 0,
                kAudioAggregateDeviceTapAutoStartKey: 0,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: outputUID]
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: true
                    ]
                ]
            ]

            var createdAggregateID: AudioObjectID = .unknown
            let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &createdAggregateID)
            guard aggStatus == noErr, createdAggregateID != .unknown else {
                throw CoreAudioError.osStatus(aggStatus, "AudioHardwareCreateAggregateDevice failed")
            }
            self.aggregateDeviceID = createdAggregateID
            self.activeOutputDeviceID = outputID

            if let outputStreams: [AudioStreamID] = try? createdAggregateID.readArrayProperty(
                selector: kAudioDevicePropertyStreams,
                scope: kAudioDevicePropertyScopeOutput
            ), let firstStream = outputStreams.first,
               let outVirtualFormat = try? firstStream.readProperty(
                selector: kAudioStreamPropertyVirtualFormat,
                scope: kAudioObjectPropertyScopeGlobal,
                as: AudioStreamBasicDescription.self
            ), !Self.isFloat32LinearPCM(outVirtualFormat) {
                throw CoreAudioError.unsupportedFormat(
                    "Output virtual format id=\(outVirtualFormat.mFormatID) flags=\(outVirtualFormat.mFormatFlags) bits=\(outVirtualFormat.mBitsPerChannel)"
                )
            }

            let sampleRate = (try? createdAggregateID.readProperty(selector: kAudioDevicePropertyNominalSampleRate, as: Float64.self))
                ?? (try? outputID.readProperty(selector: kAudioDevicePropertyNominalSampleRate, as: Float64.self))
                ?? 48_000.0
            let bufferFrameSize = (try? createdAggregateID.readProperty(selector: kAudioDevicePropertyBufferFrameSize, as: UInt32.self)) ?? 512

            dspProcessor.setSampleRate(sampleRate)
            dspProcessor.reset()
            spectrumAnalyzer.reset()

            // Hardware subdevice input streams precede tap input streams in the aggregate AudioBufferList.
            let aggInputBuffers = createdAggregateID.readStreamBufferChannels(scope: kAudioDevicePropertyScopeInput)
            let aggOutputBuffers = createdAggregateID.readStreamBufferChannels(scope: kAudioDevicePropertyScopeOutput)
            let tapStartBufferIndex: Int
            if aggInputBuffers.count >= expectedTapBuffers {
                tapStartBufferIndex = aggInputBuffers.count - expectedTapBuffers
            } else {
                tapStartBufferIndex = hwInputBuffers.count
            }

            audioLog.info(
                "Pipeline ready on '\(outputName, privacy: .public)' sr=\(sampleRate) buf=\(bufferFrameSize) hwIn=\(hwInputBuffers.description, privacy: .public) aggIn=\(aggInputBuffers.description, privacy: .public) aggOut=\(aggOutputBuffers.description, privacy: .public) tapStart=\(tapStartBufferIndex) tapBufs=\(expectedTapBuffers)"
            )

            // 3. Create real-time render context and IOProc.
            let scratchCapacity = max(Int(bufferFrameSize) * 4, 8192)
            let context = AudioRenderContext(
                processor: dspProcessor,
                spectrumAnalyzer: spectrumAnalyzer,
                tapStartBufferIndex: tapStartBufferIndex,
                tapBufferCount: expectedTapBuffers,
                scratchCapacity: scratchCapacity
            )
            self.renderContext = context

            var newIOProcID: AudioDeviceIOProcID?
            let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
                &newIOProcID,
                createdAggregateID,
                nil
            ) { _, inInputData, _, outOutputData, _ in
                _ = context.handleIO(inInputData: inInputData, outOutputData: outOutputData)
            }
            guard ioStatus == noErr, let newIOProcID else {
                throw CoreAudioError.osStatus(ioStatus, "AudioDeviceCreateIOProcIDWithBlock failed")
            }
            self.ioProcID = newIOProcID

            // 4. Start audio I/O.
            let startStatus = AudioDeviceStart(createdAggregateID, newIOProcID)
            guard startStatus == noErr else {
                throw CoreAudioError.osStatus(startStatus, "AudioDeviceStart failed")
            }

            self.waitingForPermission = false
            installDeviceListeners(deviceID: outputID)
            onDevicesChanged()
            onStatusChange(.running(deviceName: outputName, sampleRate: sampleRate))
        } catch let error as CoreAudioError {
            teardownPipeline()
            handleStartError(error)
        } catch {
            teardownPipeline()
            onStatusChange(.error(error.localizedDescription))
        }
    }

    private static func isFloat32LinearPCM(_ asbd: AudioStreamBasicDescription) -> Bool {
        asbd.mFormatID == kAudioFormatLinearPCM
            && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && asbd.mBitsPerChannel == 32
    }

    private func resolveTargetOutputDeviceID() throws -> AudioObjectID {
        if let preferredOutputUID,
           let explicitID = CoreAudioDeviceDiscovery.deviceID(forUID: preferredOutputUID) {
            return explicitID
        }
        return try CoreAudioDeviceDiscovery.defaultOutputDeviceID()
    }

    private func handleStartError(_ error: CoreAudioError) {
        if case .osStatus(let code, _) = error,
           code == OSStatus(kAudioHardwareIllegalOperationError) || code == -66748 {
            waitingForPermission = true
            onStatusChange(.permissionRequired(
                "Grant 'System Audio Recording Only' permission in System Settings → Privacy & Security."
            ))
        } else {
            waitingForPermission = false
            onStatusChange(.error(error.localizedDescription))
        }
    }

    private func teardownPipeline() {
        removeDeviceListeners()

        if aggregateDeviceID != .unknown, let ioProcID {
            AudioDeviceStop(aggregateDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
        }
        self.ioProcID = nil

        if aggregateDeviceID != .unknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = .unknown
        }

        if tapID != .unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = .unknown
        }

        renderContext = nil
        activeOutputDeviceID = .unknown
    }

    // MARK: - CoreAudio Property Listeners

    private func addListener(
        on objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        handler: @escaping AudioObjectPropertyListenerBlock
    ) -> AudioObjectPropertyListenerBlock? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, controlQueue, handler)
        return status == noErr ? handler : nil
    }

    private func removeListener(
        _ listener: inout AudioObjectPropertyListenerBlock?,
        on objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) {
        guard let existing = listener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(objectID, &address, controlQueue, existing)
        listener = nil
    }

    private func installSystemListeners() {
        removeSystemListeners()

        systemDefaultListener = addListener(on: .system, selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] _, _ in
            guard let self, self.active, !self.waitingForPermission else { return }
            let usingFallbackDefault = self.preferredOutputUID.map { CoreAudioDeviceDiscovery.deviceID(forUID: $0) == nil } ?? true
            if usingFallbackDefault {
                self.scheduleRebuildLocked()
            }
        }

        systemDevicesListener = addListener(on: .system, selector: kAudioHardwarePropertyDevices) { [weak self] _, _ in
            guard let self else { return }
            self.onDevicesChanged()
            guard self.active, !self.waitingForPermission else { return }
            if let preferred = self.preferredOutputUID,
               let preferredID = CoreAudioDeviceDiscovery.deviceID(forUID: preferred),
               preferredID != self.activeOutputDeviceID {
                self.scheduleRebuildLocked()
            } else if self.aggregateDeviceID == .unknown {
                self.scheduleRebuildLocked()
            }
        }
    }

    private func removeSystemListeners() {
        removeListener(&systemDefaultListener, on: .system, selector: kAudioHardwarePropertyDefaultOutputDevice)
        removeListener(&systemDevicesListener, on: .system, selector: kAudioHardwarePropertyDevices)
    }

    private func installDeviceListeners(deviceID: AudioObjectID) {
        removeDeviceListeners()
        guard deviceID != .unknown else { return }

        deviceSampleRateListener = addListener(on: deviceID, selector: kAudioDevicePropertyNominalSampleRate) { [weak self] _, _ in
            guard let self, self.active else { return }
            self.scheduleRebuildLocked()
        }

        deviceAliveListener = addListener(on: deviceID, selector: kAudioDevicePropertyDeviceIsAlive) { [weak self] _, _ in
            guard let self, self.active else { return }
            self.scheduleRebuildLocked()
        }
    }

    private func removeDeviceListeners() {
        guard activeOutputDeviceID != .unknown else { return }
        removeListener(&deviceSampleRateListener, on: activeOutputDeviceID, selector: kAudioDevicePropertyNominalSampleRate)
        removeListener(&deviceAliveListener, on: activeOutputDeviceID, selector: kAudioDevicePropertyDeviceIsAlive)
    }
}

/// Main-actor UI facade around `CoreAudioTapPipeline`.
@MainActor
final class SystemAudioEngine: ObservableObject {
    @Published private(set) var status: AudioEngineStatus = .stopped
    @Published private(set) var availableOutputDevices: [AudioOutputDeviceInfo] = []
    @Published var selectedOutputDeviceUID: String? {
        didSet {
            guard selectedOutputDeviceUID != oldValue else { return }
            pipeline.updatePreferredOutputUID(selectedOutputDeviceUID)
        }
    }

    let dspProcessor: EQDSPProcessor
    let spectrumAnalyzer: SpectrumAnalyzer
    private var pipeline: CoreAudioTapPipeline!
    private var terminationObserver: NSObjectProtocol?

    init(
        dspProcessor: EQDSPProcessor = EQDSPProcessor(),
        spectrumAnalyzer: SpectrumAnalyzer = SpectrumAnalyzer()
    ) {
        self.dspProcessor = dspProcessor
        self.spectrumAnalyzer = spectrumAnalyzer
        self.pipeline = CoreAudioTapPipeline(
            dspProcessor: dspProcessor,
            spectrumAnalyzer: spectrumAnalyzer,
            onStatusChange: { [weak self] newStatus in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.status = newStatus
                    }
                }
            },
            onDevicesChanged: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.refreshOutputDevices()
                    }
                }
            }
        )
        refreshOutputDevices()

        let pipelineRef = self.pipeline!
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            pipelineRef.stop(synchronously: true)
        }
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    func refreshOutputDevices() {
        availableOutputDevices = CoreAudioDeviceDiscovery.listOutputDevices()
    }

    func applyConfiguration(_ configuration: EQConfiguration) {
        dspProcessor.apply(configuration)
    }

    func start() {
        status = .starting
        pipeline.start(preferredOutputUID: selectedOutputDeviceUID)
    }

    func stop() {
        pipeline.stop(synchronously: false)
    }
}
