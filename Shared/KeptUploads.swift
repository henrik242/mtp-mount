// SPDX-License-Identifier: GPL-2.0-or-later
import FileProvider
import Foundation

/// Files that were not on the device yet when their location was removed. Finder
/// copies into the Mac's own copy of the location first, and the system
/// uploads from there, so removing the location must not discard them.
///
/// The helper and the app both remove locations; the list is in the helper's
/// preferences, which both can use (neither is sandboxed).
struct KeptUploads {
    private static let defaultsKey = "keptUploads"
    /// Two storage areas can be removed at once.
    private static let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    /// The helper must use its standard defaults: a suite can't be named
    /// after the process's own bundle id.
    static var shared: KeptUploads {
        let own = Bundle.main.bundleIdentifier == MtpAgentConfig.agentLabel
        return KeptUploads(defaults: own ? .standard : UserDefaults(suiteName: MtpAgentConfig.agentLabel) ?? .standard)
    }

    /// Folders with kept files that still exist.
    var folders: [URL] {
        paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private var paths: [String] { defaults.stringArray(forKey: Self.defaultsKey) ?? [] }

    func add(_ folder: URL) {
        Self.lock.withLock {
            guard !paths.contains(folder.path) else { return }
            defaults.set(paths + [folder.path], forKey: Self.defaultsKey)
        }
    }

    /// Stop telling the user about `folder`. The files stay.
    func forget(_ folder: URL) {
        Self.lock.withLock { defaults.set(paths.filter { $0 != folder.path }, forKey: Self.defaultsKey) }
    }

    /// Whether there is a file anywhere below `folder`. True if it can't be
    /// read: better to mention an empty folder than to hide files.
    static func hasFiles(_ folder: URL) -> Bool {
        var failed = false
        guard let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                       errorHandler: { _, _ in failed = true; return true })
        else { return true }
        for case let url as URL in all where url.lastPathComponent != ".DS_Store" {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true { return true }
        }
        return failed
    }
}

extension FP {
    /// Remove a location, but keep the files that aren't on the device yet.
    /// Returns the folder they are in, if there are any.
    @discardableResult
    static func removeKeepingUploads(
        _ domain: NSFileProviderDomain, kept: KeptUploads = .shared,
        remove: (NSFileProviderDomain, NSFileProviderManager.DomainRemovalMode) async throws -> URL? = {
            try await NSFileProviderManager.remove($0, mode: $1)
        }
    ) async throws -> URL? {
        guard let folder = try await remove(domain, .preserveDirtyUserData), KeptUploads.hasFiles(folder) else {
            return nil
        }
        kept.add(folder)
        return folder
    }
}
