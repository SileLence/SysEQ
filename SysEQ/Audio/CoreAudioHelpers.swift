import CoreAudio
import Foundation

struct AudioOutputDeviceInfo: Identifiable, Hashable, Sendable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let sampleRate: Double
}

enum CoreAudioError: LocalizedError {
    case osStatus(OSStatus, String)
    case noOutputDevice
    case missingDeviceProperty(String)
    case unsupportedFormat(String)

    var errorDescription: String? {
        switch self {
        case .osStatus(let status, let context):
            return "\(context) (OSStatus \(status) / \(Self.fourCC(status)))"
        case .noOutputDevice:
            return "No active audio output device found."
        case .missingDeviceProperty(let detail):
            return "Missing CoreAudio property: \(detail)"
        case .unsupportedFormat(let detail):
            return "Unsupported audio stream format: \(detail)"
        }
    }

    private static func fourCC(_ status: OSStatus) -> String {
        let bigEndian = UInt32(bitPattern: status).bigEndian
        let bytes = withUnsafeBytes(of: bigEndian) { Array($0) }
        let chars = bytes.map { byte -> Character in
            (32...126).contains(byte) ? Character(UnicodeScalar(byte)) : "."
        }
        return "'\(String(chars))'"
    }
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    func readProperty<T>(
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        as type: T.Type
    ) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size = UInt32(MemoryLayout<T>.size)
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { rawPtr.deallocate() }

        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, rawPtr)
        guard status == noErr else {
            throw CoreAudioError.osStatus(status, "AudioObjectGetPropertyData failed for selector \(selector)")
        }
        return rawPtr.load(as: T.self)
    }

    func readCFStringProperty(
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, ptr)
        }
        guard status == noErr else {
            throw CoreAudioError.osStatus(status, "Failed to read CFString property \(selector)")
        }
        guard let result = cfStr?.takeRetainedValue() as String? else {
            throw CoreAudioError.missingDeviceProperty("CFString selector \(selector)")
        }
        return result
    }

    func readArrayProperty<T>(
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) throws -> [T] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var byteSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &byteSize)
        guard status == noErr else {
            throw CoreAudioError.osStatus(status, "AudioObjectGetPropertyDataSize failed for selector \(selector)")
        }
        let count = Int(byteSize) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }

        return try Array<T>(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            var actualSize = byteSize
            status = AudioObjectGetPropertyData(self, &address, 0, nil, &actualSize, buffer.baseAddress!)
            guard status == noErr else {
                throw CoreAudioError.osStatus(status, "AudioObjectGetPropertyData array failed for selector \(selector)")
            }
            initializedCount = Int(actualSize) / MemoryLayout<T>.stride
        }
    }

    func readStreamBufferChannels(scope: AudioObjectPropertyScope) -> [UInt32] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &byteSize) == noErr, byteSize > 0 else {
            return []
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(byteSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }

        guard AudioObjectGetPropertyData(self, &address, 0, nil, &byteSize, raw) == noErr else {
            return []
        }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.map(\.mNumberChannels)
    }

    func readOutputChannelCount() -> Int {
        readStreamBufferChannels(scope: kAudioDevicePropertyScopeOutput).reduce(0) { $0 + Int($1) }
    }

    func readIsAlive() -> Bool {
        guard let alive = try? readProperty(selector: kAudioDevicePropertyDeviceIsAlive, as: UInt32.self) else {
            return false
        }
        return alive != 0
    }
}

enum CoreAudioDeviceDiscovery {
    static func defaultOutputDeviceID() throws -> AudioObjectID {
        let deviceID = try AudioObjectID.system.readProperty(
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            as: AudioObjectID.self
        )
        guard deviceID != .unknown else {
            throw CoreAudioError.noOutputDevice
        }
        return deviceID
    }

    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var cfUID = uid as CFString
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID.unknown
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let qualifierSize = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafePointer(to: &cfUID) { qualifierPtr in
            AudioObjectGetPropertyData(
                .system,
                &address,
                qualifierSize,
                qualifierPtr,
                &outSize,
                &deviceID
            )
        }
        guard status == noErr, deviceID != .unknown else {
            return nil
        }
        return deviceID
    }

    static func currentProcessAudioObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processObject = AudioObjectID.unknown
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let qualifierSize = UInt32(MemoryLayout<pid_t>.size)
        let status = withUnsafePointer(to: &pid) { qualifierPtr in
            AudioObjectGetPropertyData(
                .system,
                &address,
                qualifierSize,
                qualifierPtr,
                &outSize,
                &processObject
            )
        }
        guard status == noErr, processObject != .unknown else {
            return nil
        }
        return processObject
    }

    static func listOutputDevices() -> [AudioOutputDeviceInfo] {
        guard let deviceIDs: [AudioObjectID] = try? AudioObjectID.system.readArrayProperty(
            selector: kAudioHardwarePropertyDevices
        ) else {
            return []
        }

        return deviceIDs.compactMap { id in
            guard id.readOutputChannelCount() > 0 else { return nil }
            guard let uid = try? id.readCFStringProperty(selector: kAudioDevicePropertyDeviceUID),
                  let name = try? id.readCFStringProperty(selector: kAudioObjectPropertyName) else {
                return nil
            }
            let sampleRate = (try? id.readProperty(selector: kAudioDevicePropertyNominalSampleRate, as: Float64.self)) ?? 48_000.0
            return AudioOutputDeviceInfo(id: id, uid: uid, name: name, sampleRate: sampleRate)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
