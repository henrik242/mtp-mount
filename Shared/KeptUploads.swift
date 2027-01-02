// SPDX-License-Identifier: GPL-2.0-or-later
import FileProvider
import Foundation
import os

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

/// Finds items that the system hasn't sent to the device.
/// `enumeratorForPendingItems` can't be used: it is empty during an upload.
enum UnsentFiles {
    private static let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "domains")

    /// True as well if the location can't be read.
    static func exist(in domain: NSFileProviderDomain) async -> Bool {
        guard let manager = NSFileProviderManager(for: domain) else { return true }
        if await isSending(manager) {
            log.notice("files are still being sent")
            return true
        }
        do {
            let root = try await manager.getUserVisibleURL(for: .rootContainer)
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            return exist(below: root)
        } catch {
            log.error("can't look for unsent files: \(error.logDescription, privacy: .public)")
            return true
        }
    }

    /// A quick answer for the usual case: looking at every file takes long if
    /// there are thousands. The system needs a moment to fill in the progress.
    private static func isSending(_ manager: NSFileProviderManager) async -> Bool {
        let progress = manager.globalProgress(for: .uploading)
        defer { withExtendedLifetime(manager) {} }
        for _ in 0..<10 {
            if !progress.isFinished, let total = progress.fileTotalCount, total > 0 { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Anything that the system doesn't say is uploaded counts as unsent.
    static func exist(below root: URL) -> Bool {
        // Don't fetch anything: the device is usually gone.
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                       IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy) }

        var unreadable: String?
        let trash = root.appendingPathComponent(".Trash").path
        guard let all = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, errorHandler: { url, error in
                // A folder that is only on the device has nothing unsent. The
                // system's own .Trash can't be read, and we offer no trash.
                if isDataless(url) || url.path == trash { return true }
                unreadable = error.logDescription
                return false
            }) else { return true }
        for case let url as URL in all where url.lastPathComponent != ".DS_Store" && url.path != trash {
            // What is only on the device is sent. Asking the system is slow.
            if isDataless(url) { continue }
            if (try? url.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]))?.ubiquitousItemIsUploaded != true {
                let values = try? url.resourceValues(forKeys: [.ubiquitousItemUploadingErrorKey])
                let reason = values?.ubiquitousItemUploadingError?.logDescription ?? "not uploaded"
                log.notice("found an unsent file: \(url.lastPathComponent, privacy: .private) (\(reason, privacy: .public))")
                return true
            }
        }
        if let unreadable { log.error("can't look for unsent files: \(unreadable, privacy: .public)") }
        return unreadable != nil
    }

    private static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }
}

extension FP {
    /// Remove a location, but keep the files that aren't on the device yet.
    /// Returns the folder they are in, if there are any.
    ///
    /// `.preserveDirtyUserData` keeps every file that is on the Mac, also those
    /// that were sent, so it is used only when something is not sent.
    @discardableResult
    static func removeKeepingUploads(
        _ domain: NSFileProviderDomain, kept: KeptUploads = .shared,
        hasUnsent: (NSFileProviderDomain) async -> Bool = { await UnsentFiles.exist(in: $0) },
        remove: (NSFileProviderDomain, NSFileProviderManager.DomainRemovalMode) async throws -> URL? = {
            try await NSFileProviderManager.remove($0, mode: $1)
        }
    ) async throws -> URL? {
        guard await hasUnsent(domain) else {
            _ = try await remove(domain, .removeAll)
            return nil
        }
        guard let folder = try await remove(domain, .preserveDirtyUserData), KeptUploads.hasFiles(folder) else {
            return nil
        }
        kept.add(folder)
        return folder
    }
}
