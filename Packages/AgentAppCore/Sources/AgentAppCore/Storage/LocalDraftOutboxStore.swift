import Foundation

// MARK: - Backend-Agnostic Draft & Outbox Models (Reusable AgentCore Foundation)

public struct OutboxAttachmentRef: Codable, Equatable {
    public let path: String
    public let mime: String

    public init(path: String, mime: String) {
        self.path = path
        self.mime = mime
    }
}

public enum OutboxEntryState: String, Codable, Equatable {
    case sending
    case failed
    case unconfirmed
}

public struct OutboxEntry: Codable, Identifiable, Equatable {
    public let id: String
    public let submissionId: String
    public let serverId: String
    public var sessionId: String
    public let text: String
    public let attachments: [OutboxAttachmentRef]
    public let createdAt: TimeInterval
    public var state: OutboxEntryState
    public var lastError: String?

    public init(
        id: String,
        submissionId: String,
        serverId: String,
        sessionId: String,
        text: String,
        attachments: [OutboxAttachmentRef],
        createdAt: TimeInterval,
        state: OutboxEntryState,
        lastError: String?
    ) {
        self.id = id
        self.submissionId = submissionId
        self.serverId = serverId
        self.sessionId = sessionId
        self.text = text
        self.attachments = attachments
        self.createdAt = createdAt
        self.state = state
        self.lastError = lastError
    }
}

public struct DraftRecord: Codable, Equatable {
    public var text: String
    public var updatedAt: TimeInterval

    public init(text: String, updatedAt: TimeInterval) {
        self.text = text
        self.updatedAt = updatedAt
    }
}

/// Lightweight persistent store for per-session composer drafts and unconfirmed/failed outgoing messages.
/// Stored under Library/Application Support so exported Documents/Logs stays clean.
public final class LocalDraftOutboxStore {
    public static let shared = LocalDraftOutboxStore()

    public static let maxDraftEntries = 60
    public static let maxOutboxEntries = 20
    public static let maxOutboxAgeSeconds: TimeInterval = 72 * 3600

    private let queue = DispatchQueue(label: "\(AgentAppIdentity.current.subsystemPrefix).core.draftoutbox", qos: .utility)
    private let fileManager = FileManager.default
    private let baseDirectoryURL: URL
    private let draftsFileURL: URL
    private let outboxFileURL: URL
    private let launchTimestamp: TimeInterval

    private var drafts: [String: DraftRecord] = [:]
    private var outbox: [OutboxEntry] = []
    private var draftsDirty: Bool = false
    private var pendingDraftFlushWork: DispatchWorkItem?

    private let demoLock = NSLock()
    private var _isDemoMode: Bool = false
    public var isDemoMode: Bool {
        get {
            demoLock.lock()
            defer { demoLock.unlock() }
            return _isDemoMode
        }
        set {
            demoLock.lock()
            _isDemoMode = newValue
            demoLock.unlock()
        }
    }

    public init(directoryURL: URL? = nil) {
        self.launchTimestamp = Date().timeIntervalSince1970
        if let customDir = directoryURL {
            self.baseDirectoryURL = customDir
        } else {
            AgentAppIdentity.markStorageInitialized()
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.baseDirectoryURL = appSupport.appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
        }
        self.draftsFileURL = baseDirectoryURL.appendingPathComponent("drafts.json")
        self.outboxFileURL = baseDirectoryURL.appendingPathComponent("outbox.json")

        try? fileManager.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: draftsFileURL),
           let decoded = try? JSONDecoder().decode([String: DraftRecord].self, from: data) {
            self.drafts = decoded
        }

        if let data = try? Data(contentsOf: outboxFileURL),
           let decoded = try? JSONDecoder().decode([OutboxEntry].self, from: data) {
            let cutoff = launchTimestamp - Self.maxOutboxAgeSeconds
            // Any `.sending` entry persisted before this process launched was never confirmed; mark `.failed` for one-tap retry.
            self.outbox = decoded.compactMap { entry -> OutboxEntry? in
                guard entry.createdAt >= cutoff else { return nil }
                var copy = entry
                if copy.state == .sending {
                    copy.state = .failed
                    if (copy.lastError ?? "").isEmpty {
                        copy.lastError = "上次发送未确认，请点击重试"
                    }
                }
                return copy
            }
            if self.outbox.count > Self.maxOutboxEntries {
                self.outbox = Array(self.outbox.suffix(Self.maxOutboxEntries))
            }
        }
    }

    // MARK: - Drafts

    public static func draftKey(serverId: UUID?, sessionId: String?) -> String {
        let srv = serverId?.uuidString ?? "default"
        let sid = (sessionId?.isEmpty == false) ? sessionId! : "__new__"
        return "\(srv)::\(sid)"
    }

    public func loadDraft(for key: String) -> String {
        queue.sync {
            drafts[key]?.text ?? ""
        }
    }

    public func saveDraft(_ text: String, for key: String, immediate: Bool = false) {
        guard !isDemoMode else { return }
        let now = Date().timeIntervalSince1970
        queue.async { [weak self] in
            guard let self = self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if self.drafts.removeValue(forKey: key) != nil {
                    self.draftsDirty = true
                }
            } else {
                if self.drafts[key]?.text != text {
                    self.drafts[key] = DraftRecord(text: text, updatedAt: now)
                    self.pruneDraftsLocked()
                    self.draftsDirty = true
                }
            }
            guard self.draftsDirty else { return }
            if immediate {
                self.pendingDraftFlushWork?.cancel()
                self.pendingDraftFlushWork = nil
                self.flushDraftsLocked()
            } else {
                self.scheduleDraftFlushLocked()
            }
        }
    }

    public func clearDraft(for key: String) {
        saveDraft("", for: key, immediate: true)
    }

    public func removeAllDrafts(forServer serverId: UUID) {
        guard !isDemoMode else { return }
        let prefix = "\(serverId.uuidString)::"
        queue.async { [weak self] in
            guard let self = self else { return }
            let before = self.drafts.count
            self.drafts = self.drafts.filter { !$0.key.hasPrefix(prefix) }
            if self.drafts.count != before {
                self.draftsDirty = true
                self.flushDraftsLocked()
            }
        }
    }

    private func pruneDraftsLocked() {
        guard drafts.count > Self.maxDraftEntries else { return }
        let kept = drafts.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.maxDraftEntries)
        drafts = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private func scheduleDraftFlushLocked() {
        pendingDraftFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingDraftFlushWork = nil
            self.flushDraftsLocked()
        }
        pendingDraftFlushWork = work
        queue.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func flushDraftsLocked() {
        guard draftsDirty else { return }
        if !fileManager.fileExists(atPath: baseDirectoryURL.path) {
            try? fileManager.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
        }
        if let data = try? JSONEncoder().encode(drafts) {
            try? data.write(to: draftsFileURL, options: .atomic)
            draftsDirty = false
        }
    }

    // MARK: - Outbox

    /// Atomically persists an outgoing entry before clearing the composer draft so sudden app termination
    /// during reconnect or handshake never loses the user's message.
    public func recordSendingSync(_ entry: OutboxEntry) {
        guard !isDemoMode else { return }
        queue.sync {
            self.pruneOutboxLocked()
            if let idx = self.outbox.firstIndex(where: { $0.id == entry.id }) {
                self.outbox[idx] = entry
            } else {
                self.outbox.append(entry)
                if self.outbox.count > Self.maxOutboxEntries {
                    self.outbox.removeFirst(self.outbox.count - Self.maxOutboxEntries)
                }
            }
            self.flushOutboxLocked()
        }
    }

    public func recordSending(_ entry: OutboxEntry) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pruneOutboxLocked()
            if let idx = self.outbox.firstIndex(where: { $0.id == entry.id }) {
                self.outbox[idx] = entry
            } else {
                self.outbox.append(entry)
                if self.outbox.count > Self.maxOutboxEntries {
                    self.outbox.removeFirst(self.outbox.count - Self.maxOutboxEntries)
                }
            }
            self.flushOutboxLocked()
        }
    }

    public func updateSessionId(entryId: String, sessionId: String) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self,
                  let idx = self.outbox.firstIndex(where: { $0.id == entryId }) else { return }
            self.outbox[idx].sessionId = sessionId
            self.flushOutboxLocked()
        }
    }

    public func markFailed(id: String, error: String?) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self,
                  let idx = self.outbox.firstIndex(where: { $0.id == id }) else { return }
            self.outbox[idx].state = .failed
            self.outbox[idx].lastError = error
            self.flushOutboxLocked()
        }
    }

    public func markUnconfirmed(id: String, detail: String?) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self,
                  let idx = self.outbox.firstIndex(where: { $0.id == id }) else { return }
            self.outbox[idx].state = .unconfirmed
            self.outbox[idx].lastError = detail
            self.flushOutboxLocked()
        }
    }

    public func removeOutboxEntry(id: String) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            let before = self.outbox.count
            self.outbox.removeAll { $0.id == id }
            if self.outbox.count != before {
                self.flushOutboxLocked()
            }
        }
    }

    public func removeAllOutboxEntries(forServer serverId: UUID) {
        guard !isDemoMode else { return }
        let srv = serverId.uuidString
        queue.async { [weak self] in
            guard let self = self else { return }
            let before = self.outbox.count
            self.outbox.removeAll { $0.serverId == srv }
            if self.outbox.count != before {
                self.flushOutboxLocked()
            }
        }
    }

    public func entries(forServer serverId: UUID?, sessionId: String) -> [OutboxEntry] {
        guard !isDemoMode else { return [] }
        let srv = serverId?.uuidString ?? "default"
        return queue.sync {
            pruneOutboxLocked()
            return outbox.filter { $0.serverId == srv && $0.sessionId == sessionId }
        }
    }

    public func flush() {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingDraftFlushWork?.cancel()
            self.pendingDraftFlushWork = nil
            self.flushDraftsLocked()
            self.flushOutboxLocked()
        }
    }

    private func pruneOutboxLocked() {
        let cutoff = Date().timeIntervalSince1970 - Self.maxOutboxAgeSeconds
        outbox.removeAll { $0.createdAt < cutoff }
        if outbox.count > Self.maxOutboxEntries {
            outbox.removeFirst(outbox.count - Self.maxOutboxEntries)
        }
    }

    private func flushOutboxLocked() {
        if !fileManager.fileExists(atPath: baseDirectoryURL.path) {
            try? fileManager.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
        }
        if let data = try? JSONEncoder().encode(outbox) {
            try? data.write(to: outboxFileURL, options: .atomic)
        }
    }

    public func flushSync() {
        queue.sync {
            pendingDraftFlushWork?.cancel()
            pendingDraftFlushWork = nil
            flushDraftsLocked()
            flushOutboxLocked()
        }
    }
}
