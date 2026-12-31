import AgentAppCore
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Owns outgoing prompt submission, idempotent outbox persistence & retries,
/// queued prompt cancellation/editing, slash commands, stream interruption,
/// optimistic session creation, staged image & file uploads, and demo reply simulation.
@MainActor
final class PromptExecutionPipeline {
    private weak var store: AppStore?
    private var uploadGeneration: UInt64 = 0
    private var submissionSequence: UInt64 = 0
    private var isPreparingSend: Bool = false
    private var inFlightCreateSession: (contextId: UUID, serverKey: String, task: Task<String?, Never>)?
    private var pendingSubmissionTail: (seq: UInt64, contextId: UUID, serverKey: String, task: Task<Void, Never>)?

    func attach(to store: AppStore) {
        self.store = store
    }

    func cancelUploadsForServerSwitch() {
        uploadGeneration &+= 1
        resetInFlightSessionCreation()
    }

    func resetInFlightSessionCreation() {
        inFlightCreateSession = nil
        pendingSubmissionTail = nil
    }

    // MARK: - Sending & Retrying

    func sendCurrentMessage() async {
        guard let store = store, !isPreparingSend else { return }
        let trimmed = store.composer.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !store.composer.isUploadingAnyAttachment else {
            store.showToast("附件仍在上传中，请稍候")
            return
        }
        guard !store.composer.hasFailedStagedImages && !store.composer.hasFailedStagedFiles else {
            store.showToast("有附件上传失败，请点击重试或移除")
            return
        }
        guard !trimmed.isEmpty || store.composer.hasReadyStagedImages || store.composer.hasReadyStagedFiles else { return }
        store.navigation.activeOverlay = .none

        let outgoingText = trimmed
        let originServerKey = store.connection.activeServerKey
        let originContextId = store.sessionCoordinator.activeConversationContextId
        let readyImages = store.composer.stagedImages.filter {
            $0.serverPath != nil && ($0.serverId == nil || $0.serverId == originServerKey)
        }
        let readyFiles = store.composer.stagedFiles.filter {
            $0.serverPath != nil && ($0.serverId == nil || $0.serverId == originServerKey)
        }

        if outgoingText.hasPrefix("/") && readyImages.isEmpty && readyFiles.isEmpty {
            store.composer.clearAfterSend()
            await executeSlashCommand(outgoingText)
            return
        }

        if store.isDemoMode {
            store.composer.clearAfterSend()
            let chatImgs = readyImages.map { item -> ChatImageItem in
                if let key = item.diskCacheKey {
                    return ChatImageItem(diskCacheKey: key)
                }
                return ChatImageItem(imageData: item.image.jpegData(compressionQuality: 0.7))
            }
            let fileRefs = readyFiles.compactMap { file -> String? in
                guard let path = file.serverPath else { return nil }
                return path.contains(where: { $0.isWhitespace }) ? "@file:\"\(path)\"" : "@file:\(path)"
            }
            let combinedDemoText = Self.composeTextWithFileRefs(fileRefs: fileRefs, userText: outgoingText)
            simulateDemoReply(for: combinedDemoText, images: chatImgs)
            return
        }

        isPreparingSend = true
        let submissionId = UUID().uuidString.lowercased()
        let attachmentRefs = readyImages.compactMap { item -> OutboxAttachmentRef? in
            guard let path = item.serverPath else { return nil }
            return OutboxAttachmentRef(path: path, mime: item.mimeType)
        }
        // Reuse pre-encoded disk cache keys prepared on the background upload worker (zero main-thread JPEG re-encoding)
        let localImages: [ChatImageItem]
        if readyImages.allSatisfy({ $0.diskCacheKey != nil }) {
            localImages = readyImages.compactMap { $0.diskCacheKey.map { ChatImageItem(diskCacheKey: $0) } }
        } else {
            localImages = await Task.detached(priority: .userInitiated) {
                readyImages.compactMap { item -> ChatImageItem? in
                    if let existingKey = item.diskCacheKey {
                        return ChatImageItem(diskCacheKey: existingKey)
                    }
                    guard let data = item.image.jpegData(compressionQuality: 0.72) else { return nil }
                    let diskKey = DiskImageCache.shared.storeDataSync(data)
                    return ChatImageItem(diskCacheKey: diskKey)
                }
            }.value
        }

        let initialFileRefs = readyFiles.compactMap { file -> String? in
            guard let path = file.serverPath else { return nil }
            return path.contains(where: { $0.isWhitespace }) ? "@file:\"\(path)\"" : "@file:\(path)"
        }
        let displayText = Self.composeTextWithFileRefs(fileRefs: initialFileRefs, userText: outgoingText)

        let nowDate = Date()
        let userMsg = ChatMessage(
            role: .user,
            text: displayText,
            timestamp: nowDate,
            images: localImages,
            sendStatus: .sending,
            submissionId: submissionId,
            attachmentRefs: attachmentRefs
        )

        // Atomically persist outgoing message to disk outbox BEFORE clearing the draft or attempting reconnect
        LocalDraftOutboxStore.shared.recordSendingSync(OutboxEntry(
            id: userMsg.id,
            submissionId: submissionId,
            serverId: originServerKey,
            sessionId: store.sessionList.selectedSessionId ?? "__new__",
            text: displayText,
            attachments: attachmentRefs,
            createdAt: nowDate.timeIntervalSince1970,
            state: .sending,
            lastError: nil
        ))
        store.composer.clearAfterSend()
        isPreparingSend = false

        store.timeline.isLoadingMessages = false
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

        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: true, silentToast: true)
        }

        guard store.backend.isConnected else {
            store.showToast("当前未连接到服务器")
            markUserMessageFailed(
                msgId: userMsg.id,
                errorText: "当前未连接到服务器",
                runtimeId: nil,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming,
                originServerKey: originServerKey,
                originContextId: originContextId
            )
            return
        }

        await submitUserMessage(
            msgId: userMsg.id,
            submissionId: submissionId,
            text: outgoingText,
            attachmentRefs: attachmentRefs,
            stagedFiles: readyFiles,
            addedAssistantId: addedAssistantId,
            wasAlreadyStreaming: wasAlreadyStreaming,
            originServerKey: originServerKey,
            originContextId: originContextId
        )
    }

    private static func composeTextWithFileRefs(fileRefs: [String], userText: String) -> String {
        guard !fileRefs.isEmpty else { return userText }
        let prefix = fileRefs.joined(separator: "\n")
        if userText.isEmpty {
            return prefix
        }
        return "\(prefix)\n\(userText)"
    }

    func retryFailedMessage(_ message: ChatMessage) async {
        guard let store = store,
              message.role == .user,
              (message.sendStatus == .failed || message.sendStatus == .unconfirmed) else { return }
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

        let originServerKey = store.connection.activeServerKey
        let originContextId = store.sessionCoordinator.activeConversationContextId

        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: true, silentToast: true)
        }
        guard store.backend.isConnected else {
            if store.connection.activeServerKey == originServerKey,
               store.sessionCoordinator.activeConversationContextId == originContextId,
               let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].sendStatusDetail = "当前未连接到服务器"
            }
            store.showToast("当前未连接到服务器")
            return
        }
        guard store.connection.activeServerKey == originServerKey,
              store.sessionCoordinator.activeConversationContextId == originContextId else {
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

        LocalDraftOutboxStore.shared.recordSendingSync(OutboxEntry(
            id: message.id,
            submissionId: submissionId,
            serverId: originServerKey,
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
            stagedFiles: [],
            addedAssistantId: addedAssistantId,
            wasAlreadyStreaming: wasAlreadyStreaming,
            originServerKey: originServerKey,
            originContextId: originContextId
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
        let originServerKey = store.connection.activeServerKey
        let originContextId = store.sessionCoordinator.activeConversationContextId
        guard let runtimeId = store.timeline.activeRuntimeSessionId ?? store.sessionList.selectedSessionId else {
            store.showToast("当前会话不可用")
            return
        }
        do {
            try await store.backend.cancelQueuedPrompt(
                runtimeSessionId: runtimeId,
                admissionId: message.admissionId,
                admissionIdKind: message.admissionIdKind,
                submissionId: message.submissionId,
                profileName: store.connection.activeServer?.profileName
            )
            if store.connection.activeServerKey == originServerKey,
               store.sessionCoordinator.activeConversationContextId == originContextId {
                store.timeline.messages.removeAll { $0.id == message.id }
                store.timeline.updateTurnCount()
            }
            store.showToast("已撤回排队消息")
        } catch {
            store.showToast(error.localizedDescription)
            // Reconcile queue snapshot in case the prompt had already started execution on the server
            await store.streamEngine.reconcileActiveSession(forceReconnectIfUnhealthy: false)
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
        let originServerKey = store.connection.activeServerKey
        let originContextId = store.sessionCoordinator.activeConversationContextId
        guard let runtimeId = store.timeline.activeRuntimeSessionId ?? store.sessionList.selectedSessionId else {
            store.showToast("当前会话不可用")
            return
        }

        // Generate a fresh replacement submission_id once per edit; reuse it if the same edit is retried after timeout
        let replacementSubId: String
        if message.pendingEditText == trimmed, let existingSub = message.pendingEditSubmissionId, !existingSub.isEmpty {
            replacementSubId = existingSub
        } else {
            replacementSubId = UUID().uuidString.lowercased()
            if let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].pendingEditSubmissionId = replacementSubId
                store.timeline.messages[idx].pendingEditText = trimmed
            }
        }

        do {
            let res = try await store.backend.replaceQueuedPrompt(
                runtimeSessionId: runtimeId,
                admissionId: message.admissionId,
                admissionIdKind: message.admissionIdKind,
                replacementSubmissionId: replacementSubId,
                newText: trimmed,
                profileName: store.connection.activeServer?.profileName
            )
            if store.connection.activeServerKey == originServerKey,
               store.sessionCoordinator.activeConversationContextId == originContextId,
               let idx = store.timeline.messages.lastIndex(where: { $0.id == message.id }) {
                store.timeline.messages[idx].text = res.text
                store.timeline.messages[idx].submissionId = res.submissionId ?? replacementSubId
                if let aid = res.newAdmissionId {
                    store.timeline.messages[idx].admissionId = aid
                }
                if let kind = res.newAdmissionIdKind {
                    store.timeline.messages[idx].admissionIdKind = kind
                }
                store.timeline.messages[idx].pendingEditSubmissionId = nil
                store.timeline.messages[idx].pendingEditText = nil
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
        stagedFiles: [StagedFileAttachment],
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool,
        originServerKey: String,
        originContextId: UUID
    ) async {
        // Serialize prompt submissions per conversation in strict FIFO input order so rapid consecutive
        // sends on a newly created session never invert due to cooperative task wakeup ordering.
        let previousSubmission: Task<Void, Never>? = {
            if let tail = pendingSubmissionTail,
               tail.contextId == originContextId,
               tail.serverKey == originServerKey {
                return tail.task
            }
            return nil
        }()

        submissionSequence &+= 1
        let mySeq = submissionSequence
        let currentTask = Task<Void, Never> { @MainActor [weak self] in
            await previousSubmission?.value
            guard let self = self else { return }
            await self.performOrderedUserMessageSubmit(
                msgId: msgId,
                submissionId: submissionId,
                text: outgoingText,
                attachmentRefs: attachmentRefs,
                stagedFiles: stagedFiles,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming,
                originServerKey: originServerKey,
                originContextId: originContextId
            )
        }
        pendingSubmissionTail = (seq: mySeq, contextId: originContextId, serverKey: originServerKey, task: currentTask)
        await currentTask.value
        if pendingSubmissionTail?.seq == mySeq {
            pendingSubmissionTail = nil
        }
    }

    private func performOrderedUserMessageSubmit(
        msgId: String,
        submissionId: String,
        text outgoingText: String,
        attachmentRefs: [OutboxAttachmentRef],
        stagedFiles: [StagedFileAttachment],
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool,
        originServerKey: String,
        originContextId: UUID
    ) async {
        guard let store = store else { return }
        let targetBackend = store.backend
        let targetProfileName = store.connection.activeServer?.profileName

        let previewHint: String = {
            if !outgoingText.isEmpty { return outgoingText }
            if let firstFile = stagedFiles.first { return "文件: \(firstFile.filename)" }
            return "图片"
        }()

        guard let runtimeInfo = await ensureLiveSession(
            firstPromptPreview: previewHint,
            originServerKey: originServerKey,
            originContextId: originContextId
        ) else {
            markUserMessageFailed(
                msgId: msgId,
                errorText: "无法建立会话，请检查连接后重试",
                runtimeId: nil,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming,
                originServerKey: originServerKey,
                originContextId: originContextId
            )
            return
        }

        let runtimeId = runtimeInfo.runtimeSessionId
        let storedId = runtimeInfo.storedSessionId
        if let sid = storedId {
            LocalDraftOutboxStore.shared.updateSessionId(entryId: msgId, sessionId: sid)
        }

        // Redeem browser-staged uploads into the live session via canonical `file.attach` (`@file:...` refs)
        var resolvedFileRefs: [String] = []
        if !stagedFiles.isEmpty {
            for file in stagedFiles {
                do {
                    let attached = try await targetBackend.attachFileToSession(
                        runtimeSessionId: runtimeId,
                        serverPath: file.serverPath,
                        stagedUploadJSON: file.stagedUploadJSON,
                        filename: file.filename,
                        profileName: targetProfileName
                    )
                    MarkdownParser.recordUploadedFilename(serverPathOrRef: attached.refText, originalFilename: file.filename)
                    MarkdownParser.recordUploadedFilename(serverPathOrRef: attached.path, originalFilename: file.filename)
                    resolvedFileRefs.append(attached.refText)
                } catch {
                    markUserMessageFailed(
                        msgId: msgId,
                        errorText: "挂载文件「\(file.filename)」失败: \(error.localizedDescription)",
                        runtimeId: runtimeId,
                        addedAssistantId: addedAssistantId,
                        wasAlreadyStreaming: wasAlreadyStreaming,
                        originServerKey: originServerKey,
                        originContextId: originContextId
                    )
                    return
                }
            }
        }

        let effectiveSubmitText: String = {
            let composed = Self.composeTextWithFileRefs(fileRefs: resolvedFileRefs, userText: outgoingText)
            return composed.isEmpty ? "请查看我发送的图片" : composed
        }()

        let stillInOriginContext = (store.connection.activeServerKey == originServerKey
            && store.sessionCoordinator.activeConversationContextId == originContextId)

        if stillInOriginContext {
            if !resolvedFileRefs.isEmpty,
               let uIdx = store.timeline.messages.lastIndex(where: { $0.id == msgId }) {
                store.timeline.messages[uIdx].text = effectiveSubmitText
            }
            if !wasAlreadyStreaming {
                if store.timeline.activeTurnStartedAt == nil { store.timeline.activeTurnStartedAt = Date() }
                if let started = store.timeline.activeTurnStartedAt {
                    store.streamEngine.recordTurnStart(runtimeSessionId: runtimeId, startedAt: started)
                }
            }
            store.sessionList.runningSessionIds.insert(runtimeId)
            if let sid = storedId {
                store.sessionList.runningSessionIds.insert(sid)
                store.timeline.persistMessages(store.timeline.messages, serverId: originServerKey, sessionId: sid)
            }
        }

        do {
            let res = try await targetBackend.submitPrompt(
                runtimeSessionId: runtimeId,
                submissionId: submissionId,
                text: effectiveSubmitText,
                attachments: attachmentRefs,
                profileName: targetProfileName
            )

            let inOriginNow = (store.connection.activeServerKey == originServerKey
                && store.sessionCoordinator.activeConversationContextId == originContextId)

            if res.isTerminalFailure {
                let reason = res.outcome.map { "服务端拒绝提交 (\($0))" } ?? "服务端拒绝提交 (\(res.status))"
                markUserMessageFailed(
                    msgId: msgId,
                    errorText: reason,
                    runtimeId: runtimeId,
                    addedAssistantId: addedAssistantId,
                    wasAlreadyStreaming: wasAlreadyStreaming,
                    originServerKey: originServerKey,
                    originContextId: originContextId
                )
                return
            }

            if !res.isConfirmedAccepted {
                // `unknown` or missing receipt status: retain persistent outbox entry as `.unconfirmed` for safe verification/retry
                let detail = "提交回执未知 (\(res.status))，请核对最新消息或点击重试"
                LocalDraftOutboxStore.shared.markUnconfirmed(id: msgId, detail: detail)
                if inOriginNow, let uIdx = store.timeline.messages.lastIndex(where: { $0.id == msgId }) {
                    store.timeline.messages[uIdx].sendStatus = .unconfirmed
                    store.timeline.messages[uIdx].sendStatusDetail = detail
                }
                return
            }

            LocalDraftOutboxStore.shared.removeOutboxEntry(id: msgId)

            if inOriginNow {
                store.streamEngine.touchStreamActivity()
                if let gen = res.executionGeneration { store.timeline.activeExecutionGeneration = gen }
                if let rev = res.revision { store.timeline.activeSessionRevision = rev }
                // Clean up any synthetic duplicate restored before `prompt.submit` returned `admissionId`
                if let aid = res.admissionId, !aid.isEmpty {
                    store.timeline.messages.removeAll { other in
                        other.role == .user
                            && other.id != msgId
                            && other.admissionId?.caseInsensitiveCompare(aid) == .orderedSame
                    }
                }
                if let uIdx = store.timeline.messages.lastIndex(where: { $0.id == msgId }) {
                    if let aid = res.admissionId {
                        store.timeline.messages[uIdx].admissionId = aid
                    }
                    if let kind = res.admissionIdKind {
                        store.timeline.messages[uIdx].admissionIdKind = kind
                    }
                    let currentStatus = store.timeline.messages[uIdx].sendStatus
                    let alreadyStarted = store.streamEngine.hasPromptStarted(
                        submissionId: submissionId,
                        admissionId: res.admissionId
                    ) || (currentStatus == nil)
                    let alreadyConfirmedQueued = (currentStatus == .queued)
                    // Canonical Hermes Gateway admits every prompt as `status: "queued"` before
                    // immediately claiming it on an idle session. Show `.queued` only when this
                    // turn has NOT already started and is genuinely waiting behind active work.
                    let shouldShowQueued = res.isQueued && !alreadyStarted && (wasAlreadyStreaming || alreadyConfirmedQueued)
                    store.timeline.messages[uIdx].sendStatus = shouldShowQueued ? .queued : nil
                    store.timeline.messages[uIdx].sendStatusDetail = nil
                }
                if let sid = storedId {
                    store.timeline.persistMessages(store.timeline.messages, serverId: originServerKey, sessionId: sid)
                }
            }
            if store.connection.activeServerKey == originServerKey {
                store.scheduleRefreshSessions()
            }
        } catch {
            markUserMessageFailed(
                msgId: msgId,
                errorText: error.localizedDescription,
                runtimeId: runtimeId,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming,
                originServerKey: originServerKey,
                originContextId: originContextId
            )
        }
    }

    private func markUserMessageFailed(
        msgId: String,
        errorText: String,
        runtimeId: String?,
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool,
        originServerKey: String,
        originContextId: UUID
    ) {
        guard let store = store else { return }
        let isTimeout = errorText.lowercased().contains("timeout") || errorText.contains("超时")
        if isTimeout {
            let detail = "请求超时，服务端可能已接收，请核对或点击幂等重试"
            LocalDraftOutboxStore.shared.markUnconfirmed(id: msgId, detail: detail)
        } else {
            LocalDraftOutboxStore.shared.markFailed(id: msgId, error: errorText)
        }

        // Never corrupt the currently viewed session if the user navigated away before this failure arrived
        guard store.connection.activeServerKey == originServerKey else { return }
        if let rt = runtimeId, !wasAlreadyStreaming {
            store.sessionList.runningSessionIds.remove(rt)
        }
        guard store.sessionCoordinator.activeConversationContextId == originContextId else { return }

        if let uIdx = store.timeline.messages.lastIndex(where: { $0.id == msgId }) {
            store.timeline.messages[uIdx].sendStatus = isTimeout ? .unconfirmed : .failed
            store.timeline.messages[uIdx].sendStatusDetail = isTimeout
                ? "请求超时，服务端可能已接收，请核对或点击幂等重试"
                : errorText
        }
        if !wasAlreadyStreaming {
            store.timeline.flushPendingStreamDeltas()
            store.timeline.isStreaming = false
            store.timeline.statusLine = nil
            store.timeline.activeTurnStartedAt = nil
            store.streamEngine.stopStreamWatchdog()
            if let sid = store.sessionList.selectedSessionId {
                store.sessionList.runningSessionIds.remove(sid)
            }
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
            store.timeline.persistMessages(store.timeline.messages, serverId: originServerKey, sessionId: sid)
        }
    }

    // MARK: - Slash Commands, Interrupt & Shared First-Turn Session Creation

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
        let originServerKey = store.connection.activeServerKey
        let originContextId = store.sessionCoordinator.activeConversationContextId
        guard store.backend.isConnected,
              let live = await ensureLiveSession(
                  firstPromptPreview: command,
                  originServerKey: originServerKey,
                  originContextId: originContextId
              ) else {
            store.showToast("未连接到服务器")
            return
        }
        guard store.connection.activeServerKey == originServerKey,
              store.sessionCoordinator.activeConversationContextId == originContextId else { return }
        store.timeline.messages.append(ChatMessage(role: .user, text: command))
        do {
            let output = try await store.backend.executeSlashCommand(
                runtimeSessionId: live.runtimeSessionId,
                command: command,
                profileName: store.connection.activeServer?.profileName
            )
            guard store.connection.activeServerKey == originServerKey,
                  store.sessionCoordinator.activeConversationContextId == originContextId else { return }
            store.timeline.messages.append(ChatMessage(role: .assistant, text: output))
            store.timeline.requestScrollToBottom()
            store.scheduleRefreshSessions()
        } catch {
            guard store.connection.activeServerKey == originServerKey,
                  store.sessionCoordinator.activeConversationContextId == originContextId else { return }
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

    private func ensureLiveSession(
        firstPromptPreview: String?,
        originServerKey: String,
        originContextId: UUID
    ) async -> (runtimeSessionId: String, storedSessionId: String?)? {
        guard let store = store,
              store.connection.activeServerKey == originServerKey,
              store.sessionCoordinator.activeConversationContextId == originContextId else {
            return nil
        }
        if let existing = store.timeline.activeRuntimeSessionId {
            return (existing, store.sessionList.selectedSessionId)
        }
        if let storedId = store.sessionList.selectedSessionId {
            guard let rt = await store.sessionCoordinator.attachRuntimeSession(storedId: storedId, showError: true) else {
                return nil
            }
            return (rt, storedId)
        }

        // Coalesce rapid consecutive first-turn sends on the same unsaved draft so `session.create` runs only ONCE
        if let pending = inFlightCreateSession,
           pending.contextId == originContextId,
           pending.serverKey == originServerKey {
            guard let sharedRuntimeId = await pending.task.value else { return nil }
            let storedId = (store.sessionCoordinator.activeConversationContextId == originContextId)
                ? store.sessionList.selectedSessionId
                : nil
            return (sharedRuntimeId, storedId)
        }

        let targetBackend = store.backend
        let capturedCwd = store.composer.selectedWorkspaceCwd
        let capturedModel = store.modelConfig.currentModel
        let capturedProvider = store.modelConfig.currentProvider
        let capturedReasoning = store.modelConfig.currentModelSupportsReasoning ? store.modelConfig.reasoningEffort.rawValue : nil
        let capturedProfileName = store.connection.activeServer?.profileName
        let capturedServerId = store.connection.activeServerId

        let createTask = Task<String?, Never> { @MainActor [weak self] in
            guard let self = self, let store = self.store else { return nil }
            defer {
                if self.inFlightCreateSession?.contextId == originContextId {
                    self.inFlightCreateSession = nil
                }
            }
            do {
                let res = try await targetBackend.createSession(
                    cwd: capturedCwd.isEmpty ? nil : capturedCwd,
                    model: capturedModel.isEmpty ? nil : capturedModel,
                    provider: capturedProvider.isEmpty ? nil : capturedProvider,
                    reasoning: capturedReasoning,
                    profileName: capturedProfileName
                )
                guard store.connection.activeServerKey == originServerKey else {
                    return nil
                }

                let preview = (firstPromptPreview?.isEmpty == false) ? firstPromptPreview : "新对话"
                store.sessionList.insertOptimisticSession(
                    id: res.storedSessionId,
                    title: nil,
                    preview: preview,
                    cwd: capturedCwd,
                    model: capturedModel,
                    running: true,
                    serverId: originServerKey
                )

                // Bind to active timeline ONLY if the user has not switched away to another conversation
                if store.sessionCoordinator.activeConversationContextId == originContextId {
                    store.timeline.activeRuntimeSessionId = res.runtimeSessionId
                    store.sessionList.selectedSessionId = res.storedSessionId
                    if let rev = res.revision { store.timeline.activeSessionRevision = rev }
                    if let gen = res.executionGeneration { store.timeline.activeExecutionGeneration = gen }
                    if let info = res.info { store.streamEngine.applySessionLiveInfo(info) }
                    store.composer.updateDraftContext(serverId: capturedServerId, sessionId: res.storedSessionId, restoreSaved: false)
                    store.sessionCoordinator.persistSessionUIState(sessionId: res.storedSessionId, isPinnedToBottom: true)
                }
                return res.runtimeSessionId
            } catch {
                if store.connection.activeServerKey == originServerKey,
                   store.sessionCoordinator.activeConversationContextId == originContextId {
                    store.showToast("创建会话失败: \(error.localizedDescription)")
                }
                return nil
            }
        }

        inFlightCreateSession = (contextId: originContextId, serverKey: originServerKey, task: createTask)
        guard let runtimeId = await createTask.value else { return nil }
        let storedId = (store.sessionCoordinator.activeConversationContextId == originContextId)
            ? store.sessionList.selectedSessionId
            : nil
        return (runtimeId, storedId)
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

    // MARK: - File Uploads (Document Picker -> `/api/chat/file-upload` + `file.attach`)

    private static let maxUploadFileBytes: Int = 16 * 1024 * 1024

    func uploadFiles(from urls: [URL], compressImages: Bool = true) async {
        guard let store = store else { return }
        let targetServerKey = store.connection.activeServerKey
        let targetGen = uploadGeneration
        for url in urls {
            guard uploadGeneration == targetGen,
                  store.connection.activeServerKey == targetServerKey else {
                break
            }
            await uploadFile(from: url, compressImages: compressImages)
        }
    }

    func uploadFile(from url: URL, compressImages: Bool = true) async {
        guard let store = store else { return }
        let filename: String = {
            let raw = url.lastPathComponent
            // Strip staging prefix `<8hex>_` added by DocumentFilePicker if present
            if raw.count > 9, let underIdx = raw.firstIndex(of: "_"), raw.distance(from: raw.startIndex, to: underIdx) == 8 {
                let stripped = String(raw[raw.index(after: underIdx)...])
                if !stripped.isEmpty { return stripped }
            }
            return raw.isEmpty ? "attachment" : raw
        }()
        let ext = url.pathExtension.lowercased()
        let mimeType = Self.mimeType(forExtension: ext)
        let maxBytes = Self.maxUploadFileBytes

        let readResult: Result<Data, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                if let sizeNum = attrs[.size] as? NSNumber, sizeNum.intValue > maxBytes {
                    return .failure(AgentBackendError.httpStatus(413, "文件「\(filename)」超过 16 MB 限制"))
                }
                let data = try Data(contentsOf: url)
                if data.count > maxBytes {
                    return .failure(AgentBackendError.httpStatus(413, "文件「\(filename)」超过 16 MB 限制"))
                }
                return .success(data)
            } catch {
                return .failure(error)
            }
        }.value

        let fileData: Data
        switch readResult {
        case .success(let data):
            fileData = data
        case .failure(let err):
            store.showToast(err.localizedDescription)
            return
        }

        // Route raster images picked from the Files app into the native vision image pipeline
        if mimeType.hasPrefix("image/"),
           ext != "svg" && ext != "ico",
           let uiImg = UIImage(data: fileData) {
            try? FileManager.default.removeItem(at: url)
            await uploadImage(uiImg, compress: compressImages)
            return
        }

        let serverKey = store.connection.activeServerKey
        let draftKey = store.composer.activeDraftKey
        let item = StagedFileAttachment(
            filename: filename,
            fileSize: fileData.count,
            mimeType: mimeType,
            localFileURL: url,
            isUploading: true,
            serverId: serverKey,
            draftKey: draftKey
        )
        store.composer.stagedFiles.append(item)
        await performFileUpload(
            id: item.id,
            data: fileData,
            filename: filename,
            mimeType: mimeType,
            targetServerKey: serverKey,
            targetDraftKey: draftKey
        )
    }

    func retryUploadStagedFile(_ item: StagedFileAttachment) async {
        guard let store = store,
              let idx = store.composer.stagedFiles.firstIndex(where: { $0.id == item.id }),
              !store.composer.stagedFiles[idx].isUploading else { return }
        guard let localURL = item.localFileURL,
              let data = try? Data(contentsOf: localURL) else {
            store.showToast("本地临时文件已失效，请重新选择文件")
            return
        }
        let serverKey = store.connection.activeServerKey
        let draftKey = store.composer.activeDraftKey
        store.composer.stagedFiles[idx].isUploading = true
        store.composer.stagedFiles[idx].errorMessage = nil
        store.composer.stagedFiles[idx].serverId = serverKey
        store.composer.stagedFiles[idx].draftKey = draftKey
        await performFileUpload(
            id: item.id,
            data: data,
            filename: item.filename,
            mimeType: item.mimeType,
            targetServerKey: serverKey,
            targetDraftKey: draftKey
        )
    }

    private func performFileUpload(
        id: UUID,
        data: Data,
        filename: String,
        mimeType: String,
        targetServerKey: String,
        targetDraftKey: String
    ) async {
        guard let store = store else { return }
        let myUploadGen = uploadGeneration
        let targetBackend = store.backend

        if store.isDemoMode {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard uploadGeneration == myUploadGen, store.connection.activeServerKey == targetServerKey else { return }
            store.composer.updateStagedFile(id: id, inDraftKey: targetDraftKey) { item in
                item.isUploading = false
                item.errorMessage = nil
                item.serverPath = "/srv/workspace/uploads/\(filename)"
            }
            return
        }

        guard !Task.isCancelled,
              uploadGeneration == myUploadGen,
              store.connection.activeServerKey == targetServerKey else {
            return
        }

        do {
            let uploaded = try await targetBackend.uploadFile(data: data, filename: filename, mimeType: mimeType)
            MarkdownParser.recordUploadedFilename(serverPathOrRef: uploaded.path, originalFilename: filename)
            guard !Task.isCancelled,
                  uploadGeneration == myUploadGen,
                  store.connection.activeServerKey == targetServerKey else {
                return
            }
            store.composer.updateStagedFile(id: id, inDraftKey: targetDraftKey) { item in
                item.serverPath = uploaded.path
                item.fileSize = uploaded.size
                item.stagedUploadJSON = uploaded.stagedUploadJSON
                item.errorMessage = nil
                item.isUploading = false
            }
        } catch {
            guard !Task.isCancelled,
                  uploadGeneration == myUploadGen,
                  store.connection.activeServerKey == targetServerKey else {
                return
            }
            store.composer.updateStagedFile(id: id, inDraftKey: targetDraftKey) { item in
                item.isUploading = false
                item.errorMessage = error.localizedDescription
            }
            store.showToast("文件上传失败：\(error.localizedDescription)")
        }
    }

    private static func mimeType(forExtension ext: String) -> String {
        guard !ext.isEmpty else { return "application/octet-stream" }
        if let ut = UTType(filenameExtension: ext), let mime = ut.preferredMIMEType, !mime.isEmpty {
            return mime
        }
        switch ext {
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "ppt": return "application/vnd.ms-powerpoint"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "doc": return "application/msword"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "xls": return "application/vnd.ms-excel"
        case "pdf": return "application/pdf"
        case "md", "markdown": return "text/markdown"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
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
