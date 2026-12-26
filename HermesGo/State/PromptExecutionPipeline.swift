import AgentAppCore
import Foundation
import UIKit

/// Owns outgoing prompt submission, idempotent outbox persistence & retries,
/// queued prompt cancellation/editing, slash commands, stream interruption,
/// optimistic session creation, staged image uploads, and demo reply simulation.
@MainActor
final class PromptExecutionPipeline {
    private weak var store: AppStore?
    private var uploadGeneration: UInt64 = 0

    func attach(to store: AppStore) {
        self.store = store
    }

    func cancelUploadsForServerSwitch() {
        uploadGeneration &+= 1
    }

    // MARK: - Sending & Retrying

    func sendCurrentMessage() async {
        guard let store = store else { return }
        let trimmed = store.composer.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !store.composer.isUploadingAnyImage else {
            store.showToast("图片仍在上传中，请稍候")
            return
        }
        guard !store.composer.hasFailedStagedImages else {
            store.showToast("有图片上传失败，请点击缩略图重试或移除")
            return
        }
        guard !trimmed.isEmpty || store.composer.hasReadyStagedImages else { return }
        store.navigation.activeOverlay = .none

        let outgoingText = trimmed
        let currentServerKey = store.connection.activeServerKey
        let readyImages = store.composer.stagedImages.filter {
            $0.serverPath != nil && ($0.serverId == nil || $0.serverId == currentServerKey)
        }
        store.composer.clearAfterSend()

        if outgoingText.hasPrefix("/") && readyImages.isEmpty {
            await executeSlashCommand(outgoingText)
            return
        }

        if store.isDemoMode {
            let chatImgs = readyImages.map { ChatImageItem(imageData: $0.image.jpegData(compressionQuality: 0.7)) }
            simulateDemoReply(for: outgoingText, images: chatImgs)
            return
        }

        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: true, silentToast: true)
        }

        guard store.backend.isConnected else {
            store.showToast("当前未连接到服务器")
            store.composer.composerText = outgoingText
            store.composer.stagedImages = readyImages
            return
        }

        store.sessionCoordinator.bumpSessionOpenToken()
        store.timeline.isLoadingMessages = false

        let submissionId = UUID().uuidString.lowercased()
        let attachmentRefs = readyImages.compactMap { item -> OutboxAttachmentRef? in
            guard let path = item.serverPath else { return nil }
            return OutboxAttachmentRef(path: path, mime: item.mimeType)
        }
        let localImages: [ChatImageItem] = readyImages.compactMap { item in
            guard let data = item.image.jpegData(compressionQuality: 0.72) else { return nil }
            let diskKey = DiskImageCache.shared.storeDataSync(data)
            return ChatImageItem(diskCacheKey: diskKey)
        }
        let nowDate = Date()
        let userMsg = ChatMessage(
            role: .user,
            text: outgoingText,
            timestamp: nowDate,
            images: localImages,
            sendStatus: .sending,
            submissionId: submissionId,
            attachmentRefs: attachmentRefs
        )
        let wasAlreadyStreaming = store.timeline.isStreaming
        var addedAssistantId: String? = nil
        var batch: [ChatMessage] = [userMsg]
        if !wasAlreadyStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", timestamp: nowDate, isStreaming: true, startedAt: nowDate)
            store.timeline.lastStreamMessageId = assistantMsg.id
            addedAssistantId = assistantMsg.id
            batch.append(assistantMsg)
            store.timeline.isStreaming = true
            store.timeline.activeTurnStartedAt = nowDate
            store.streamEngine.touchStreamActivity(nowDate)
            store.timeline.statusLine = nil
            store.streamEngine.startStreamWatchdogIfNeeded()
        }
        store.timeline.messages.append(contentsOf: batch)
        store.timeline.updateTurnCount()
        store.timeline.requestScrollToBottom(animated: false)

        LocalDraftOutboxStore.shared.recordSending(OutboxEntry(
            id: userMsg.id,
            submissionId: submissionId,
            serverId: store.connection.activeServerKey,
            sessionId: store.sessionList.selectedSessionId ?? "__new__",
            text: outgoingText,
            attachments: attachmentRefs,
            createdAt: nowDate.timeIntervalSince1970,
            state: .sending,
            lastError: nil
        ))

        await submitUserMessage(
            msgId: userMsg.id,
            submissionId: submissionId,
            text: outgoingText,
            attachmentRefs: attachmentRefs,
            addedAssistantId: addedAssistantId,
            wasAlreadyStreaming: wasAlreadyStreaming
        )
    }

    func retryFailedMessage(_ message: ChatMessage) async {
        guard let store = store, message.role == .user, message.sendStatus == .failed else { return }
        if store.isDemoMode {
            if let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].sendStatus = nil
                store.timeline.messages[idx].sendStatusDetail = nil
            }
            store.timeline.messages.append(ChatMessage(
                role: .assistant,
                text: "已重发并收到：「\(message.text.isEmpty ? "图片" : message.text)」（演示模式）。",
                tokenCount: 640
            ))
            store.timeline.updateTurnCount()
            store.timeline.requestScrollToBottom(animated: true)
            store.showToast("重试发送成功")
            return
        }

        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: true, silentToast: true)
        }
        guard store.backend.isConnected else {
            if let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].sendStatusDetail = "当前未连接到服务器"
            }
            store.showToast("当前未连接到服务器")
            return
        }

        let submissionId = message.submissionId ?? UUID().uuidString.lowercased()
        let nowDate = Date()
        if let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
            store.timeline.messages[idx].sendStatus = .sending
            store.timeline.messages[idx].sendStatusDetail = nil
            store.timeline.messages[idx].submissionId = submissionId
        }
        let wasAlreadyStreaming = store.timeline.isStreaming
        var addedAssistantId: String? = nil
        if !wasAlreadyStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", timestamp: nowDate, isStreaming: true, startedAt: nowDate)
            store.timeline.lastStreamMessageId = assistantMsg.id
            addedAssistantId = assistantMsg.id
            store.timeline.messages.append(assistantMsg)
            store.timeline.isStreaming = true
            store.timeline.activeTurnStartedAt = nowDate
            store.streamEngine.touchStreamActivity(nowDate)
            store.timeline.statusLine = nil
            store.streamEngine.startStreamWatchdogIfNeeded()
            store.timeline.requestScrollToBottom(animated: true)
        }

        LocalDraftOutboxStore.shared.recordSending(OutboxEntry(
            id: message.id,
            submissionId: submissionId,
            serverId: store.connection.activeServerKey,
            sessionId: store.sessionList.selectedSessionId ?? "__new__",
            text: message.text,
            attachments: message.attachmentRefs,
            createdAt: message.timestamp.timeIntervalSince1970,
            state: .sending,
            lastError: nil
        ))

        await submitUserMessage(
            msgId: message.id,
            submissionId: submissionId,
            text: message.text,
            attachmentRefs: message.attachmentRefs,
            addedAssistantId: addedAssistantId,
            wasAlreadyStreaming: wasAlreadyStreaming
        )
    }

    func dismissFailedMessage(_ message: ChatMessage) {
        guard let store = store else { return }
        store.timeline.messages.removeAll { $0.id == message.id }
        LocalDraftOutboxStore.shared.removeOutboxEntry(id: message.id)
        store.timeline.updateTurnCount()
        if let sid = store.sessionList.selectedSessionId {
            store.timeline.persistMessages(store.timeline.messages, serverId: store.connection.activeServerKey, sessionId: sid)
        }
    }

    // MARK: - Queued Prompt Control

    func cancelQueuedMessage(_ message: ChatMessage) async {
        guard let store = store, message.role == .user, message.sendStatus == .queued else { return }
        if store.isDemoMode {
            store.timeline.messages.removeAll { $0.id == message.id }
            store.timeline.updateTurnCount()
            store.showToast("已撤回排队消息")
            return
        }
        guard let runtimeId = store.timeline.activeRuntimeSessionId ?? store.sessionList.selectedSessionId else {
            store.showToast("当前会话不可用")
            return
        }
        do {
            try await store.backend.cancelQueuedPrompt(
                runtimeSessionId: runtimeId,
                admissionId: message.admissionId,
                submissionId: message.submissionId,
                profileName: store.connection.activeServer?.profileName
            )
            store.timeline.messages.removeAll { $0.id == message.id }
            store.timeline.updateTurnCount()
            store.showToast("已撤回排队消息")
        } catch {
            store.showToast(error.localizedDescription)
        }
    }

    func editQueuedMessage(_ message: ChatMessage, newText: String) async {
        guard let store = store else { return }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, message.role == .user, message.sendStatus == .queued else { return }
        if store.isDemoMode {
            if let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].text = trimmed
            }
            store.showToast("已更新排队消息")
            return
        }
        guard let runtimeId = store.timeline.activeRuntimeSessionId ?? store.sessionList.selectedSessionId else {
            store.showToast("当前会话不可用")
            return
        }
        do {
            let res = try await store.backend.replaceQueuedPrompt(
                runtimeSessionId: runtimeId,
                admissionId: message.admissionId,
                submissionId: message.submissionId,
                newText: trimmed,
                profileName: store.connection.activeServer?.profileName
            )
            if let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].text = res.text
                if let aid = res.newAdmissionId {
                    store.timeline.messages[idx].admissionId = aid
                }
            }
            store.showToast("已更新排队消息")
        } catch {
            store.showToast(error.localizedDescription)
        }
    }

    // MARK: - Submission & Failure Handling

    private func submitUserMessage(
        msgId: String,
        submissionId: String,
        text outgoingText: String,
        attachmentRefs: [OutboxAttachmentRef],
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool
    ) async {
        guard let store = store else { return }
        guard let runtimeId = await ensureLiveSession(firstPromptPreview: outgoingText) else {
            markUserMessageFailed(
                msgId: msgId,
                errorText: "无法建立会话，请检查连接后重试",
                runtimeId: nil,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming
            )
            return
        }

        if let sid = store.sessionList.selectedSessionId {
            LocalDraftOutboxStore.shared.updateSessionId(entryId: msgId, sessionId: sid)
        }

        if !wasAlreadyStreaming {
            if store.timeline.activeTurnStartedAt == nil { store.timeline.activeTurnStartedAt = Date() }
            if let started = store.timeline.activeTurnStartedAt {
                store.streamEngine.recordTurnStart(runtimeSessionId: runtimeId, startedAt: started)
            }
        }
        store.sessionList.runningSessionIds.insert(runtimeId)
        if let sid = store.sessionList.selectedSessionId {
            store.sessionList.runningSessionIds.insert(sid)
            store.timeline.persistMessages(store.timeline.messages, serverId: store.connection.activeServerKey, sessionId: sid)
        }

        do {
            let res = try await store.backend.submitPrompt(
                runtimeSessionId: runtimeId,
                submissionId: submissionId,
                text: outgoingText.isEmpty ? "请查看我发送的图片" : outgoingText,
                attachments: attachmentRefs,
                profileName: store.connection.activeServer?.profileName
            )
            store.streamEngine.touchStreamActivity()
            if let gen = res.executionGeneration { store.timeline.activeExecutionGeneration = gen }
            if let rev = res.revision { store.timeline.activeSessionRevision = rev }
            if let uIdx = store.timeline.messages.lastIndex(where: { $0.id == msgId }) {
                store.timeline.messages[uIdx].sendStatus = res.isQueued ? .queued : nil
                store.timeline.messages[uIdx].sendStatusDetail = nil
                if let aid = res.admissionId {
                    store.timeline.messages[uIdx].admissionId = aid
                }
            }
            LocalDraftOutboxStore.shared.removeOutboxEntry(id: msgId)
            store.scheduleRefreshSessions()
        } catch {
            markUserMessageFailed(
                msgId: msgId,
                errorText: error.localizedDescription,
                runtimeId: runtimeId,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming
            )
        }
    }

    private func markUserMessageFailed(
        msgId: String,
        errorText: String,
        runtimeId: String?,
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool
    ) {
        guard let store = store else { return }
        if let uIdx = store.timeline.messages.lastIndex(where: { $0.id == msgId }) {
            store.timeline.messages[uIdx].sendStatus = .failed
            store.timeline.messages[uIdx].sendStatusDetail = errorText
        }
        LocalDraftOutboxStore.shared.markFailed(id: msgId, error: errorText)
        if !wasAlreadyStreaming {
            store.timeline.flushPendingStreamDeltas()
            store.timeline.isStreaming = false
            store.timeline.statusLine = nil
            store.timeline.activeTurnStartedAt = nil
            store.streamEngine.stopStreamWatchdog()
            if let rt = runtimeId { store.sessionList.runningSessionIds.remove(rt) }
            if let sid = store.sessionList.selectedSessionId { store.sessionList.runningSessionIds.remove(sid) }
            if let aId = addedAssistantId,
               let aIdx = store.timeline.messages.lastIndex(where: { $0.id == aId }),
               store.timeline.messages[aIdx].text.isEmpty && !store.timeline.messages[aIdx].hasProcess {
                store.timeline.messages.remove(at: aIdx)
                store.timeline.lastStreamMessageId = nil
            } else {
                store.timeline.appendErrorToCurrentAssistant(errorText)
            }
        }
        if let sid = store.sessionList.selectedSessionId {
            store.timeline.persistMessages(store.timeline.messages, serverId: store.connection.activeServerKey, sessionId: sid)
        }
    }

    // MARK: - Slash Commands, Interrupt & Live Session Creation

    func executeSlashCommand(_ command: String) async {
        guard let store = store else { return }
        store.navigation.activeOverlay = .none
        if command == "/new" || command == "/clear" {
            store.startNewSession(cwd: store.composer.selectedWorkspaceCwd)
            store.showToast("已新建空白对话")
            return
        }
        if command == "/cron" {
            store.navigation.isCronSheetPresented = true
            return
        }
        if store.isDemoMode {
            store.timeline.messages.append(ChatMessage(role: .user, text: command))
            store.timeline.messages.append(ChatMessage(role: .assistant, text: "已执行指令 `\(command)`（演示模式）。"))
            return
        }
        guard store.backend.isConnected, let runtimeId = await ensureLiveSession(firstPromptPreview: command) else {
            store.showToast("未连接到服务器")
            return
        }
        store.timeline.messages.append(ChatMessage(role: .user, text: command))
        do {
            let output = try await store.backend.executeSlashCommand(
                runtimeSessionId: runtimeId,
                command: command,
                profileName: store.connection.activeServer?.profileName
            )
            store.timeline.messages.append(ChatMessage(role: .assistant, text: output))
            store.timeline.requestScrollToBottom()
            store.scheduleRefreshSessions()
        } catch {
            store.timeline.messages.append(ChatMessage(role: .assistant, text: "", errorMessage: error.localizedDescription))
        }
    }

    func stopStreaming() async {
        guard let store = store else { return }
        store.timeline.flushPendingStreamDeltas()
        if store.isDemoMode {
            store.timeline.isStreaming = false
            store.timeline.statusLine = nil
            store.streamEngine.stopStreamWatchdog()
            if let idx = store.timeline.currentStreamingMessageIndex() {
                store.timeline.messages[idx].isStreaming = false
            }
            return
        }
        guard let runtimeId = store.timeline.activeRuntimeSessionId, store.backend.isConnected else {
            store.timeline.isStreaming = false
            store.streamEngine.stopStreamWatchdog()
            return
        }
        do {
            if let gen = try await store.backend.interruptSession(
                runtimeSessionId: runtimeId,
                executionGeneration: store.timeline.activeExecutionGeneration,
                profileName: store.connection.activeServer?.profileName
            ) {
                store.timeline.activeExecutionGeneration = gen
            }
            store.timeline.statusLine = "正在中断..."
        } catch {
            store.showToast("中断失败: \(error.localizedDescription)")
        }
    }

    private func ensureLiveSession(firstPromptPreview: String?) async -> String? {
        guard let store = store else { return nil }
        if let existing = store.timeline.activeRuntimeSessionId {
            return existing
        }
        if let storedId = store.sessionList.selectedSessionId {
            return await store.sessionCoordinator.attachRuntimeSession(storedId: storedId, showError: true)
        }
        do {
            let res = try await store.backend.createSession(
                cwd: store.composer.selectedWorkspaceCwd.isEmpty ? nil : store.composer.selectedWorkspaceCwd,
                model: store.modelConfig.currentModel.isEmpty ? nil : store.modelConfig.currentModel,
                provider: store.modelConfig.currentProvider.isEmpty ? nil : store.modelConfig.currentProvider,
                reasoning: store.modelConfig.currentModelSupportsReasoning ? store.modelConfig.reasoningEffort.rawValue : nil,
                profileName: store.connection.activeServer?.profileName
            )
            store.timeline.activeRuntimeSessionId = res.runtimeSessionId
            store.sessionList.selectedSessionId = res.storedSessionId
            if let rev = res.revision { store.timeline.activeSessionRevision = rev }
            if let gen = res.executionGeneration { store.timeline.activeExecutionGeneration = gen }
            if let info = res.info { store.streamEngine.applySessionLiveInfo(info) }

            let preview = (firstPromptPreview?.isEmpty == false) ? firstPromptPreview : "新对话"
            store.sessionList.insertOptimisticSession(
                id: res.storedSessionId,
                title: nil,
                preview: preview,
                cwd: store.composer.selectedWorkspaceCwd,
                model: store.modelConfig.currentModel,
                running: true,
                serverId: store.connection.activeServerKey
            )
            store.composer.updateDraftContext(serverId: store.connection.activeServerId, sessionId: res.storedSessionId, restoreSaved: false)
            store.sessionCoordinator.persistSessionUIState(sessionId: res.storedSessionId, isPinnedToBottom: true)
            return res.runtimeSessionId
        } catch {
            store.showToast("创建会话失败: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Image Uploads

    func uploadImages(_ images: [UIImage], compress: Bool = true) async {
        guard let store = store else { return }
        let targetServerKey = store.connection.activeServerKey
        let targetGen = uploadGeneration
        for image in images {
            guard uploadGeneration == targetGen,
                  store.connection.activeServerKey == targetServerKey else {
                break
            }
            await uploadImage(image, compress: compress)
        }
    }

    func uploadImage(_ image: UIImage, compress: Bool = true) async {
        guard let store = store else { return }
        let serverKey = store.connection.activeServerKey
        let draftKey = store.composer.activeDraftKey
        let item = StagedImageAttachment(
            image: image,
            compress: compress,
            isUploading: true,
            serverId: serverKey,
            draftKey: draftKey
        )
        store.composer.stagedImages.append(item)
        await performImageUpload(
            id: item.id,
            image: image,
            compress: compress,
            targetServerKey: serverKey,
            targetDraftKey: draftKey
        )
    }

    func retryUploadStagedImage(_ item: StagedImageAttachment) async {
        guard let store = store,
              let idx = store.composer.stagedImages.firstIndex(where: { $0.id == item.id }),
              !store.composer.stagedImages[idx].isUploading else { return }
        let serverKey = store.connection.activeServerKey
        let draftKey = store.composer.activeDraftKey
        store.composer.stagedImages[idx].isUploading = true
        store.composer.stagedImages[idx].errorMessage = nil
        store.composer.stagedImages[idx].serverId = serverKey
        store.composer.stagedImages[idx].draftKey = draftKey
        await performImageUpload(
            id: item.id,
            image: item.image,
            compress: item.compress,
            targetServerKey: serverKey,
            targetDraftKey: draftKey
        )
    }

    private func performImageUpload(
        id: UUID,
        image: UIImage,
        compress: Bool,
        targetServerKey: String,
        targetDraftKey: String
    ) async {
        guard let store = store else { return }
        let myUploadGen = uploadGeneration
        let targetBackend = store.backend

        if store.isDemoMode {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard uploadGeneration == myUploadGen, store.connection.activeServerKey == targetServerKey else { return }
            store.composer.updateStagedImage(id: id, inDraftKey: targetDraftKey) { item in
                item.isUploading = false
                item.errorMessage = nil
                item.serverPath = "/tmp/demo_\(id.uuidString.prefix(6)).jpg"
            }
            return
        }

        guard let data = await ImagePreparer.prepareJPEGData(from: image, compress: compress) else {
            guard uploadGeneration == myUploadGen, store.connection.activeServerKey == targetServerKey else { return }
            store.composer.updateStagedImage(id: id, inDraftKey: targetDraftKey) { item in
                item.isUploading = false
                item.errorMessage = "图片编码失败"
            }
            store.showToast("图片编码失败")
            return
        }

        // Pre-verify server context before sending bytes over the wire so host switches never upload to server B
        guard !Task.isCancelled,
              uploadGeneration == myUploadGen,
              store.connection.activeServerKey == targetServerKey else {
            return
        }

        let cacheKey = DiskImageCache.cacheKey(for: data)
        DiskImageCache.shared.storeData(data, forKey: cacheKey)

        do {
            let filename = "ios_\(Int(Date().timeIntervalSince1970))_\(id.uuidString.prefix(4)).jpg"
            let path = try await targetBackend.uploadImage(data: data, filename: filename, mimeType: "image/jpeg")
            guard !Task.isCancelled,
                  uploadGeneration == myUploadGen,
                  store.connection.activeServerKey == targetServerKey else {
                return
            }
            store.composer.updateStagedImage(id: id, inDraftKey: targetDraftKey) { item in
                item.serverPath = path
                item.diskCacheKey = cacheKey
                item.errorMessage = nil
                item.isUploading = false
            }
        } catch {
            guard !Task.isCancelled,
                  uploadGeneration == myUploadGen,
                  store.connection.activeServerKey == targetServerKey else {
                return
            }
            store.composer.updateStagedImage(id: id, inDraftKey: targetDraftKey) { item in
                item.isUploading = false
                item.diskCacheKey = cacheKey
                item.errorMessage = error.localizedDescription
            }
            store.showToast("图片上传失败，点击缩略图可重试")
        }
    }

    // MARK: - Demo Simulation

    private func simulateDemoReply(for text: String, images: [ChatImageItem] = []) {
        guard let store = store else { return }
        if store.sessionList.selectedSessionId == nil {
            let created = store.sessionList.insertOptimisticSession(
                id: "demo-new-\(UUID().uuidString.prefix(4))",
                title: nil,
                preview: text,
                cwd: store.composer.selectedWorkspaceCwd,
                model: store.modelConfig.currentModel,
                running: false,
                serverId: store.connection.activeServerKey
            )
            store.sessionList.selectedSessionId = created.id
        }
        store.timeline.messages.append(ChatMessage(role: .user, text: text, images: images))
        store.timeline.messages.append(ChatMessage(
            role: .assistant,
            text: "收到：「\(text.isEmpty ? "图片" : text)」（演示模式）。",
            tokenCount: 820
        ))
        store.timeline.updateTurnCount()
        store.timeline.requestScrollToBottom(animated: true)
    }
}
