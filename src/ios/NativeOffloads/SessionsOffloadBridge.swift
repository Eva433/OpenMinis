//
//  SessionsOffloadBridge.swift
//  MinisApp
//
//  Swift bridge for minis-sessions-cli offload.
//  Provides synchronous @objc entry points that query ChatStore.
//

import Foundation

private let logger = AppLogger(category: "SessionsOffload")

private enum SessionsOffloadAttachmentError: LocalizedError {
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let path):
            return "Attachment is unreadable or does not exist: \(path)"
        }
    }
}

private enum SessionsOffloadModelError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reference):
            return "The requested model is no longer available: \(reference)"
        }
    }
}

@objc public class SessionsOffloadBridge: NSObject {

    // MARK: - List / Search Sessions

    /// Query sessions with optional filters. Returns NSDictionary with "sessions" array.
    /// Thread-safe: uses Task.detached to call ChatStore actor, blocks caller until done.
    /// Call from any thread EXCEPT main (semaphore would deadlock main).
    @objc public static func querySessions(
        sessionIds: [String]?,
        keywords: [String]?,
        startDate: Date?,
        endDate: Date?,
        limit: Int
    ) -> NSDictionary {
        // ChatStore is an actor — bridge into async via semaphore + Task.detached.
        // Called from the iSH guest thread (never main), so blocking is safe.
        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]] = []

        Task.detached {
            let metas = await ChatStore.shared.querySessionsMeta(
                sessionIds: sessionIds,
                keywords: keywords,
                limit: limit,
                startDate: startDate,
                endDate: endDate
            )

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            result = metas.map { m in
                var dict: [String: Any] = [
                    "session_id": m.id,
                    "started_at": dateFmt.string(from: m.startedAt),
                    "last_active": dateFmt.string(from: m.lastActive),
                    "message_count": m.messageCount,
                ]
                if let t = m.title { dict["title"] = t }
                if let p = m.preview { dict["preview"] = p }
                if let s = m.source { dict["source"] = s }
                return dict
            }
            sem.signal()
        }
        sem.wait()

        return [
            "count": result.count,
            "sessions": result,
        ] as NSDictionary
    }

    // MARK: - Search Messages

    /// Search messages across sessions by keywords. Returns NSDictionary with "messages" array.
    @objc public static func searchMessages(
        sessionIds: [String]?,
        keywords: [String],
        startDate: Date?,
        endDate: Date?,
        limit: Int
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]] = []

        Task.detached {
            let matches = await ChatStore.shared.searchMessages(
                sessionIds: sessionIds,
                keywords: keywords,
                limit: limit,
                startDate: startDate,
                endDate: endDate
            )

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            result = matches.map { m in
                // [T-search-cli-title] session_title mirrors SessionList row's
                // `session.title ?? "Untitled"` fallback so CLI users can
                // identify a hit's conversation by name instead of having to
                // cross-reference the raw UUID against `list`.
                [
                    "session_id": m.sessionId,
                    "session_title": m.sessionTitle ?? "Untitled",
                    "message_id": m.messageId,
                    "role": m.role,
                    "created_at": dateFmt.string(from: m.createdAt),
                    "snippet": m.snippet,
                ] as [String: Any]
            }
            sem.signal()
        }
        sem.wait()

        return [
            "count": result.count,
            "messages": result,
        ] as NSDictionary
    }

    // MARK: - Load Messages by Session ID

    /// Load a page of messages for a specific session. Returns NSDictionary with "messages" array and pagination info.
    /// `full` switches the per-message text cap from 1000 to 50000 chars; messages whose
    /// stored text exceeds the cap are still truncated and marked with "truncated": true.
    @objc public static func loadMessages(
        sessionId: String,
        offset: Int,
        limit: Int,
        full: Bool
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]] = []
        var totalCount = 0
        let maxChars = full ? 50_000 : 1_000

        Task.detached {
            let messages = await ChatStore.shared.loadMessagePage(
                sessionId: sessionId,
                offset: offset,
                limit: limit,
                maxChars: maxChars
            )
            totalCount = await ChatStore.shared.messageCount(sessionId: sessionId)

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            result = messages.map { m in
                var dict: [String: Any] = [
                    "message_id": m.messageId,
                    "role": m.role,
                    "created_at": dateFmt.string(from: m.createdAt),
                    "text": m.text,
                ]
                if m.truncated { dict["truncated"] = true }
                return dict
            }
            sem.signal()
        }
        sem.wait()

        return [
            "session_id": sessionId,
            "offset": offset,
            "limit": limit,
            "full": full,
            "max_chars": maxChars,
            "total": totalCount,
            "count": result.count,
            "messages": result,
        ] as NSDictionary
    }

    // MARK: - Shared helpers

    /// Resolve a binding source to a readable model display name.
    /// Returns nil when no matching entry is found.
    @MainActor
    private static func resolveBindingModelName(_ binding: SessionModelBinding) -> String? {
        let store = ProviderConfigStore.shared
        switch binding.primarySource {
        case .group(_, let resolvedEntryId):
            return store.entry(for: resolvedEntryId)?.model.displayName
        case .directEntry(let modelEntryId, _):
            return store.entry(for: modelEntryId)?.model.displayName
        }
    }

    @MainActor
    private static func isAvailableExplicitModelEntry(
        _ entry: ModelEntry,
        store: ProviderConfigStore
    ) -> Bool {
        guard !entry.isHidden,
              let instance = store.instance(for: entry.providerInstanceId) else {
            return false
        }
        return instance.isEnabled && instance.hasAnyCredential
    }

    /// Wait for `vm.isProcessing` to flip to false OR a timeout to elapse.
    /// Returns true if completed, false if timed out.
    @MainActor
    private static func waitForCompletion(vm: AIChatViewModel, timeoutSeconds: Int) async -> Bool {
        let effective = max(timeoutSeconds > 0 ? timeoutSeconds : 120, 1)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                for await processing in vm.$isProcessing.values {
                    if !processing { return true }
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(effective) * 1_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Read every requested file first, then atomically cache the whole batch.
    /// The returned cache files remain detached from the visible composer.
    @MainActor
    private static func stageAttachments(
        paths: [String],
        on vm: AIChatViewModel
    ) throws -> [InputAttachment] {
        var payloads: [CokeExternalAttachmentPayload] = []
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path) else {
                throw SessionsOffloadAttachmentError.unreadable(path)
            }
            let name = (path as NSString).lastPathComponent
            payloads.append(CokeExternalAttachmentPayload(
                data: data,
                fileName: name,
                sourceDescription: path
            ))
        }
        return try CokeExternalAttachmentStager.stage(payloads, on: vm)
    }

    private static func attachmentErrorCode(_ error: Error) -> String {
        if let stagingError = error as? CokeExternalAttachmentStagingError {
            return stagingError.errorCode
        }
        if error is SessionsOffloadAttachmentError {
            return "attachment_unreadable"
        }
        return "attachment_staging_failed"
    }

    // MARK: - Send Prompt

    /// Send a prompt to a new or existing session.
    /// - Parameters:
    ///   - sessionId: nil → create a new session; non-nil → follow up an existing session.
    ///   - prompt: User message text.
    ///   - attachmentPaths: Absolute file paths to attach. Bridge reads bytes itself.
    ///   - modelEntryId: nil → leave the resolver alone (uses Agent Loop default).
    ///                   non-nil → install a session-level directEntry binding before send().
    ///   - source: Written to `vm.sessionSource` on new sessions (e.g. "cli").
    ///
    /// Always returns immediately with status "Running" once the prompt has
    /// been dispatched. The caller polls via `getSessionStatus` — the prior
    /// `--wait` / `--timeout` blocking mode was removed because the iSH
    /// shell is single-threaded and blocking it deadlocked agent loops that
    /// dispatched prompts then tried to do further work.
    @objc public static func sendPrompt(
        sessionId: String?,
        prompt: String,
        attachmentPaths: [String],
        modelEntryId: String?,
        source: String
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            // Coke exposes one Home conversation. Session-targeted CLI calls
            // normalize to that same VM instead of creating hidden sessions.
            let resolvedHome: (vm: AIChatViewModel, created: Bool)
            do {
                resolvedHome = try await CokeHomeConversation.resolveViewModel(
                    source: source.isEmpty ? "cli" : source
                )
            } catch {
                output = [
                    "ok": false,
                    "error": "home_unavailable",
                    "message": error.localizedDescription,
                ]
                sem.signal()
                return
            }
            let vm = resolvedHome.vm
            let isNew = resolvedHome.created
            guard let sid = vm.sessionId else {
                output = [
                    "ok": false,
                    "error": "session_unavailable",
                ]
                sem.signal()
                return
            }

            let providerStore = ProviderConfigStore.shared
            let previousBinding = providerStore.binding(for: sid)
            // Validate a requested override before reserving the shared turn.
            var requestedModelEntry: ModelEntry?
            if let entryId = modelEntryId, !entryId.isEmpty {
                guard let entry = providerStore.entry(for: entryId) else {
                    output = [
                        "ok": false,
                        "error": "model_not_found",
                        "model_entry_id": entryId,
                    ]
                    sem.signal()
                    return
                }
                guard isAvailableExplicitModelEntry(entry, store: providerStore) else {
                    output = [
                        "ok": false,
                        "error": "model_unavailable",
                        "model_entry_id": entryId,
                        "message": "The requested model is not available on this device.",
                    ]
                    sem.signal()
                    return
                }
                requestedModelEntry = entry
            }

            let stagedAttachments: [InputAttachment]
            do {
                stagedAttachments = try stageAttachments(paths: attachmentPaths, on: vm)
            } catch {
                output = [
                    "ok": false,
                    "error": attachmentErrorCode(error),
                    "session_id": sid,
                    "message": error.localizedDescription,
                ]
                sem.signal()
                return
            }
            var attachmentsTransferredToTurn = false
            defer {
                if !attachmentsTransferredToTurn {
                    AIChatViewModel.cleanupAttachmentFiles(stagedAttachments)
                }
            }

            let turn: CokeHomeTurnHandle
            do {
                turn = try CokeHomeConversation.dispatchTurnIfImmediatelyAvailable(
                    on: vm,
                    text: prompt,
                    validate: { _ in
                        guard let entryId = modelEntryId, !entryId.isEmpty else { return }
                        guard let currentEntry = providerStore.entry(for: entryId),
                              isAvailableExplicitModelEntry(
                                currentEntry,
                                store: providerStore
                              ) else {
                            throw SessionsOffloadModelError.unavailable(entryId)
                        }
                        requestedModelEntry = currentEntry
                    }
                ) { home in
                    if let requestedModelEntry {
                        let binding = SessionModelBinding(
                            sessionId: sid,
                            primarySource: .directEntry(
                                modelEntryId: requestedModelEntry.id,
                                compositeKey: requestedModelEntry.compositeKey
                            )
                        )
                        providerStore.setBinding(binding, for: sid)
                    }
                    home.sessionSource = source.isEmpty ? "cli" : source
                    if !stagedAttachments.isEmpty {
                        home.attachments.append(contentsOf: stagedAttachments)
                    }
                }
                attachmentsTransferredToTurn = true
            } catch {
                // A context rejection runs `prepare` before send() can decide;
                // roll back a transient model override with the rest of the
                // rejected external payload.
                if modelEntryId?.isEmpty == false {
                    if let previousBinding {
                        providerStore.setBinding(previousBinding, for: sid)
                    } else {
                        providerStore.removeBinding(for: sid)
                    }
                }
                let code: String
                if error is SessionsOffloadModelError {
                    code = "model_unavailable"
                } else if let cokeError = error as? CokeHomeConversationError,
                   case .homeBusy = cokeError {
                    code = "home_busy"
                } else {
                    code = "send_rejected"
                }
                output = [
                    "ok": false,
                    "error": code,
                    "session_id": sid,
                    "message": error.localizedDescription,
                ]
                sem.signal()
                return
            }

            let modelName = CokeHomeConversation.turnStatus(
                for: sid,
                turnID: turn.turnID
            )?.modelName ?? vm.selectedModel.displayName

            output = [
                "ok": true,
                "action": "send",
                "session_id": sid,
                "turn_id": turn.turnID,
                "is_new_session": isNew,
                "model_name": modelName,
                "status": "Running",
                "prompt": prompt,
                "response_text": "",
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }

    // MARK: - Retry Message

    /// Retry (re-run) from a specific user message in an existing session.
    /// - Parameters:
    ///   - sessionId: Session to operate on.
    ///   - messageId: nil → retry from last user message; non-nil → match by UUID string.
    ///   - attachmentPaths: Non-empty replaces original attachments; empty preserves them.
    ///
    /// Always returns immediately with status "Retrying" once the retry has
    /// been dispatched. The 30-second pre-dispatch wait on the existing
    /// `isProcessing` flag is preserved — that's a guard against racing an
    /// active stream, not a `--wait` blocking mode. The post-dispatch
    /// blocking behavior was removed for the same single-threaded-shell
    /// reason as `sendPrompt`.
    @objc public static func retryMessage(
        sessionId: String,
        messageId: String?,
        attachmentPaths: [String]
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            guard CokeHomeConversation.allowsHistoryRewrite else {
                output = [
                    "ok": false,
                    "error": "history_rewrite_unsupported",
                    "session_id": CokeHomeConversation.persistedSessionID ?? sessionId,
                    "message": "Coke Home retry-from-history is disabled until projection reconciliation exists.",
                ]
                sem.signal()
                return
            }
            let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: sessionId)
            if fresh { await vm.loadSession() }

            // If a prior run is still in flight, wait briefly (capped at 30s)
            // so retry doesn't race the active stream.
            if vm.isProcessing {
                _ = await waitForCompletion(vm: vm, timeoutSeconds: 30)
            }

            // Locate the target user message.
            let target: ChatMessage?
            if let mid = messageId, !mid.isEmpty {
                target = vm.messages.first { $0.role == .user && $0.id.uuidString == mid }
            } else {
                target = vm.messages.last { $0.role == .user }
            }
            guard let targetMessage = target else {
                output = [
                    "ok": false,
                    "error": "message_not_found",
                    "session_id": sessionId,
                ]
                sem.signal()
                return
            }

            // Build replacement attachments (mirror RetryRunIntent's stage-then-detach pattern).
            var replacementAttachments: [InputAttachment]? = nil
            if !attachmentPaths.isEmpty {
                do {
                    replacementAttachments = try stageAttachments(
                        paths: attachmentPaths,
                        on: vm
                    )
                } catch {
                    output = [
                        "ok": false,
                        "error": attachmentErrorCode(error),
                        "session_id": sessionId,
                        "message": error.localizedDescription,
                    ]
                    sem.signal()
                    return
                }
            }

            vm.retryFromMessage(targetMessage.id, replacementAttachments: replacementAttachments)
            guard vm.isProcessing else {
                if let replacementAttachments {
                    AIChatViewModel.cleanupAttachmentFiles(replacementAttachments)
                }
                output = [
                    "ok": false,
                    "error": "send_rejected",
                    "session_id": sessionId,
                    "message": "Coke Home could not accept this retry.",
                ]
                sem.signal()
                return
            }

            // Resolve model name.
            var modelName = vm.selectedModel.displayName
            if let binding = ProviderConfigStore.shared.binding(for: sessionId),
               let resolved = resolveBindingModelName(binding) {
                modelName = resolved
            }

            output = [
                "ok": true,
                "action": "retry",
                "session_id": sessionId,
                "message_id": targetMessage.id.uuidString,
                "model_name": modelName,
                "status": "Retrying",
                "prompt": String(targetMessage.content.prefix(100)),
                "response_text": "",
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }

    // MARK: - Open Session (navigate UI to a given session)

    /// Legacy session ids are accepted for CLI compatibility, but Coke has one
    /// visible conversation: every open request resolves and reports Home.
    @objc public static func openSession(sessionId: String) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            let home: (vm: AIChatViewModel, created: Bool)
            do {
                home = try await CokeHomeConversation.resolveViewModel(source: "cli-open")
            } catch {
                output = [
                    "ok": false,
                    "action": "open",
                    "error": "home_unavailable",
                    "requested_session_id": sessionId,
                    "message": error.localizedDescription,
                ]
                sem.signal()
                return
            }

            guard let homeSessionID = home.vm.sessionId,
                  let session = await ChatStore.shared.getSession(homeSessionID) else {
                output = [
                    "ok": false,
                    "action": "open",
                    "error": "home_unavailable",
                    "requested_session_id": sessionId,
                ]
                sem.signal()
                return
            }
            NotificationCenter.default.post(
                name: .openSessionFromIntent,
                object: nil,
                userInfo: ["sessionId": homeSessionID]
            )
            output = [
                "ok": true,
                "action": "open",
                "session_id": homeSessionID,
                "requested_session_id": sessionId,
                "title": session.title ?? "",
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }

    // MARK: - Get Session Status

    /// Query session status — works whether or not the VM is in cache.
    @objc public static func getSessionStatus(
        sessionId: String,
        turnId: String?
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            let requestedTurnID = turnId?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let exactTurn: CokeHomeTurnStatusSnapshot?
            if let requestedTurnID, !requestedTurnID.isEmpty {
                exactTurn = CokeHomeConversation.turnStatus(
                    for: sessionId,
                    turnID: requestedTurnID
                )
            } else {
                // No --turn keeps the established whole-session status. The
                // external registry cannot represent newer visible UI turns.
                exactTurn = nil
            }
            if let requestedTurnID, !requestedTurnID.isEmpty, exactTurn == nil {
                output = [
                    "ok": false,
                    "error": "turn_not_found",
                    "session_id": sessionId,
                    "turn_id": requestedTurnID,
                    "message": "Turn \(requestedTurnID) is no longer available.",
                ]
                sem.signal()
                return
            }
            let isRunning = exactTurn?.state == .running
                || (exactTurn == nil && SessionActivityTracker.shared.isActive(sessionId))

            // Pull canonical session metadata from a checked DB read. A
            // transient SQLite failure is not evidence that the row is gone.
            let session: ChatSession?
            do {
                session = try await ChatStore.shared.getSessionChecked(sessionId)
            } catch {
                output = [
                    "ok": false,
                    "error": "status_unavailable",
                    "session_id": sessionId,
                    "message": error.localizedDescription,
                ]
                sem.signal()
                return
            }
            guard let session else {
                output = [
                    "ok": false,
                    "error": "session_not_found",
                    "session_id": sessionId,
                ]
                sem.signal()
                return
            }

            // Resolve model display name via the session binding.
            var modelName = exactTurn?.modelName ?? session.modelId
            if exactTurn == nil,
               let binding = ProviderConfigStore.shared.binding(for: sessionId),
               let resolved = resolveBindingModelName(binding) {
                modelName = resolved
            }

            // lastMessage / lastTool: prefer live VM when cached, fall back to DB.
            var lastMessage = exactTurn?.responseText ?? ""
            var lastTool = ""
            if exactTurn == nil, let vm = ViewModelCache.shared.get(for: sessionId) {
                if let lastAssistant = vm.messages.last(where: { $0.role == .assistant }) {
                    let textBlocks = lastAssistant.blocks
                        .filter { $0.kind == .text }
                        .map { $0.content }
                    let joined = textBlocks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty { lastMessage = joined }
                    let toolBlock = lastAssistant.blocks.last { block in
                        switch block.kind {
                        case .text, .thinking, .info: return false
                        default: return true
                        }
                    }
                    if let toolBlock {
                        lastTool = toolBlock.toolSummary ?? toolBlock.toolDescription
                    }
                }
            } else if exactTurn == nil {
                lastMessage = session.lastMessage ?? ""
            }

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            output = [
                "ok": true,
                "action": "status",
                "data": [
                    "session_id": session.id,
                    "turn_id": exactTurn?.turnID ?? "",
                    "title": session.title ?? "",
                    "model_name": modelName,
                    "is_running": isRunning,
                    "state": exactTurn?.state.rawValue ?? (isRunning ? "Running" : "Idle"),
                    "last_message": lastMessage,
                    "last_tool": lastTool,
                    "error_message": exactTurn?.failureDescription ?? "",
                    "prompt": exactTurn?.prompt ?? "",
                    "updated_at": dateFmt.string(from: exactTurn?.updatedAt ?? session.updatedAt),
                ] as [String: Any],
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }
}
