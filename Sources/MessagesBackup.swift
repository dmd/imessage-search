import Foundation
import SQLite3
import AppKit

enum BackupError: Error, LocalizedError {
    case noAccess
    case notEnoughSpace(needed: Int64, available: Int64)
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .noAccess:
            return "Can't read ~/Library/Messages. Give iMessage Search Full Disk Access in System Settings > Privacy & Security."
        case .notEnoughSpace(let needed, let available):
            let f = ByteCountFormatter()
            return "Not enough space at the destination: need \(f.string(fromByteCount: needed)), only \(f.string(fromByteCount: available)) available."
        case .sqlite(let msg):
            return "Copying the message database failed: \(msg)"
        }
    }
}

/// Copies ~/Library/Messages to a chosen folder.
///
/// chat.db is copied with SQLite's online backup API, so the copy is a consistent
/// single-file snapshot (pending WAL changes included) even while Messages is running.
/// Everything else (Attachments, StickerCache, ...) is copied file by file.
@Observable
final class BackupController {
    enum Phase: Equatable {
        case idle
        case running
        case done(URL, skipped: Int)
        case failed(String)
        case cancelled
    }

    var phase: Phase = .idle
    var status = ""
    var progress: Double = 0
    var destinationParent: URL?
    var includeAttachments = true
    private var task: Task<Void, Never>?

    private static let destKey = "backupDestinationParent"
    static let sourceDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Messages", isDirectory: true)

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.destKey),
           FileManager.default.fileExists(atPath: saved) {
            destinationParent = URL(fileURLWithPath: saved, isDirectory: true)
        }
    }

    var isRunning: Bool { phase == .running }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = "Back Up Messages"
        panel.message = "Choose where to save the backup (e.g. your external drive). A new dated folder will be created inside it."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destinationParent ?? URL(fileURLWithPath: "/Volumes")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destinationParent = url
        UserDefaults.standard.set(url.path, forKey: Self.destKey)
    }

    func reset() {
        if !isRunning { phase = .idle; status = ""; progress = 0 }
    }

    func cancel() {
        task?.cancel()
    }

    func start() {
        guard let parent = destinationParent, !isRunning else { return }
        let includeAttachments = self.includeAttachments
        phase = .running
        progress = 0
        status = "Preparing..."

        task = Task.detached { [weak self] in
            let report: (Double, String) -> Void = { fraction, status in
                DispatchQueue.main.async {
                    guard let self, self.isRunning else { return }
                    self.progress = fraction
                    self.status = status
                }
            }
            let result: Phase
            do {
                let (dest, skipped) = try Self.performBackup(
                    from: Self.sourceDir, to: parent,
                    includeAttachments: includeAttachments, progress: report)
                result = .done(dest, skipped: skipped)
            } catch is CancellationError {
                result = .cancelled
            } catch {
                result = .failed(error.localizedDescription)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.phase = result
                self.status = ""
                if case .done = result { self.progress = 1 }
            }
        }
    }

    // MARK: - Work (runs off the main thread)

    static func performBackup(
        from src: URL,
        to parent: URL,
        includeAttachments: Bool,
        progress: (Double, String) -> Void
    ) throws -> (URL, Int) {
        let fm = FileManager.default
        let srcDB = src.appendingPathComponent("chat.db")
        guard fm.isReadableFile(atPath: srcDB.path) else { throw BackupError.noAccess }

        // Collect files to copy (chat.db and its WAL/SHM are handled separately)
        progress(0, "Scanning Messages folder...")
        let dbFiles: Set<String> = ["chat.db", "chat.db-wal", "chat.db-shm"]
        var files: [(rel: String, size: Int64)] = []
        if let en = fm.enumerator(atPath: src.path) {
            while let rel = en.nextObject() as? String {
                try Task.checkCancellation()
                let type = en.fileAttributes?[.type] as? FileAttributeType
                if !includeAttachments && (rel == "Attachments" || rel.hasPrefix("Attachments/")) {
                    if type == .typeDirectory { en.skipDescendants() }
                    continue
                }
                if dbFiles.contains(rel) { continue }
                if type == .typeRegular {
                    let size = (en.fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0
                    files.append((rel, size))
                }
            }
        }

        let dbSize = dbFiles.reduce(Int64(0)) { sum, name in
            let attrs = try? fm.attributesOfItem(atPath: src.appendingPathComponent(name).path)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let otherSize = files.reduce(Int64(0)) { $0 + $1.size }
        let totalSize = max(dbSize + otherSize, 1)

        if let available = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity, Int64(available) < totalSize {
            throw BackupError.notEnoughSpace(needed: totalSize, available: Int64(available))
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HHmmss"
        let dest = parent.appendingPathComponent("iMessage Backup \(fmt.string(from: Date()))",
                                                 isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        do {
            progress(0, "Copying message database...")
            try snapshotDatabase(from: srcDB.path, to: dest.appendingPathComponent("chat.db").path)
            // The snapshot is a standalone rollback-journal file; drop leftover WAL index files
            for leftover in ["chat.db-shm", "chat.db-wal"] {
                try? fm.removeItem(at: dest.appendingPathComponent(leftover))
            }
            try Task.checkCancellation()

            var copied = dbSize
            var skipped = 0
            var lastReport = Date.distantPast
            let byteFmt = ByteCountFormatter()
            for (i, file) in files.enumerated() {
                try Task.checkCancellation()
                let s = src.appendingPathComponent(file.rel)
                let d = dest.appendingPathComponent(file.rel)
                do {
                    try fm.createDirectory(at: d.deletingLastPathComponent(),
                                           withIntermediateDirectories: true)
                    try fm.copyItem(at: s, to: d)
                } catch {
                    skipped += 1
                }
                copied += file.size
                if Date().timeIntervalSince(lastReport) > 0.1 || i == files.count - 1 {
                    lastReport = Date()
                    progress(Double(copied) / Double(totalSize),
                             "Copying files... \(i + 1) of \(files.count) "
                             + "(\(byteFmt.string(fromByteCount: copied)) of \(byteFmt.string(fromByteCount: totalSize)))")
                }
            }
            return (dest, skipped)
        } catch {
            // Don't leave a half-finished backup behind
            try? fm.removeItem(at: dest)
            throw error
        }
    }

    /// Consistent copy of a live SQLite database into a standalone file (rollback journal mode,
    /// so the copy needs no -wal/-shm files and opens fine from read-only media).
    private static func snapshotDatabase(from srcPath: String, to destPath: String) throws {
        var src: OpaquePointer?
        var dst: OpaquePointer?
        defer {
            if let src { sqlite3_close(src) }
            if let dst { sqlite3_close(dst) }
        }
        guard sqlite3_open_v2(srcPath, &src, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw BackupError.sqlite(src.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed")
        }
        guard sqlite3_open_v2(destPath, &dst, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw BackupError.sqlite(dst.map { String(cString: sqlite3_errmsg($0)) } ?? "create failed")
        }
        sqlite3_busy_timeout(src, 5000)
        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            throw BackupError.sqlite(String(cString: sqlite3_errmsg(dst)))
        }
        // Copy everything in one step: a single read transaction, so concurrent writes by
        // Messages can't force the copy to restart.
        var rc = sqlite3_backup_step(backup, -1)
        var attempts = 0
        while (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && attempts < 50 {
            attempts += 1
            sqlite3_sleep(100)
            rc = sqlite3_backup_step(backup, -1)
        }
        let finishRC = sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE, finishRC == SQLITE_OK else {
            throw BackupError.sqlite(String(cString: sqlite3_errmsg(dst)))
        }
        sqlite3_exec(dst, "PRAGMA journal_mode=DELETE", nil, nil, nil)
    }
}
