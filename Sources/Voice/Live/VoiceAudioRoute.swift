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
    var outputIsBluetooth: Bool { output.map(Self.bluetooth.contains) ?? false }
    var preferVoiceProcessing: Bool {
        ![input, output].compactMap { $0 }.contains(where: Self.bluetooth.contains)
    }

    private static func property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static var current: Self {
        func transport(_ selector: AudioObjectPropertySelector) -> UInt32? {
            guard let id = property(AudioObjectID(kAudioObjectSystemObject), selector), id != kAudioObjectUnknown else { return nil }
            return property(id, kAudioDevicePropertyTransportType)
        }
        return Self(input: transport(kAudioHardwarePropertyDefaultInputDevice),
                    output: transport(kAudioHardwarePropertyDefaultOutputDevice))
    }

    // macOS can keep the same device ID and 48 kHz sample rate while the headset
    // switches between hands-free input and stereo playback. Output latency changes.
    struct BluetoothOutput: Equatable {
        let device: AudioDeviceID
        let latency: UInt32
        let rate: Double

        static var current: Self? {
            guard let id = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
                  let transport = property(id, kAudioDevicePropertyTransportType), bluetooth.contains(transport),
                  let latency = property(id, kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput)
            else { return nil }
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var rate: Double = 0
            var size = UInt32(MemoryLayout<Double>.size)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
            return Self(device: id, latency: latency, rate: rate)
        }

        func changedProfile(to other: Self?) -> Bool {
            guard let other, device == other.device else { return false }
            return rate != other.rate || abs(Double(latency) - Double(other.latency)) > rate * 0.02
        }

        func waitForPlayback(until deadline: ContinuousClock.Instant) async throws {
            // Only wait on a genuine transition after capture. If another app keeps
            // the microphone open, the headset may stay in duplex mode indefinitely.
            guard changedProfile(to: Self.current) else { return }
            while .now < deadline && changedProfile(to: Self.current) {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(120))
        }
    }
}
