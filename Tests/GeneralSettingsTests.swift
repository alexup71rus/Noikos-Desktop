import AppKit
import CoreServices
import ServiceManagement
import XCTest
@testable import NoikosDesktop

@MainActor
final class GeneralSettingsTests: XCTestCase {
    func testRecognizesLoginAppleEventAndIgnoresManualLaunch() async {
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertFalse(GeneralSettings.launchedAtLogin(nil))
        XCTAssertFalse(GeneralSettings.launchedAtLogin(event))
        event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsServiceItem), forKeyword: keyAEPropData)
        XCTAssertFalse(GeneralSettings.launchedAtLogin(event))
        event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        XCTAssertTrue(GeneralSettings.launchedAtLogin(event))
    }

    func testAppearanceDefaultsToSystemAndPersistsAcrossInstances() async throws {
        let suite = "GeneralSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loginItem = StubLoginItem()
        let settings = GeneralSettings(defaults: defaults, loginItem: loginItem.service)

        XCTAssertEqual(settings.appearance, .system)
        XCTAssertNil(settings.appearance.appKitAppearance)
        settings.appearance = .dark
        let reopened = GeneralSettings(defaults: defaults, loginItem: loginItem.service)
        XCTAssertEqual(reopened.appearance.appKitAppearance?.name, .darkAqua)
        reopened.appearance = .light
        XCTAssertEqual(settings.appearance, .dark)
        XCTAssertEqual(GeneralSettings(defaults: defaults, loginItem: loginItem.service).appearance.appKitAppearance?.name, .aqua)
        XCTAssertEqual(loginItem.statusReads, 0)
    }

    func testLaunchAtLoginTracksApprovalAndCanBeTurnedOff() async throws {
        let suite = "GeneralSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loginItem = StubLoginItem()
        let settings = GeneralSettings(defaults: defaults, loginItem: loginItem.service)

        settings.refreshLoginItem()
        XCTAssertEqual(settings.loginItemStatus, .notRegistered)
        XCTAssertEqual(loginItem.registerCalls, 0)
        settings.setLaunchAtLogin(true)
        XCTAssertEqual(settings.loginItemStatus, .requiresApproval)
        XCTAssertNil(settings.loginItemError)

        loginItem.status = .enabled
        settings.refreshLoginItem()
        XCTAssertEqual(settings.loginItemStatus, .enabled)
        settings.setLaunchAtLogin(false)
        XCTAssertEqual(settings.loginItemStatus, .notRegistered)
        XCTAssertEqual(loginItem.unregisterCalls, 1)
    }

    func testLocalBuildRegistersOnlyOnRequestAndHonorsSystemApproval() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let native = StubLoginItem()
        native.status = .notFound
        var approval: SMAppService.Status = .notFound
        let directory = fixture.root.appendingPathComponent("LaunchAgents")
        let app = fixture.root.appendingPathComponent("Noikos Desktop.app")
        let local = LocalLoginItem(directory: directory, app: app, identifier: "test.noikos",
                                   approval: { _ in approval })
        let service = local.service(native: native.service)
        let settings = GeneralSettings(defaults: fixture.defaults, loginItem: service)
        settings.refreshLoginItem()
        XCTAssertEqual(settings.loginItemStatus, .notRegistered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        settings.setLaunchAtLogin(true)
        XCTAssertEqual(settings.loginItemStatus, .enabled)
        XCTAssertEqual(native.registerCalls, 0)
        let data = try Data(contentsOf: local.url)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/usr/bin/open", "-g", app.path, "--args", "--background"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertNil(plist["KeepAlive"])
        approval = .requiresApproval
        settings.refreshLoginItem()
        XCTAssertEqual(settings.loginItemStatus, .requiresApproval)
        settings.setLaunchAtLogin(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.url.path))
        XCTAssertEqual(settings.loginItemStatus, .notRegistered)
        native.status = .requiresApproval
        settings.setLaunchAtLogin(true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.url.path))
        XCTAssertEqual(settings.loginItemStatus, .requiresApproval)
        native.status = .notRegistered
        settings.setLaunchAtLogin(true)
        XCTAssertEqual(native.registerCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.url.path))
    }

    func testLoginItemFollowsOnlyThePreviouslyRegisteredInstallation() throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let native = StubLoginItem()
        native.status = .notFound
        func item(_ name: String) -> LocalLoginItem {
            LocalLoginItem(directory: fixture.root, app: fixture.root.appendingPathComponent(name),
                           identifier: "test.noikos", approval: { _ in .enabled })
        }
        let old = item("SuperGem Desktop.app")
        let current = item("Noikos Desktop.app")
        try current.updateInstalledPath()
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.url.path))
        try old.service(native: native.service).register()
        let data = try Data(contentsOf: old.url)
        var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        plist["ProcessType"] = "Interactive"
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: old.url)
        try item("Other/Noikos Desktop.app").updateInstalledPath()
        XCTAssertEqual(old.service(native: native.service).status(), .enabled)
        try current.updateInstalledPath()
        try current.updateInstalledPath()
        XCTAssertEqual(current.service(native: native.service).status(), .enabled)
        XCTAssertEqual(old.service(native: native.service).status(), .notRegistered)
        let updated = try Data(contentsOf: current.url)
        let restored = try XCTUnwrap(PropertyListSerialization.propertyList(from: updated, format: nil) as? [String: Any])
        XCTAssertEqual(restored["ProcessType"] as? String, "Interactive")
    }

    func testLocalLoginItemDoesNotReplaceOrRemoveAnUnrelatedFile() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let native = StubLoginItem()
        native.status = .notFound
        let local = LocalLoginItem(directory: fixture.root, app: fixture.root.appendingPathComponent("Example.app"),
                                   identifier: "test.other", approval: { _ in .notFound })
        let service = local.service(native: native.service)
        let unrelated = Data("test".utf8)
        try unrelated.write(to: local.url)
        XCTAssertThrowsError(try service.register())
        try service.unregister()
        XCTAssertEqual(try Data(contentsOf: local.url), unrelated)
    }

    func testRegistrationFailureLeavesLaunchAtLoginOffAndCanBeRetried() async throws {
        let suite = "GeneralSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let loginItem = StubLoginItem()
        loginItem.registerError = CocoaError(.fileWriteNoPermission)
        let settings = GeneralSettings(defaults: defaults, loginItem: loginItem.service)

        settings.setLaunchAtLogin(true)
        XCTAssertEqual(settings.loginItemStatus, .notRegistered)
        XCTAssertNotNil(settings.loginItemError)

        loginItem.registerError = nil
        settings.setLaunchAtLogin(true)
        XCTAssertEqual(settings.loginItemStatus, .requiresApproval)
        XCTAssertNil(settings.loginItemError)
        XCTAssertEqual(loginItem.registerCalls, 2)

        settings.setLaunchAtLogin(false)
        XCTAssertEqual(settings.loginItemStatus, .notRegistered)
        XCTAssertEqual(loginItem.unregisterCalls, 1)
    }
}

private final class StubLoginItem {
    var status: SMAppService.Status = .notRegistered
    var registerError: Error?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0
    private(set) var statusReads = 0

    var service: LoginItemService {
        LoginItemService(status: {
            self.statusReads += 1
            return self.status
        }, register: {
            self.registerCalls += 1
            if let error = self.registerError { throw error }
            self.status = .requiresApproval
        }, unregister: {
            self.unregisterCalls += 1
            self.status = .notRegistered
        })
    }
}
