import CoreAudio
import Foundation

/// VoiceProcessingIO aggregates the mic and speakers and requires matching
/// client formats. A Bluetooth headset typically switches sample rate as soon
/// as the mic opens. Its own duplex route does not need that aggregate device.
struct VoiceAudioRoute {
    let input: UInt32?
    let output: UInt32?

    private static let bluetooth: Set<UInt32> = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]
    var headset: Bool {
        guard let input, let output else { return false }
        return Self.bluetooth.contains(input) && Self.bluetooth.contains(output)
    }
    var preferVoiceProcessing: Bool {
        ![input, output].compactMap { $0 }.contains(where: Self.bluetooth.contains)
    }

    static var current: Self {
        func property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
            return value
        }
        func transport(_ selector: AudioObjectPropertySelector) -> UInt32? {
            guard let id = property(AudioObjectID(kAudioObjectSystemObject), selector), id != kAudioObjectUnknown else { return nil }
            return property(id, kAudioDevicePropertyTransportType)
        }
        return Self(input: transport(kAudioHardwarePropertyDefaultInputDevice),
                    output: transport(kAudioHardwarePropertyDefaultOutputDevice))
    }
}
