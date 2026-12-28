import CoreAudio
import Darwin
import Foundation
import OSLog

/// Shares a Core Audio duck request between overlapping reply playbacks.
@MainActor
final class VoiceDucking {
    typealias Lease = UUID

    struct Backend {
        let outputDevice: @MainActor () -> AudioDeviceID?
        let setLevel: @MainActor (AudioDeviceID, Float32, Float32) -> OSStatus
        let observeOutput: @MainActor (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?
    }

    static let shared = VoiceDucking(backend: CoreAudioDucking.backend)
    private static let log = Logger(subsystem: "com.khodyrev.supergemdesktop", category: "VoiceDucking")

    private let backend: Backend?
    private var leases: Set<Lease> = []
    private var currentOutput: AudioDeviceID?
    private var duckedDevices: Set<AudioDeviceID> = []
    private var stopObserving: (@MainActor () -> Void)?
    private var restorationRetry: Task<Void, Never>?

    init(backend: Backend?) {
        self.backend = backend
    }

    func begin() -> Lease {
        let lease = Lease()
        leases.insert(lease)
        if stopObserving == nil {
            stopObserving = backend?.observeOutput { [weak self] in self?.updateOutput() }
        }
        updateOutput()
        return lease
    }

    func end(_ lease: Lease) {
        guard leases.remove(lease) != nil, leases.isEmpty else { return }
        updateOutput()
    }

    func endAll() {
        leases.removeAll()
        updateOutput()
    }

    private func updateOutput() {
        guard let backend else { return }
        currentOutput = leases.isEmpty ? nil : backend.outputDevice()
        restoreInactiveOutputs(using: backend)

        if let currentOutput, !duckedDevices.contains(currentOutput),
           backend.setLevel(currentOutput, 0.25, 0.08) == noErr {
            duckedDevices.insert(currentOutput)
        }

        if leases.isEmpty {
            stopObserving?()
            stopObserving = nil
        }
        retryRestoringInactiveOutputs(using: backend)
    }

    private var inactiveOutputs: Set<AudioDeviceID> {
        duckedDevices.filter { $0 != currentOutput }
    }

    private func restoreInactiveOutputs(using backend: Backend) {
        for device in inactiveOutputs {
            let status = backend.setLevel(device, 1, 0.25)
            // A disconnected device may already have lost its HAL object.
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                duckedDevices.remove(device)
            }
        }
    }

    private func retryRestoringInactiveOutputs(using backend: Backend) {
        guard !inactiveOutputs.isEmpty else {
            restorationRetry?.cancel()
            restorationRetry = nil
            return
        }
        guard restorationRetry == nil else { return }
        restorationRetry = Task { [weak self] in
            for delay in [150, 300, 600] {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
                guard let self else { return }
                self.restoreInactiveOutputs(using: backend)
                if self.inactiveOutputs.isEmpty {
                    self.restorationRetry = nil
                    return
                }
            }
            self?.restorationRetry = nil
            Self.log.error("Core Audio could not release a voice duck request")
        }
    }
}

@MainActor
private enum CoreAudioDucking {
    // AudioDeviceDuck is exported by Core Audio but has no public header.
    // Chromium uses this ABI to release the calling HAL client's duck request.
    private typealias Duck = @convention(c) (AudioDeviceID, Float32, UnsafePointer<AudioTimeStamp>?, Float32) -> OSStatus
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    static let backend: VoiceDucking.Backend? = {
        let defaultSymbols = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let symbol = dlsym(defaultSymbols, "AudioDeviceDuck") else { return nil }
        let duck = unsafeBitCast(symbol, to: Duck.self)
        return VoiceDucking.Backend(
            outputDevice: defaultOutput,
            setLevel: { device, level, ramp in duck(device, level, nil, ramp) },
            observeOutput: observeDefaultOutput
        )
    }()

    private static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultOutput() -> AudioDeviceID? {
        var address = defaultOutputAddress
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func observeDefaultOutput(_ onChange: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        var address = defaultOutputAddress
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor in onChange() }
        }
        guard AudioObjectAddPropertyListenerBlock(system, &address, .main, listener) == noErr else { return nil }
        return {
            var address = defaultOutputAddress
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
        }
    }
}
