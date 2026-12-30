import AppKit
import Carbon
import SwiftUI

@MainActor
final class VoiceShortcut: ObservableObject {
    private struct Combination {
        static let requiredModifiers = UInt32(controlKey | optionKey | cmdKey)
        static let supportedModifiers = requiredModifiers | UInt32(shiftKey)

        let keyCode: UInt32
        let modifiers: UInt32

        var label: String {
            let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
                .filter { modifiers & UInt32($0.0) != 0 }
                .map(\.1).joined()
            return symbols + keyLabel
        }

        private var keyLabel: String {
            switch Int(keyCode) {
            case kVK_Space: return "Пробел"
            case kVK_Return: return "↩"
            case kVK_Tab: return "⇥"
            case kVK_Delete: return "⌫"
            case kVK_ForwardDelete: return "⌦"
            case kVK_Escape: return "⎋"
            case kVK_LeftArrow: return "←"
            case kVK_RightArrow: return "→"
            case kVK_UpArrow: return "↑"
            case kVK_DownArrow: return "↓"
            case kVK_Home: return "Home"
            case kVK_End: return "End"
            case kVK_PageUp: return "Page Up"
            case kVK_PageDown: return "Page Down"
            default: break
            }

            let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9,
                                kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17,
                                kVK_F18, kVK_F19, kVK_F20]
            if let index = functionKeys.firstIndex(of: Int(keyCode)) { return "F\(index + 1)" }

            guard let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let layoutData = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData),
                  let bytes = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(layoutData).takeUnretainedValue())
            else { return "Клавиша \(keyCode)" }
            var deadKeyState: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) {
                UCKeyTranslate($0, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                               UInt32(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                               characters.count, &length, &characters)
            }
            guard status == noErr, length > 0 else { return "Клавиша \(keyCode)" }
            return String(utf16CodeUnits: characters, count: length).uppercased()
        }
    }

    private static let combinationKey = "voiceShortcut.combination"
    private static let enabledKey = "voiceShortcut.enabled"
    private static let signature: UInt32 = 0x4E4B5643  // NKVC
    private static var nextHotKeyID: UInt32 = 0

    private let defaults: UserDefaults
    private var onPress: (() -> Void)?
    private var onRelease: (() -> Void)?
    private var onCancel: (() -> Void)?
    private let readOption: () -> OptionHold.Sample
    private var optionHold = OptionHold()
    private var poll: Timer?
    private var assigningOption = false
    private var isPressed = false
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var hotKeyID: UInt32?
    private var monitor: Any?
    private weak var recordingWindow: NSWindow?

    @Published private var custom: Combination?
    @Published private var registered: Combination?
    @Published private(set) var isEnabled: Bool
    @Published private(set) var isRecording = false
    @Published private(set) var error: String?

    var isAvailable: Bool { registered != nil || poll != nil }
    var canRestoreDefault: Bool { !isEnabled || custom != nil || error != nil }
    var label: String {
        guard isEnabled else { return "Выключено" }
        return (registered ?? custom)?.label ?? "⌥ Option"
    }

    init(defaults: UserDefaults = .standard, readOption: @escaping () -> OptionHold.Sample = OptionHold.Sample.current) {
        self.defaults = defaults
        self.readOption = readOption
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        if let values = defaults.array(forKey: Self.combinationKey) as? [UInt32], values.count == 2,
           values[0] <= UInt16.max, values[1] & ~Combination.supportedModifiers == 0,
           values[1] & Combination.requiredModifiers != 0 {
            custom = Combination(keyCode: values[0], modifiers: values[1])
        }
    }

    isolated deinit {
        poll?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    func start(onPress: @escaping () -> Void, onRelease: @escaping () -> Void, onCancel: @escaping () -> Void) {
        guard self.onPress == nil else { return }
        self.onPress = onPress
        self.onRelease = onRelease
        self.onCancel = onCancel
        registerSavedCombination()
    }

    func stop() {
        unregister()
        onPress = nil
        onRelease = nil
        onCancel = nil
        endRecording()
        removeHandler()
    }

    func beginRecording() {
        guard !isRecording, let window = NSApp.keyWindow else { return }
        error = nil
        recordingWindow = window
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.record(event)
        }
        unregister()
    }

    func cancelRecording() {
        guard isRecording else { return }
        endRecording()
        error = nil
        registerSavedCombination()
    }

    func cancelRecording(in window: NSWindow?) {
        if window === recordingWindow { cancelRecording() }
    }

    func disable() {
        endRecording()
        unregister()
        removeHandler()
        error = nil
        isEnabled = false
        defaults.set(false, forKey: Self.enabledKey)
    }

    func restoreDefault() {
        assign(nil)
    }

    private func record(_ event: NSEvent) -> NSEvent? {
        guard event.window === recordingWindow else { return event }
        if event.type == .flagsChanged {
            let modifiers = event.modifierFlags.intersection([.option, .shift, .command, .control, .function])
            let optionKeyChanged = event.keyCode == kVK_Option || event.keyCode == kVK_RightOption
            if optionKeyChanged && modifiers.isEmpty && assigningOption { assign(nil) }
            else { assigningOption = optionKeyChanged && modifiers == .option }
            return event
        }
        assigningOption = false
        guard !event.isARepeat else { return nil }
        let flags = event.modifierFlags
        let keyCode = UInt32(event.keyCode)
        var modifiers: UInt32 = 0
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if keyCode == kVK_Escape, modifiers == 0 {
            cancelRecording()
        } else if modifiers & Combination.requiredModifiers == 0 {
            error = "Нажмите клавишу вместе с ⌃, ⌥ или ⌘."
        } else {
            assign(Combination(keyCode: keyCode, modifiers: modifiers))
        }
        return nil
    }

    private func endRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recordingWindow = nil
        assigningOption = false
        isRecording = false
    }

    private func assign(_ combination: Combination?) {
        endRecording()
        unregister()
        let status = register(combination)
        guard status == noErr else {
            let rejectedLabel = combination?.label
            registerSavedCombination()
            error = registrationError(status, label: rejectedLabel)
            if onPress == nil { removeHandler() }
            return
        }
        if onPress == nil {
            unregister()
            removeHandler()
        }
        custom = combination
        isEnabled = true
        defaults.set(true, forKey: Self.enabledKey)
        if let combination {
            defaults.set([Int(combination.keyCode), Int(combination.modifiers)], forKey: Self.combinationKey)
        } else {
            defaults.removeObject(forKey: Self.combinationKey)
        }
        error = nil
    }

    private func registerSavedCombination() {
        guard onPress != nil, isEnabled, !isRecording else { return }
        let status = register(custom)
        error = status == noErr ? nil : registrationError(status, label: custom?.label)
    }

    private func register(_ combination: Combination?) -> OSStatus {
        if let combination { return registerHotKey(combination) }
        optionHold = OptionHold()
        _ = optionHold.update(readOption())
        // A common-mode timer keeps observing release during menus and window drags.
        let timer = Timer(timeInterval: 0.035, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, timer === self.poll else { return }
                self.sampleOption(self.readOption())
            }
        }
        timer.tolerance = 0.005
        poll = timer
        RunLoop.main.add(timer, forMode: .common)
        return noErr
    }

    private func sampleOption(_ sample: OptionHold.Sample) {
        switch optionHold.update(sample) {
        case .start: isPressed = true; onPress?()
        case .send: isPressed = false; onRelease?()
        case .cancel: isPressed = false; onCancel?()
        case nil: break
        }
    }

    private func registerHotKey(_ combination: Combination) -> OSStatus {
        let target = GetApplicationEventTarget()
        if handler == nil {
            let types = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
            ]
            let status = InstallEventHandler(target, { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    Unmanaged<VoiceShortcut>.fromOpaque(context).takeUnretainedValue().handle(event)
                }
            }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return status }
        }
        Self.nextHotKeyID &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: Self.nextHotKeyID)
        let status = RegisterEventHotKey(combination.keyCode, combination.modifiers, id, target,
                                         OptionBits(kEventHotKeyExclusive), &hotKey)
        if status == noErr {
            hotKeyID = id.id
            registered = combination
        }
        return status
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, id.signature == Self.signature, id.id == hotKeyID else {
            return OSStatus(eventNotHandledErr)
        }
        if GetEventKind(event) == UInt32(kEventHotKeyPressed) {
            guard !isPressed else { return noErr }
            isPressed = true
            onPress?()
        } else if isPressed {
            isPressed = false
            onRelease?()
        }
        return noErr
    }

    private func unregister() {
        poll?.invalidate()
        poll = nil
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        hotKeyID = nil
        registered = nil
        if isPressed {
            isPressed = false
            onCancel?()
        }
    }

    private func removeHandler() {
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    private func registrationError(_ status: OSStatus, label: String?) -> String {
        if status == eventHotKeyExistsErr {
            return label.map { "Сочетание \($0) уже занято." } ?? "Это сочетание уже занято."
        }
        return "Не удалось назначить сочетание (\(status))."
    }
}

struct VoiceShortcutPicker: View {
    @ObservedObject var shortcut: VoiceShortcut

    var body: some View {
        LabeledContent("Удерживать для записи") {
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 8) {
                    if shortcut.isRecording {
                        Text("Нажмите ⌥ или сочетание…").foregroundStyle(.secondary)
                        Button("Отмена", action: shortcut.cancelRecording)
                    } else {
                        Button(shortcut.isEnabled ? shortcut.label : "Назначить…", action: shortcut.beginRecording)
                            .accessibilityHint("Изменить сочетание клавиш")
                        Menu {
                            Button("По умолчанию (⌥ Option)", action: shortcut.restoreDefault)
                                .disabled(!shortcut.canRestoreDefault)
                            Button("Отключить", action: shortcut.disable)
                                .disabled(!shortcut.isEnabled)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Настройки сочетания клавиш")
                    }
                }
                if let error = shortcut.error {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear { shortcut.cancelRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) {
            shortcut.cancelRecording(in: $0.object as? NSWindow)
        }
    }
}
