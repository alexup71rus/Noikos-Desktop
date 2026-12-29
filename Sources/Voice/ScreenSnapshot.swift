import AppKit
import Combine
import CryptoKit
import ImageIO
import ScreenCaptureKit

/// Lightweight visual fingerprint of a captured frame (64×36 grayscale thumbnail,
/// or SHA-256 fallback for synthetic non-image payloads) used to skip unchanged
/// screens before invoking a VLM.
struct ScreenFrameSignature: Equatable, Sendable {
    private static let width = 64
    private static let height = 36

    private let luma: [UInt8]?
    private let digest: Data?

    static func compute(from data: Data) -> Self {
        if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: width
           ] as CFDictionary),
           let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
           let base = context.data {
            context.interpolationQuality = .low
            context.draw(thumb, in: CGRect(x: 0, y: 0, width: width, height: height))
            let buffer = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: width * height)
            return Self(luma: Array(buffer), digest: nil)
        }
        return Self(luma: nil, digest: Data(SHA256.hash(data: data)))
    }

    func isUnchanged(from previous: Self, pixelDeltaThreshold: Int = 12,
                     maxChangedRatio: Double = 0.015, maxMeanDiff: Double = 0.01) -> Bool {
        if let a = luma, let b = previous.luma, a.count == b.count, !a.isEmpty {
            var changed = 0
            var totalDiff = 0
            for index in a.indices {
                let diff = abs(Int(a[index]) - Int(b[index]))
                totalDiff += diff
                if diff > pixelDeltaThreshold { changed += 1 }
            }
            let ratio = Double(changed) / Double(a.count)
            let mean = Double(totalDiff) / Double(a.count * 255)
            return ratio < maxChangedRatio && mean < maxMeanDiff
        }
        if let a = digest, let b = previous.digest { return a == b }
        return false
    }
}

enum ScreenScope: String, Codable, Sendable {
    case display, window

    var title: String { self == .display ? "Весь экран" : "Активное окно" }
}

// The transcript can distinguish a new observation from an ordinary answer
// without keeping the image, window title, application or display identity.
struct ScreenCaptureInfo: Codable, Equatable, Sendable {
    let scope: ScreenScope
    let capturedAt: Date
}

struct ScreenCaptureDefaults: Decodable, Sendable {
    static let current = DefaultResources.load(Self.self, "ScreenCapture")

    struct Profile: Decodable, Sendable {
        let maximumPixelSize: Int
        let jpegQuality: Double
    }

    let liveMaximumJPEGBytes: Int
    let localRequest: Profile
    let request: Profile
    let automatic: Profile
}

@MainActor
enum ScreenSnapshot {
    enum Purpose: Sendable {
        case localRequest, request, automatic, live

        var profile: ScreenCaptureDefaults.Profile {
            switch self {
            case .localRequest: ScreenCaptureDefaults.current.localRequest
            case .request, .live: ScreenCaptureDefaults.current.request
            case .automatic: ScreenCaptureDefaults.current.automatic
            }
        }
    }

    enum Skip: Error {
        case unauthorized, noWindow, noDisplay, interrupted

        var status: String {
            switch self {
            case .noWindow: "Нет доступного окна другого приложения"
            case .noDisplay: "Нет доступного экрана"
            case .unauthorized: "Нет доступа к экрану"
            case .interrupted: "Просмотр экрана прерван"
            }
        }
    }

    enum Failure: Error {
        case encodingFailed
    }

    struct Result {
        let jpeg: Data
        let accessValid: @MainActor () -> Bool
        var capturedAt = Date()
        var windowContext: String? = nil
    }

    nonisolated static func formatWindowContext(app: String?, title: String?) -> String? {
        let cleanApp = app?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let combined: String
        if !cleanApp.isEmpty && !cleanTitle.isEmpty && cleanTitle != cleanApp {
            combined = "\(cleanApp) — \(cleanTitle)"
        } else if !cleanApp.isEmpty {
            combined = cleanApp
        } else {
            combined = cleanTitle
        }
        guard !combined.isEmpty else { return nil }
        let collapsed = combined.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(160))
    }

    private enum Target {
        case window(pid_t, CGWindowID, UInt64)
        case display(CGDirectDisplayID, UInt64)
    }

    typealias Capture = @MainActor (Purpose) async throws -> Result
    static var authorized: Bool { CGPreflightScreenCaptureAccess() }
    static var userIdleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    // Only the explicit permission action may show a macOS prompt.
    static func requestAccess() -> Bool { authorized || CGRequestScreenCaptureAccess() }

    // Remember the target, never the pixels, until the request is confirmed.
    // Moving the pointer to another monitor must not redirect a delayed request.
    static func prepare(_ scope: ScreenScope) -> Capture {
        let target = !Task.isCancelled && authorized ? currentTarget(scope) : nil
        return { purpose in
            try Task.checkCancellation()
            guard authorized else { throw Skip.unauthorized }
            guard let target else { throw scope == .display ? Skip.noDisplay : Skip.noWindow }
            return try await capture(target, purpose: purpose)
        }
    }

    private static func capture(_ target: Target, purpose: Purpose) async throws -> Result {
        try requireAccess(target)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try requireAccess(target)
            let filter: SCContentFilter
            let configuration = SCStreamConfiguration()
            let windowContext: String?
            switch target {
            case let .window(owner, id, _):
                guard let window = content.windows.first(where: {
                    $0.windowID == id && $0.isOnScreen && $0.owningApplication?.processID == owner
                }) else { throw Skip.noWindow }
                filter = SCContentFilter(desktopIndependentWindow: window)
                configuration.includeChildWindows = false
                configuration.ignoreShadowsSingleWindow = true
                windowContext = formatWindowContext(app: window.owningApplication?.applicationName, title: window.title)
            case let .display(id, _):
                guard let display = content.displays.first(where: { $0.displayID == id }) else { throw Skip.noDisplay }
                // Omit our floating character, captions and input panel. Keep ordinary windows,
                // including the chat, where the user sees them.
                let panels = NSApp.windows.filter { $0.styleMask.contains(.nonactivatingPanel) && $0.isVisible }
                let overlays = content.windows.filter { window in
                    window.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier &&
                        panels.contains { $0.windowNumber == Int(window.windowID) }
                }
                filter = SCContentFilter(display: display, excludingWindows: overlays)
                filter.includeMenuBar = true
                configuration.includeChildWindows = true
                let front = NSWorkspace.shared.frontmostApplication
                let app: String?
                let title: String?
                if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    let pid = front.processIdentifier
                    app = front.localizedName
                    var matchedTitle: String?
                    for candidate in content.windows {
                        guard candidate.isOnScreen, candidate.windowLayer == 0,
                              candidate.owningApplication?.processID == pid,
                              let value = candidate.title, !value.isEmpty else { continue }
                        matchedTitle = value
                        break
                    }
                    title = matchedTitle
                } else {
                    app = nil
                    title = nil
                }
                windowContext = formatWindowContext(app: app, title: title)
            }
            guard let size = pixelSize(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale),
                                       purpose: purpose) else { throw Failure.encodingFailed }
            configuration.width = size.width
            configuration.height = size.height
            configuration.showsCursor = false
            try requireAccess(target)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let capturedAt = Date()
            try requireAccess(target)
            let jpeg = try await encode(image, purpose: purpose)
            try requireAccess(target)
            return Result(jpeg: jpeg, accessValid: { (try? requireAccess(target)) != nil },
                          capturedAt: capturedAt, windowContext: windowContext)
        } catch {
            try requireAccess(target)
            if (error as? SCStreamError)?.code == .userDeclined { throw Skip.unauthorized }
            throw error
        }
    }

    nonisolated static func encode(_ image: CGImage, purpose: Purpose) async throws -> Data {
        try Task.checkCancellation()

        let points = CGSize(width: image.width, height: image.height)
        guard var size = pixelSize(points: points, scale: 1, purpose: purpose) else {
            throw Failure.encodingFailed
        }
        // Keep the requested quality. Only very detailed Live frames may need
        // fewer pixels to leave room for base64 and the WebSocket envelope.
        let budget = ScreenCaptureDefaults.current.liveMaximumJPEGBytes
        while true {
            try Task.checkCancellation()
            let data = try jpeg(image, size: size, quality: purpose.profile.jpegQuality)
            guard purpose == .live, data.count > budget else { return data }
            guard budget > 0, max(size.width, size.height) > 1 else { throw Failure.encodingFailed }
            let factor = sqrt(Double(budget) / Double(data.count)) * 0.94
            size = (max(1, Int(Double(size.width) * factor)), max(1, Int(Double(size.height) * factor)))
        }
    }

    private nonisolated static func jpeg(_ image: CGImage, size: (width: Int, height: Int), quality: Double) throws -> Data {
        let output: CGImage
        if size.width == image.width && size.height == image.height {
            output = image
        } else {
            guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw Failure.encodingFailed
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            guard let resized = context.makeImage() else { throw Failure.encodingFailed }
            output = resized
        }

        guard let jpeg = NSBitmapImageRep(cgImage: output).representation(
            using: .jpeg, properties: [.compressionFactor: quality]
        ) else {
            throw Failure.encodingFailed
        }
        return jpeg
    }

    private static func requireAccess(_ target: Target) throws {
        try Task.checkCancellation()
        guard authorized else { throw Skip.unauthorized }
        // A lock or sleep invalidates the authorization for this capture.
        // Changes of app, window, tab or Space are unrelated to that authorization.
        let generation: UInt64
        switch target {
        case .window(_, _, let session): generation = session
        case .display(let id, let session):
            guard CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else { throw Skip.noDisplay }
            generation = session
        }
        guard sessionAvailableNow, workspaceState.generation == generation else { throw Skip.interrupted }
    }

    private static var sessionAvailableNow: Bool {
        workspaceState.canCapture && sessionAllowsCapture(CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    // Both NSScreen.frame and NSEvent.mouseLocation are in AppKit points, including
    // negative origins and mixed Retina scales. Do not silently use the main screen.
    static func displayID(at point: CGPoint, screens: [(CGDirectDisplayID, CGRect)]) -> CGDirectDisplayID? {
        if let match = screens.first(where: { $0.1.contains(point) }) { return match.0 }
        // AppKit can report the pointer exactly on the outer top/right edge.
        // Prefer normal half-open frames at seams, and never bridge a display gap.
        let edges = screens.filter { _, frame in
            !frame.isEmpty && point.x >= frame.minX && point.x <= frame.maxX &&
                point.y >= frame.minY && point.y <= frame.maxY
        }
        return edges.count == 1 ? edges.first?.0 : nil
    }

    private static func currentTarget(_ scope: ScreenScope) -> Target? {
        guard sessionAvailableNow else { return nil }
        if scope == .display {
            let screens = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, CGRect)? in
                guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                      CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else { return nil }
                return (id, screen.frame)
            }
            guard let id = displayID(at: NSEvent.mouseLocation, screens: screens) else { return nil }
            return .display(id, workspaceState.generation)
        }
        let workspace = NSWorkspace.shared
        guard NSApp?.isActive != true, NSApp?.keyWindow == nil,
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
        return .window(processID, windowID, workspaceState.generation)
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

    nonisolated static func pixelSize(points: CGSize, scale: CGFloat, purpose: Purpose = .automatic)
        -> (width: Int, height: Int)? {
        let width = points.width * scale
        let height = points.height * scale
        guard scale > 0, width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let ratio = min(1, CGFloat(purpose.profile.maximumPixelSize) / max(width, height))
        return (max(1, Int((width * ratio).rounded())), max(1, Int((height * ratio).rounded())))
    }

    private static let workspaceState = WorkspaceState()
    static var sessionAvailable: AnyPublisher<Bool, Never> {
        workspaceState.$canCapture.eraseToAnyPublisher()
    }

    @MainActor
    private final class WorkspaceState {
        private(set) var generation: UInt64 = 0
        private var sessionActive = true
        private var sleeping = false
        private var screensSleeping = false
        private var screenLocked = false
        private var observers: [NSObjectProtocol] = []

        @Published private(set) var canCapture = true

        private static let screenDidLock = Notification.Name("com.apple.screenIsLocked")
        private static let screenDidUnlock = Notification.Name("com.apple.screenIsUnlocked")

        init() {
            let names: [Notification.Name] = [
                NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification
            ]
            observers = names.map { name in
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.workspaceChanged(name) }
                }
            }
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
            default: return
            }
            canCapture = sessionActive && !sleeping && !screensSleeping && !screenLocked
        }
    }
}
