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
    @Published var selectedWorkspaceCwd: String = ""
    /// Mirrored only when `ChatTimelineStore.isStreaming` flips `true <-> false` so 33ms stream chunks never redraw the composer.
    @Published var isTurnStreaming: Bool = false

    let speechInput = SpeechInputManager()

    var isDemoMode: Bool = false
    private var isRestoringDraft: Bool = false
    private(set) var activeDraftKey: String = LocalDraftOutboxStore.draftKey(serverId: nil, sessionId: nil)
    private var stagedImagesByDraftKey: [String: [StagedImageAttachment]] = [:]

    var isUploadingAnyImage: Bool {
        stagedImages.contains(where: { $0.isUploading })
    }

    var hasReadyStagedImages: Bool {
        stagedImages.contains(where: { $0.serverPath != nil && !$0.isUploading })
    }

    var hasFailedStagedImages: Bool {
        stagedImages.contains(where: { $0.errorMessage != nil && !$0.isUploading })
    }

    var canSendCurrentDraft: Bool {
        let hasText = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || hasReadyStagedImages) && !isUploadingAnyImage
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
        if activeDraftKey == key {
            speechInput.stopRecording()
            setComposerTextSilently("")
            stagedImages = []
        }
        if !isDemoMode {
            LocalDraftOutboxStore.shared.clearDraft(for: key)
        }
    }

    func clearStagedImages(forServerId serverId: UUID?) {
        if let serverId = serverId {
            let prefix = "\(serverId.uuidString)::"
            stagedImagesByDraftKey = stagedImagesByDraftKey.filter { !$0.key.hasPrefix(prefix) }
            if activeDraftKey.hasPrefix(prefix) {
                stagedImages = []
            }
        } else {
            stagedImagesByDraftKey.removeAll()
            stagedImages = []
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
        stagedImagesByDraftKey.removeValue(forKey: key)
    }

    func removeStagedImage(_ item: StagedImageAttachment) {
        stagedImages.removeAll(where: { $0.id == item.id })
        stagedImagesByDraftKey[activeDraftKey] = stagedImages.isEmpty ? nil : stagedImages
    }
}
