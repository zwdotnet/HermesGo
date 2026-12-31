import AgentAppCore
import Foundation
import UIKit

/// Strictly isolated composer input, draft persistence, staged image uploads, and voice input domain.
/// Keystrokes here ONLY re-evaluate `ComposerBarView` — `VirtualizedChatListView`, `SidebarDrawerView`,
/// and `RootContainerView` receive ZERO redraws while typing.
@MainActor
final class ComposerStore: ObservableObject {
    @Published var composerText: String = "" {
        didSet {
            guard !isDemoMode, !isRestoringDraft else { return }
            LocalDraftOutboxStore.shared.saveDraft(composerText, for: activeDraftKey)
        }
    }
    @Published var stagedImages: [StagedImageAttachment] = []
    @Published var stagedFiles: [StagedFileAttachment] = []
    @Published var selectedWorkspaceCwd: String = ""
    /// Mirrored only when `ChatTimelineStore.isStreaming` flips `true <-> false` so 33ms stream chunks never redraw the composer.
    @Published var isTurnStreaming: Bool = false

    let speechInput = SpeechInputManager()

    var isDemoMode: Bool = false
    private var isRestoringDraft: Bool = false
    private(set) var activeDraftKey: String = LocalDraftOutboxStore.draftKey(serverId: nil, sessionId: nil)
    private var stagedImagesByDraftKey: [String: [StagedImageAttachment]] = [:]
    private var stagedFilesByDraftKey: [String: [StagedFileAttachment]] = [:]

    var isUploadingAnyImage: Bool {
        stagedImages.contains(where: { $0.isUploading })
    }

    var isUploadingAnyFile: Bool {
        stagedFiles.contains(where: { $0.isUploading })
    }

    var isUploadingAnyAttachment: Bool {
        isUploadingAnyImage || isUploadingAnyFile
    }

    var hasReadyStagedImages: Bool {
        stagedImages.contains(where: { $0.serverPath != nil && !$0.isUploading })
    }

    var hasReadyStagedFiles: Bool {
        stagedFiles.contains(where: { $0.serverPath != nil && !$0.isUploading })
    }

    var hasFailedStagedImages: Bool {
        stagedImages.contains(where: { $0.errorMessage != nil && !$0.isUploading })
    }

    var hasFailedStagedFiles: Bool {
        stagedFiles.contains(where: { $0.errorMessage != nil && !$0.isUploading })
    }

    var hasAnyStagedAttachments: Bool {
        !stagedImages.isEmpty || !stagedFiles.isEmpty
    }

    var canSendCurrentDraft: Bool {
        let hasText = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || hasReadyStagedImages || hasReadyStagedFiles) && !isUploadingAnyAttachment
    }

    func updateDraftContext(serverId: UUID?, sessionId: String?, restoreSaved: Bool) {
        let prevKey = activeDraftKey
        let nextKey = LocalDraftOutboxStore.draftKey(serverId: serverId, sessionId: sessionId)
        if prevKey != nextKey {
            if stagedImages.isEmpty {
                stagedImagesByDraftKey.removeValue(forKey: prevKey)
            } else {
                stagedImagesByDraftKey[prevKey] = stagedImages
            }
            stagedImages = stagedImagesByDraftKey[nextKey] ?? []

            if stagedFiles.isEmpty {
                stagedFilesByDraftKey.removeValue(forKey: prevKey)
            } else {
                stagedFilesByDraftKey[prevKey] = stagedFiles
            }
            stagedFiles = stagedFilesByDraftKey[nextKey] ?? []
        }
        activeDraftKey = nextKey
        if restoreSaved {
            restoreDraft(for: nextKey)
        }
    }

    func flushCurrentDraftImmediately() {
        guard !isDemoMode else { return }
        LocalDraftOutboxStore.shared.saveDraft(composerText, for: activeDraftKey, immediate: true)
    }

    func discardDraftAndAttachments(for key: String) {
        stagedImagesByDraftKey.removeValue(forKey: key)
        stagedFilesByDraftKey.removeValue(forKey: key)
        if activeDraftKey == key {
            speechInput.stopRecording()
            setComposerTextSilently("")
            stagedImages = []
            stagedFiles = []
        }
        if !isDemoMode {
            LocalDraftOutboxStore.shared.clearDraft(for: key)
        }
    }

    func clearStagedImages(forServerId serverId: UUID?) {
        if let serverId = serverId {
            let prefix = "\(serverId.uuidString)::"
            stagedImagesByDraftKey = stagedImagesByDraftKey.filter { !$0.key.hasPrefix(prefix) }
            stagedFilesByDraftKey = stagedFilesByDraftKey.filter { !$0.key.hasPrefix(prefix) }
            if activeDraftKey.hasPrefix(prefix) {
                stagedImages = []
                stagedFiles = []
            }
        } else {
            stagedImagesByDraftKey.removeAll()
            stagedFilesByDraftKey.removeAll()
            stagedImages = []
            stagedFiles = []
        }
    }

    func updateStagedImage(id: UUID, inDraftKey targetKey: String, mutate: (inout StagedImageAttachment) -> Void) {
        if activeDraftKey == targetKey {
            if let idx = stagedImages.firstIndex(where: { $0.id == id }) {
                mutate(&stagedImages[idx])
            }
        } else if var list = stagedImagesByDraftKey[targetKey],
                  let idx = list.firstIndex(where: { $0.id == id }) {
            mutate(&list[idx])
            stagedImagesByDraftKey[targetKey] = list
        }
    }

    func updateStagedFile(id: UUID, inDraftKey targetKey: String, mutate: (inout StagedFileAttachment) -> Void) {
        if activeDraftKey == targetKey {
            if let idx = stagedFiles.firstIndex(where: { $0.id == id }) {
                mutate(&stagedFiles[idx])
            }
        } else if var list = stagedFilesByDraftKey[targetKey],
                  let idx = list.firstIndex(where: { $0.id == id }) {
            mutate(&list[idx])
            stagedFilesByDraftKey[targetKey] = list
        }
    }

    func restoreDraft(for key: String) {
        activeDraftKey = key
        guard !isDemoMode else { return }
        let saved = LocalDraftOutboxStore.shared.loadDraft(for: key)
        if composerText != saved {
            setComposerTextSilently(saved)
        }
    }

    func setComposerTextSilently(_ newText: String) {
        isRestoringDraft = true
        composerText = newText
        isRestoringDraft = false
    }

    func clearAfterSend() {
        speechInput.stopRecording()
        let key = activeDraftKey
        setComposerTextSilently("")
        LocalDraftOutboxStore.shared.clearDraft(for: key)
        stagedImages = []
        stagedFiles = []
        stagedImagesByDraftKey.removeValue(forKey: key)
        stagedFilesByDraftKey.removeValue(forKey: key)
    }

    func removeStagedImage(_ item: StagedImageAttachment) {
        stagedImages.removeAll(where: { $0.id == item.id })
        stagedImagesByDraftKey[activeDraftKey] = stagedImages.isEmpty ? nil : stagedImages
    }

    func removeStagedFile(_ item: StagedFileAttachment) {
        if let localURL = item.localFileURL {
            try? FileManager.default.removeItem(at: localURL)
        }
        stagedFiles.removeAll(where: { $0.id == item.id })
        stagedFilesByDraftKey[activeDraftKey] = stagedFiles.isEmpty ? nil : stagedFiles
    }
}
