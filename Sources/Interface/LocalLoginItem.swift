import Foundation
import ServiceManagement

/// Some locally signed builds have no main-app service. Create a per-user
/// login item only on explicit opt-in and only when that service is absent.
/// A denied or pending native registration must always stay in macOS's hands.
struct LocalLoginItem {
    private struct Job: Codable, Equatable {
        let Label: String
        let ProgramArguments: [String]
        let RunAtLoad: Bool
        let LimitLoadToSessionType: String
        let AssociatedBundleIdentifiers: [String]
    }

    let url: URL
    private let job: Job
    private let approval: (URL) -> SMAppService.Status

    init(directory: URL, app: URL, identifier: String,
         approval: @escaping (URL) -> SMAppService.Status = { SMAppService.statusForLegacyPlist(at: $0) }) {
        let label = identifier + ".login"
        url = directory.appendingPathComponent(label + ".plist")
        job = Job(Label: label, ProgramArguments: ["/usr/bin/open", "-g", app.path, "--args", "--background"],
                  RunAtLoad: true, LimitLoadToSessionType: "Aqua", AssociatedBundleIdentifiers: [identifier])
        self.approval = approval
    }

    // Only migrate a login item previously created for this exact installation.
    func updateInstalledPath() throws {
        let path = URL(fileURLWithPath: job.ProgramArguments[2])
        guard path.lastPathComponent == "Noikos Desktop.app" else { return }
        let previous = path.deletingLastPathComponent().appendingPathComponent("SuperGem Desktop.app")
        guard !FileManager.default.fileExists(atPath: previous.path),
              let data = savedData, let entry = try? PropertyListDecoder().decode(Job.self, from: data),
              entry.Label == job.Label,
              entry.ProgramArguments == ["/usr/bin/open", "-g", previous.path, "--args", "--background"],
              entry.AssociatedBundleIdentifiers == job.AssociatedBundleIdentifiers,
              entry.RunAtLoad == job.RunAtLoad, entry.LimitLoadToSessionType == job.LimitLoadToSessionType else { return }
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
        plist["ProgramArguments"] = job.ProgramArguments
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url, options: .atomic)
    }

    private var installed: Bool {
        guard let data = savedData else { return false }
        return (try? PropertyListDecoder().decode(Job.self, from: data)) == job
    }

    private var savedData: Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? Int.max) < 16_384 else { return nil }
        return try? Data(contentsOf: url)
    }

    func service(native: LoginItemService) -> LoginItemService {
        LoginItemService(status: {
            let status = native.status()
            if status == .requiresApproval || status == .enabled { return status }
            if installed { return approval(url) == .requiresApproval ? .requiresApproval : .enabled }
            return status == .notFound ? .notRegistered : status
        }, register: {
            guard native.status() == .notFound else { return try native.register() }
            guard !installed else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .xml
            try encoder.encode(job).write(to: url, options: .withoutOverwriting)
        }, unregister: {
            let status = native.status()
            if status == .enabled || status == .requiresApproval { try native.unregister() }
            if installed { try FileManager.default.removeItem(at: url) }
        })
    }
}
