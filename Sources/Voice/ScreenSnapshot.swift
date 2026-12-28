import AppKit
import ScreenCaptureKit

// Keep a small fingerprint between checks. Compare edges, so a blinking caret or
// a changed clock won't spend another vision request on the same view.
struct ScreenFingerprint: Equatable, Sendable {
    let rows: [UInt32]
    let brightness: Int
    let isUniform: Bool

    nonisolated init?(_ image: CGImage) {
        let width = 33, height = 24
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        isUniform = UnsafeBufferPointer(start: pixels, count: width * height).allSatisfy { $0 == pixels[0] }
        var sum = 0
        var edges = [UInt32]()
        for y in 0..<height {
            var row: UInt32 = 0
            for x in 0..<(width - 1) {
                let i = y * width + x
                sum += Int(pixels[i])
                if Int(pixels[i]) - Int(pixels[i + 1]) >= 4 { row |= 1 << x }
            }
            edges.append(row)
        }
        rows = edges
        brightness = sum / (height * (width - 1))
    }

    func resembles(_ previous: Self) -> Bool {
        abs(brightness - previous.brightness) < 8 &&
        zip(rows, previous.rows).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount } < 12
    }
}

@MainActor
enum ScreenSnapshot {
    enum Skip: Error {
        case unauthorized, noWindow, contextChanged

        var status: String {
            switch self {
            case .noWindow: "Нет доступного окна другого приложения"
            case .unauthorized: "Нет доступа к экрану"
            case .contextChanged: "Активное окно сменилось"
            }
        }
    }

    enum Failure: Error {
        case encodingFailed
    }

    struct Result {
        let jpeg: Data
        let fingerprint: ScreenFingerprint?
        fileprivate let target: Target

        @MainActor var isCurrent: Bool {
            !Task.isCancelled && ScreenSnapshot.authorized && ScreenSnapshot.currentTarget() == target
        }
    }

    fileprivate struct Target: Equatable {
        let processID: pid_t
        let windowID: CGWindowID
        let workspaceGeneration: UInt64
    }

    static var authorized: Bool { CGPreflightScreenCaptureAccess() }

    // This can show system UI. Call it only after an explicit user action.
    static func requestAccess() -> Bool { authorized || CGRequestScreenCaptureAccess() }

    // At key release retain only the foreground window's identity. A model may take
    // several seconds to decide whether the user asked to look at it.
    static func pinWindow() -> @MainActor () throws -> Void {
        let target = authorized ? currentTarget() : nil
        return {
            guard authorized else { throw Skip.unauthorized }
            guard let target else { throw Skip.noWindow }
            try requireCurrent(target)
        }
    }

    static func capture() async throws -> Data { try await captureCurrent().jpeg }

    static func captureCurrent() async throws -> Result {
        try Task.checkCancellation()
        guard authorized else { throw Skip.unauthorized }
        guard let target = currentTarget() else { throw Skip.noWindow }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try requireCurrent(target)
            guard let window = content.windows.first(where: {
                $0.windowID == target.windowID && $0.isOnScreen && $0.owningApplication?.processID == target.processID
            }) else { throw Skip.noWindow }

            let filter = SCContentFilter(desktopIndependentWindow: window)
            guard let size = pixelSize(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale)) else {
                throw Skip.noWindow
            }
            let configuration = SCStreamConfiguration()
            configuration.width = size.width
            configuration.height = size.height
            configuration.showsCursor = false
            configuration.includeChildWindows = false
            configuration.ignoreShadowsSingleWindow = true
            try requireCurrent(target)

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            try requireCurrent(target)
            let (jpeg, fingerprint) = try await encode(image)
            try requireCurrent(target)
            return Result(jpeg: jpeg, fingerprint: fingerprint, target: target)
        } catch {
            try requireCurrent(target)
            if (error as? SCStreamError)?.code == .userDeclined { throw Skip.unauthorized }
            throw error
        }
    }

    private nonisolated static func encode(_ image: CGImage) async throws -> (Data, ScreenFingerprint?) {
        try Task.checkCancellation()
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg,
                                                                        properties: [.compressionFactor: 0.8]) else {
            throw Failure.encodingFailed
        }
        return (jpeg, ScreenFingerprint(image))
    }

    private static func requireCurrent(_ target: Target) throws {
        try Task.checkCancellation()
        guard authorized else { throw Skip.unauthorized }
        guard currentTarget() == target else { throw Skip.contextChanged }
    }

    private static func currentTarget() -> Target? {
        let workspace = NSWorkspace.shared
        guard workspaceState.canCapture, NSApp?.isActive != true, NSApp?.keyWindow == nil,
              sessionAllowsCapture(CGSessionCopyCurrentDictionary() as? [String: Any]),
              let application = workspace.frontmostApplication, application.activationPolicy == .regular,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              application.bundleIdentifier != "com.khodyrev.supergemdesktop" else { return nil }
        let processID = application.processIdentifier
        let awakeDisplays = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  CGDisplayIsAsleep(id) == 0 else { return nil }
            return CGDisplayBounds(id)
        }
        guard !awakeDisplays.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
              let windowID = frontWindowID(windows, processID: processID, awakeDisplays: awakeDisplays) else { return nil }
        return Target(processID: processID, windowID: windowID, workspaceGeneration: workspaceState.generation)
    }

    static func sessionAllowsCapture(_ session: [String: Any]?) -> Bool {
        // CGSession.h uses different prefixes for the console and login keys.
        guard let session,
              session["kCGSSessionOnConsoleKey"] as? Bool == true,
              session["kCGSessionLoginDoneKey"] as? Bool == true else { return false }
        // The lock marker is optional and is separate from the on-console flag.
        guard let locked = session["CGSSessionScreenIsLocked"] else { return true }
        return locked as? Bool == false
    }

    static func frontWindowID(_ windows: [[String: Any]], processID: pid_t, awakeDisplays: [CGRect]) -> CGWindowID? {
        // Core Graphics returns on-screen windows in front-to-back order. Match that one window in ScreenCaptureKit.
        let window = windows.first { window in
            window[kCGWindowOwnerPID as String] as? pid_t == processID
                && window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.normalWindow))
                && (window[kCGWindowAlpha as String] as? Double ?? 0) > 0
        }
        guard let window,
              let sharing = window[kCGWindowSharingState as String] as? UInt32, sharing != CGWindowSharingType.none.rawValue,
              let rawBounds = window[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary), !bounds.isEmpty,
              awakeDisplays.contains(where: { !$0.intersection(bounds).isEmpty }),
              let id = window[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID else { return nil }
        return id
    }

    static func pixelSize(points: CGSize, scale: CGFloat) -> (width: Int, height: Int)? {
        let width = points.width * scale
        let height = points.height * scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let ratio = min(1, 1280 / max(width, height))
        return (max(1, Int((width * ratio).rounded())), max(1, Int((height * ratio).rounded())))
    }

    private static let workspaceState = WorkspaceState()

    @MainActor
    private final class WorkspaceState {
        private(set) var generation: UInt64 = 0
        private var sessionActive = true
        private var sleeping = false
        private var screensSleeping = false
        private var screenLocked = false
        private var observers: [NSObjectProtocol] = []

        var canCapture: Bool { sessionActive && !sleeping && !screensSleeping && !screenLocked }

        private static let screenDidLock = Notification.Name("com.apple.screenIsLocked")
        private static let screenDidUnlock = Notification.Name("com.apple.screenIsUnlocked")

        init() {
            let names: [Notification.Name] = [
                NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification
            ]
            observers = names.map { name in
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.workspaceChanged(name) }
                }
            }
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.workspaceChanged(NSWindow.didBecomeKeyNotification) }
            })
            for name in [Self.screenDidLock, Self.screenDidUnlock] {
                observers.append(DistributedNotificationCenter.default().addObserver(forName: name, object: nil,
                                                                                    queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.workspaceChanged(name) }
                })
            }
        }

        private func workspaceChanged(_ name: Notification.Name) {
            generation &+= 1
            switch name {
            case NSWorkspace.sessionDidResignActiveNotification: sessionActive = false
            case NSWorkspace.sessionDidBecomeActiveNotification: sessionActive = true
            case NSWorkspace.willSleepNotification: sleeping = true
            case NSWorkspace.didWakeNotification: sleeping = false
            case NSWorkspace.screensDidSleepNotification: screensSleeping = true
            case NSWorkspace.screensDidWakeNotification: screensSleeping = false
            case Self.screenDidLock: screenLocked = true
            case Self.screenDidUnlock: screenLocked = false
            default: break
            }
        }
    }
}
