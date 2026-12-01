import Foundation
import SwiftUI
import AppKit

enum DateFilter: String, CaseIterable {
    case all = "All"
    case today = "Today"
    case last7 = "Last 7 Days"
    case last30 = "Last 30 Days"
    case lastYear = "Last Year"

    /// Returns the YYYY-MM-DD string for the start of this filter range, or "" for all
    func dateFromString() -> String {
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        switch self {
        case .all:
            return ""
        case .today:
            return fmt.string(from: Date())
        case .last7:
            return fmt.string(from: cal.date(byAdding: .day, value: -7, to: Date())!)
        case .last30:
            return fmt.string(from: cal.date(byAdding: .day, value: -30, to: Date())!)
        case .lastYear:
            return fmt.string(from: cal.date(byAdding: .year, value: -1, to: Date())!)
        }
    }
}

/// Which chat.db the app is searching.
enum DatabaseSource: Equatable {
    case live
    case backup(URL)   // path to a chat.db file

    static var liveDBURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db")
    }

    var dbURL: URL {
        switch self {
        case .live: return Self.liveDBURL
        case .backup(let url): return url
        }
    }

    var isLive: Bool { self == .live }

    /// Short human-readable label (the backup's folder name)
    var label: String {
        switch self {
        case .live: return "Live Messages"
        case .backup(let url): return url.deletingLastPathComponent().lastPathComponent
        }
    }

    /// Accepts a chat.db file, a backup folder containing chat.db,
    /// or a folder containing a copied "Messages" folder.
    static func resolve(_ picked: URL) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: picked.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue { return picked }
        for candidate in [picked.appendingPathComponent("chat.db"),
                          picked.appendingPathComponent("Messages/chat.db")] {
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}

@Observable
final class AppState {
    // Load state
    var loadState: AppLoadState = .loading(status: "Starting up...")
    var source: DatabaseSource = .live
    private var loadGeneration = 0
    private var didInitialLoad = false

    // Backup
    let backup = BackupController()
    var showBackupSheet = false

    // Search parameters
    var searchQuery = ""
    var useRegex = false
    var dateFilter: DateFilter = .all

    // Three-column state
    var chatMatches: [ChatMatch] = []
    var selectedChat: ChatMatch?
    var matchesInChat: [MessageMatch] = []
    var selectedMatch: MessageMatch?
    var conversationMessages: [MessageInfo] = []

    // Search metadata
    var totalMatchCount: Int = 0
    var searchTime: Double = 0
    var isSearching = false
    var searchError: String?

    // Data
    var store: MessageStore?
    var engine: SearchEngine?

    // Stats
    var statsLine = ""

    /// Called on window appear; only loads once.
    func initialLoad() {
        guard !didInitialLoad else { return }
        didInitialLoad = true
        load(source: .live)
    }

    /// Show an open panel to pick a backed-up chat.db (or the backup folder).
    func openDatabasePanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Messages Database"
        panel.message = "Choose a backed-up chat.db file, or the backup folder that contains it."
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if let last = UserDefaults.standard.string(forKey: "lastOpenedBackupDir") {
            panel.directoryURL = URL(fileURLWithPath: last)
        } else {
            panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        }
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        openDatabase(at: picked)
    }

    func openDatabase(at picked: URL) {
        guard let dbURL = DatabaseSource.resolve(picked) else {
            let alert = NSAlert()
            alert.messageText = "No chat.db found"
            alert.informativeText = "\(picked.path) doesn't contain a chat.db file. Choose a chat.db file or a backup folder made with Back Up Messages."
            alert.runModal()
            return
        }
        UserDefaults.standard.set(dbURL.deletingLastPathComponent().deletingLastPathComponent().path,
                                  forKey: "lastOpenedBackupDir")
        load(source: dbURL.standardizedFileURL == DatabaseSource.liveDBURL.standardizedFileURL
             ? .live : .backup(dbURL))
    }

    func useLiveMessages() {
        load(source: .live)
    }

    func load(source: DatabaseSource) {
        self.source = source
        loadGeneration += 1
        let generation = loadGeneration
        store = nil
        engine = nil
        clearResults()
        loadState = .loading(status: "Loading contacts...")

        Task.detached { [self] in
            let contacts = ContactResolver()

            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                self.loadState = .loading(status: source.isLive
                    ? "Indexing messages..."
                    : "Indexing \(source.label)...")
            }

            let dbPath = source.dbURL.path

            if !FileManager.default.isReadableFile(atPath: dbPath) {
                await MainActor.run {
                    guard generation == self.loadGeneration else { return }
                    self.loadState = source.isLive
                        ? .permissionDenied
                        : .error("Can't read \(dbPath). Make sure the drive is connected and the app has access to it.")
                }
                return
            }

            do {
                let store = try MessageStore(
                    chatDBPath: dbPath,
                    contacts: contacts,
                    attachmentsBase: source.isLive ? nil : source.dbURL.deletingLastPathComponent()
                )

                await MainActor.run {
                    guard generation == self.loadGeneration else { return }
                    self.store = store
                    self.engine = SearchEngine(store: store)
                    let prefix = source.isLive ? "" : "\(source.label) | "
                    self.statsLine = "\(prefix)\(store.messageCount.formatted()) messages | \(store.totalContacts.formatted()) contacts | \(store.dateFrom ?? "?") to \(store.dateTo ?? "?")"
                    self.loadState = .ready
                    if !self.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                        self.performSearch()
                    }
                }
            } catch {
                await MainActor.run {
                    guard generation == self.loadGeneration else { return }
                    let msg = error.localizedDescription
                    if source.isLive && (msg.contains("unable to open") || msg.contains("not authorized")) {
                        self.loadState = .permissionDenied
                    } else {
                        self.loadState = .error(msg)
                    }
                }
            }
        }
    }

    func clearResults() {
        chatMatches = []
        selectedChat = nil
        matchesInChat = []
        selectedMatch = nil
        conversationMessages = []
        totalMatchCount = 0
    }

    /// Run search: populates chatMatches (left column), clears middle/right
    func performSearch() {
        guard let engine = engine else { return }
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            chatMatches = []
            selectedChat = nil
            matchesInChat = []
            selectedMatch = nil
            conversationMessages = []
            totalMatchCount = 0
            return
        }

        isSearching = true
        searchError = nil
        selectedChat = nil
        matchesInChat = []
        selectedMatch = nil
        conversationMessages = []
        let start = Date()

        let dateFrom = dateFilter.dateFromString()
        let regex = useRegex

        Task.detached {
            // Fetch ALL results (no pagination) to group by chat
            let allMessages = engine.searchAll(
                query: query,
                dateFrom: dateFrom,
                useRegex: regex
            )
            let elapsed = Date().timeIntervalSince(start)

            // Group by chat name
            var chatGroups: [String: (messages: [MessageInfo], chatIDs: Set<Int64>, isGroup: Bool)] = [:]
            for msg in allMessages {
                let key = msg.chatName
                if chatGroups[key] == nil {
                    chatGroups[key] = (messages: [msg], chatIDs: [msg.chatID], isGroup: msg.isGroup)
                } else {
                    chatGroups[key]!.messages.append(msg)
                    chatGroups[key]!.chatIDs.insert(msg.chatID)
                }
            }

            let matches = chatGroups.map { (name, info) in
                ChatMatch(
                    id: name,
                    chatName: name,
                    chatIDs: Array(info.chatIDs),
                    isGroup: info.isGroup,
                    matchCount: info.messages.count
                )
            }.sorted { $0.matchCount > $1.matchCount }

            await MainActor.run { [self] in
                guard self.store === engine.store else { return }  // source changed mid-search
                self.chatMatches = matches
                self.totalMatchCount = allMessages.count
                self.searchTime = elapsed
                self.isSearching = false
            }
        }
    }

    /// When a chat is selected: populate matchesInChat (middle column)
    func selectChat(_ chat: ChatMatch) {
        guard let engine = engine else { return }
        selectedChat = chat
        selectedMatch = nil
        conversationMessages = []

        let query = searchQuery
        let dateFrom = dateFilter.dateFromString()
        let regex = useRegex
        let chatIDs = chat.chatIDs

        Task.detached {
            let messages = engine.searchAll(
                query: query,
                dateFrom: dateFrom,
                useRegex: regex,
                chatIDs: chatIDs
            )

            let matches = messages.map { msg in
                let snippet = String(msg.text.prefix(80))
                return MessageMatch(
                    id: msg.id,
                    date: msg.date,
                    snippet: snippet,
                    isFromMe: msg.isFromMe,
                    sender: msg.sender
                )
            }

            await MainActor.run { [self] in
                guard self.store === engine.store else { return }
                self.matchesInChat = matches
            }
        }
    }

    /// When a match is selected: load conversation context (right column)
    func selectMatch(_ match: MessageMatch) {
        selectedMatch = match
        let messages = engine?.context(messageID: match.id, count: 100) ?? []
        conversationMessages = messages
    }

    func loadAttachments(messageID: Int64) -> [AttachmentInfo] {
        engine?.attachments(messageID: messageID) ?? []
    }
}
