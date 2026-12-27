import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import Foundation

struct VoiceMicrophone: Identifiable, Equatable {
    let id: String
    let name: String
    let builtIn: Bool

    static func available() -> [Self] {
        inputDevices().compactMap { device in
            guard let uid = stringProperty(kAudioDevicePropertyDeviceUID, on: device), !uid.isEmpty,
                  let name = stringProperty(kAudioObjectPropertyName, on: device), !name.isEmpty else { return nil }
            let transport = property(kAudioDevicePropertyTransportType, on: device, initial: UInt32(0))
            return Self(id: uid, name: name, builtIn: transport == kAudioDeviceTransportTypeBuiltIn)
        }.sorted { first, second in
            if first.builtIn != second.builtIn { return first.builtIn }
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }

    static func configure(_ engine: AVAudioEngine, uid: String) throws {
        guard !uid.isEmpty else { return }
        guard let device = inputDevices().first(where: { stringProperty(kAudioDevicePropertyDeviceUID, on: $0) == uid })
        else { throw Failure.unavailable }
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try engine.inputNode.withAudioUnit { try bind(device, to: $0) }
        } else {
            try bind(device, to: engine.inputNode.audioUnit)
        }
        #else
        try bind(device, to: engine.inputNode.audioUnit)
        #endif
    }

    static func observeInterruption(of engine: AVAudioEngine, onFailure: @escaping (String) -> Void) -> AnyCancellable {
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange, object: engine)
            .receive(on: DispatchQueue.main)
            .sink { [weak engine] _ in
                // Binding a non-default microphone also posts this notification on a healthy engine.
                guard let engine, !engine.isRunning else { return }
                onFailure("Запись прервалась. Проверьте микрофон в настройках голоса.")
            }
    }

    private static func bind(_ device: AudioDeviceID, to unit: AudioUnit?) throws {
        guard let unit else { throw Failure.cannotSelect }
        var device = device

        let propertyID = kAudioOutputUnitProperty_CurrentDevice
        let deviceSize = UInt32(MemoryLayout<AudioObjectID>.size)
        func currentDevice() -> AudioObjectID? {
            var actual = AudioObjectID(kAudioObjectUnknown)
            var size = deviceSize
            guard AudioUnitGetProperty(unit, propertyID, kAudioUnitScope_Global, 0, &actual, &size) == noErr,
                  size == deviceSize else { return nil }
            return actual
        }

        guard currentDevice() != device else { return }
        guard AudioUnitSetProperty(unit, propertyID, kAudioUnitScope_Global, 0, &device, deviceSize) == noErr,
              currentDevice() == device else { throw Failure.cannotSelect }
    }

    enum Failure: LocalizedError {
        case unavailable
        case cannotSelect

        var errorDescription: String? {
            switch self {
            case .unavailable: return "Выбранный микрофон недоступен. Подключите его или выберите другой в настройках голоса."
            case .cannotSelect: return "Не удалось включить выбранный микрофон. Выберите другой в настройках голоса."
            }
        }
    }

    private static func inputDevices() -> [AudioObjectID] {
        objectIDs(kAudioHardwarePropertyDevices, on: AudioObjectID(kAudioObjectSystemObject)).filter { device in
            guard property(kAudioDevicePropertyDeviceIsAlive, on: device, initial: UInt32(0)) == 1 else { return false }
            return objectIDs(kAudioDevicePropertyStreams, on: device, scope: kAudioObjectPropertyScopeInput).contains { stream in
                guard let format = property(kAudioStreamPropertyVirtualFormat, on: stream,
                                            initial: AudioStreamBasicDescription()) else { return false }
                return format.mChannelsPerFrame > 0 && format.mSampleRate.isFinite && format.mSampleRate > 0
            }
        }
    }

    private static func objectIDs(_ selector: AudioObjectPropertySelector, on object: AudioObjectID,
                                  scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: stride) else { return [] }

        let capacity = size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size / stride))
        let status = ids.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        }
        guard status == noErr, size <= capacity, size.isMultiple(of: stride) else { return [] }
        return Array(ids.prefix(Int(size / stride)))
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, on object: AudioObjectID) -> String? {
        // Core Audio transfers ownership of both the device UID and the display name.
        guard let value = property(selector, on: object, initial: nil as Unmanaged<CFString>?) ?? nil else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func property<T>(_ selector: AudioObjectPropertySelector, on object: AudioObjectID, initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var result = initial
        let expected = UInt32(MemoryLayout<T>.size)
        var size = expected
        let status = withUnsafeMutableBytes(of: &result) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr && size == expected ? result : nil
    }
}
